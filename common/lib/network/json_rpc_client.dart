/*
 * Copyright (c) 2023-2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/util/extensions/dio_options_extension.dart';
import 'package:common/util/extensions/object_extension.dart';
import 'package:common/util/extensions/string_extension.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:rxdart/rxdart.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../data/dto/jrpc/rpc_response.dart';
import '../util/extensions/uri_extension.dart';
import '../util/logger.dart';
import '../util/misc.dart';

const String WILDCARD_METHOD = '*';

enum ClientState { disconnected, connecting, connected, error }

enum ClientType { local, octo, manual, obico }

/// Supplies the OIDC access token for a websocket handshake. Same contract as the session's `accessToken`: null means
/// sign-in is required, [OidcException]s signal transport/token errors. It yields the bare token (not a header map)
/// because the client must remember which token a rejected handshake used in order to pass it back as `staleToken`.
typedef AccessTokenSupplier = Future<String?> Function({bool forceRefresh, String? staleToken});

typedef RpcCallback = Function(Map<String, dynamic> response, {Map<String, dynamic>? err});

typedef RpcMethodListener = Function(Map<String, dynamic> response);

class JRpcError implements Exception {
  JRpcError(this.code, this.message);

  final int code;

  final String message;

  @override
  String toString() {
    return 'JRpcError{code: $code, message: $message}';
  }
}

class JRpcTimeoutError extends JRpcError {
  JRpcTimeoutError(String message) : super(-1, message);

  @override
  String toString() {
    return 'JRpcTimeoutError: $message';
  }
}

class JsonRpcClientBuilder {
  JsonRpcClientBuilder();

  factory JsonRpcClientBuilder.fromBaseOptions(BaseOptions options) {
    var baseURL = Uri.parse(options.baseUrl);

    var builder = JsonRpcClientBuilder()
      ..headers = options.headers
      ..clientType = options.clientType
      ..timeout = options.receiveTimeout ?? const Duration(seconds: 10)
      ..uri = baseURL.appendPath('websocket').toWebsocketUri();

    return builder;
  }

  ClientType clientType = ClientType.local;
  Uri? uri;
  Duration timeout = const Duration(seconds: 3);
  Map<String, dynamic> headers = {};
  HttpClient? httpClient;
  AccessTokenSupplier? accessTokenSupplier;

  JsonRpcClient build() {
    assert(uri != null, 'Provided URI was null');
    return JsonRpcClient(
      uri: uri!,
      timeout: timeout,
      headers: headers,
      clientType: clientType,
      httpClient: httpClient,
      accessTokenSupplier: accessTokenSupplier,
    );
  }
}

class JsonRpcClient {
  static const int pingInterval = 15;

  JsonRpcClient({
    required this.uri,
    this.headers = const {},
    HttpClient? httpClient,
    Duration? timeout,
    this.clientType = ClientType.local,
    this.accessTokenSupplier,
  })  : timeout = timeout ?? const Duration(seconds: 3),
        _httpClient = httpClient ?? HttpClient(),
        assert(['ws', 'wss'].contains(uri.scheme), 'Scheme of provided URI must be WS or WSS!');

  final ClientType clientType;

  final Uri uri;

  final Duration timeout;

  final Map<String, dynamic> headers;

  /// If set (OIDC), asked for the token on EVERY connect attempt, so a refreshed token is picked up by the next
  /// connect without rebuilding the client. An already open websocket is deliberately left alone when the token
  /// expires: the auth proxy only authenticates the handshake, not the frames of an established connection.
  final AccessTokenSupplier? accessTokenSupplier;

  /// Static headers plus the Authorization of the most recent handshake. Used for the connect and the error probe.
  Map<String, dynamic> _effectiveHeaders = const {};

  /// Token used by the most recent handshake (OIDC only).
  String? _lastToken;

  /// True once the single forced-refresh reconnect was spent. Reset when a handshake succeeds, at the start of every
  /// explicit [openChannel]/[ensureConnection], and when the forced refresh failed for a transient reason: only a real
  /// "rejected, refreshed, rejected again" sequence may end in sign-in required.
  bool _forcedRetryUsed = false;

  /// Bumped by every connect attempt. An attempt that finds a newer number after an await was superseded: it must not
  /// touch shared fields and must not leave a channel behind.
  int _connectGen = 0;

  final HttpClient _httpClient;

  Object? errorReason;

  bool get hasError => errorReason != null;

  bool _disposed = false;

  IOWebSocketChannel? _channel;

  StreamSubscription? _channelSub;

  int _idCounter = 0;

  final BehaviorSubject<ClientState> _stateStream = BehaviorSubject.seeded(ClientState.disconnected);

  Stream<ClientState> get stateStream => _stateStream.stream;

  /// Listeners
  /// List of methods to be called when a JSON RPC notification
  /// comes in.
  ///
  /// Example Resp: {jsonrpc: '2.0', method: <method>, params: [<status_data>]}
  ///
  /// key ->  method, value -> callbacks to be called ince the method arrives
  /// key ='*' will be called with all notification messages
  final Map<String, ObserverList<RpcMethodListener>> _methodListeners = {};

  final Map<int, _Request> _pendingRequests = {};

  ClientState _curState = ClientState.disconnected;

  ClientState get curState => _curState;

  bool _connectionIdentified = false;

  set curState(ClientState newState) {
    if (curState == newState) return;
    talker.info('$logPrefix $curState ➝ $newState');
    if (!_stateStream.isClosed) _stateStream.add(newState);
    _curState = newState;
  }

  /// Initialization the WebSockets connection with the server.
  ///
  /// Notes: (1) resetting [_forcedRetryUsed] here means a caller that auto-retries [ensureConnection] in a loop would
  /// trigger one forced token refresh per iteration; callers must not loop on it without a back-off. (2) A call that
  /// is superseded by a newer attempt completes with false even though the client may end up connected; observe
  /// [stateStream]/[curState] for the final outcome.
  Future<bool> openChannel() {
    _forcedRetryUsed = false;
    return _tryConnect();
  }

  /// Closes the WebSocket communication. The subscription is cancelled first so that closing a channel on purpose
  /// (a new connect attempt, dispose) is not mistaken for the server dropping it and does not trigger a reconnect.
  _resetChannel() {
    _channelSub?.cancel();
    _channelSub = null;
    _channel?.sink.close(WebSocketStatus.normalClosure).ignore();
    _channel = null;
  }

  /// Ensures that the ws is still connected.
  /// returns a future that completes to true if the WS is connected or false once the
  /// reconnection try, if needded is completed!
  Future<bool> ensureConnection() async {
    if (curState != ClientState.connected && curState != ClientState.connecting) {
      talker.info('$logPrefix WS not connected! connecting...');
      return openChannel();
    }
    return true;
  }

  /// Send a JsonRpc using futures
  /// Returns a future that completes to the response of the server
  /// Throws an TimeoutException if the server does not respond in time defined by
  /// [timeout] or the  [this.timeout] of the client

  Future<RpcResponse> sendJRpcMethod(String method, {dynamic params, Duration? timeout}) {
    timeout ??= this.timeout;

    var jsonRpc = _constructJsonRPCMessage(method, params: params);
    var mId = jsonRpc['id'];
    var completer = Completer<RpcResponse>();

    _pendingRequests[mId] = _Request(method, completer, StackTrace.current);

    talker.debug('$logPrefix Sending(Blocking) for method "$method" with ID $mId');
    _send(
      jsonEncode(jsonRpc),
      logAs: _sensitiveMethods.contains(method) ? jsonEncode({...jsonRpc, 'params': '<redacted>'}) : null,
    );
    // If the timeout is zero, dont enforce a timeout
    if (timeout == Duration.zero) {
      return completer.future;
    }
    return completer.future.timeout(timeout).onError<TimeoutException>((error, stackTrace) {
      _pendingRequests.remove(mId);
      throw JRpcTimeoutError('JRpcMethod($method) timed out after ${error.duration?.inSeconds} seconds');
    });
  }

  /// add a method listener for all(all=*) or given [method]
  void addMethodListener(RpcMethodListener callback, [String method = WILDCARD_METHOD]) {
    _methodListeners.putIfAbsent(method, () => ObserverList()).add(callback);
  }

  // removes the method that was previously added by addMethodListeners
  bool removeMethodListener(RpcMethodListener callback, [String? method]) {
    if (method == null) {
      var foundListeners = _methodListeners.values.where((element) => element.contains(callback));
      if (foundListeners.isEmpty) return true;
      return foundListeners.map((element) => element.remove(callback)).reduce((value, element) => value || element);
    }
    return _methodListeners[method]?.remove(callback) ?? false;
  }

  Future<void> identifyConnection(PackageInfo packageInfo, String? apiKey) async {
    if (_connectionIdentified) return;

    talker.info('$logPrefix Identifying connection');
    _connectionIdentified = true;


    try {
      await sendJRpcMethod(
        'server.connection.identify',
        params: {
          'client_name': 'Mobileraker-${Platform.operatingSystem}',
          'version': '${packageInfo.version}-${packageInfo.buildNumber}',
          'type': Platform.isMacOS || Platform.isWindows ? 'desktop' : 'mobile',
          'url': 'www.mobileraker.com',
          // Moonraker >= 0.11 revokes trusted-client auth if identify contains an
          // invalid api_key (including an empty string). Only send it if it's set.
          'api_key': ?apiKey?.trim().onlyLet((s) => s.isNotEmpty),
        },
      );
    } catch (e) {
      talker.error('$logPrefix Error while identifying connection: $e');
    }
  }

  /// [token] skips the supplier (used by the one forced-refresh reconnect, which already has the fresh token).
  ///
  /// Latest attempt wins: a call that is superseded by a newer one (the supplier await is a real gap) returns false
  /// without touching shared state or leaving a channel open.
  Future<bool> _tryConnect({String? token}) async {
    final gen = ++_connectGen;
    bool superseded() => gen != _connectGen;

    talker.info('$logPrefix Trying to connect');
    curState = ClientState.connecting;
    _resetChannel();

    final supplier = accessTokenSupplier;
    var effectiveHeaders = headers;
    String? usedToken;
    if (supplier != null) {
      try {
        token ??= await guardOidc(() => supplier());
      } on OidcException catch (e) {
        if (superseded()) return false;
        _updateError(e);
        return false;
      }
      if (superseded()) return false;
      if (token == null) {
        // Never connect with an empty/absent Bearer: the user has to sign in.
        _updateError(const OidcSignInRequiredException());
        return false;
      }
      usedToken = token;
      // Replace (case-insensitively) rather than add: a user header `authorization` would otherwise be sent twice.
      effectiveHeaders = {
        for (final e in headers.entries)
          if (e.key.toLowerCase() != 'authorization') e.key: e.value,
        'Authorization': 'Bearer $token',
      };
    }
    _effectiveHeaders = effectiveHeaders;
    _lastToken = usedToken;

    talker.info('$logPrefix Using headers $headersLogSafe');
    talker.info('$logPrefix Using timeout $timeout');

    // Since obico is not closing/terminating the websocket connection in case of statusCode errors like limit reached, we need to send a good old http request.
    if (clientType == ClientType.obico) {
      var obicoValid = await _obicoConnectionIsValid(_httpClient);
      if (superseded()) return false;
      if (!obicoValid) {
        talker.info('$logPrefix Obico connection is not valid, aborting opening of websocket');
        return false;
      }
    }

    if (_disposed) {
      talker.info('$logPrefix Client is already disposed, aborting opening of websocket');
      curState = ClientState.disconnected;
      return false;
    }

    final IOWebSocketChannel ioChannel;
    try {
      ioChannel = IOWebSocketChannel.connect(
        uri,
        headers: _effectiveHeaders,
        pingInterval: const Duration(seconds: pingInterval),
        connectTimeout: timeout,
        customClient: _httpClient,
      );
    } catch (e) {
      if (e case StateError(message: "Client is closed")) {
        talker.error('$logPrefix HTTPClient is closed, aborting opening of websocket');
        //TODO: We need to get a new HttpClient here...
      }

      talker.error('$logPrefix Error while connecting IOWebSocketChannel: $e');
      _updateError(e);
      return false;
    }

    _channel = ioChannel;

    ///
    /// Start listening to notifications / messages
    ///
    _channelSub = ioChannel.stream.listen(
      _onChannelMessage,
      onError: _onChannelError,
      onDone: () => _onChannelDone(ioChannel),
    );

    return ioChannel.ready.then((value) {
      if (superseded()) {
        // A newer attempt already closed this channel (its _resetChannel); make sure nothing stays open.
        ioChannel.sink.close(WebSocketStatus.normalClosure).ignore();
        return false;
      }
      _forcedRetryUsed = false;
      curState = ClientState.connected;
      talker.info('$logPrefix IOWebSocketChannel reported READY!');
      return true;
    }, onError: (_, __) {
      talker.info('$logPrefix IOWebSocketChannel reported NOT READY!');
      return false;
    });
  }

  Map<String, dynamic> _constructJsonRPCMessage(String method, {dynamic params}) =>
      {'jsonrpc': '2.0', 'id': _idCounter++, 'method': method, if (params != null) 'params': params};

  /// Methods whose params (passwords) must not end up in the log.
  static const Set<String> _sensitiveMethods = {'machine.sudo.password'};

  /// Sends a message to the server, [logAs] is logged in place of the message if given.
  _send(String message, {String? logAs}) {
    talker.debug('$logPrefix >>> ${logAs ?? message}');
    _channel?.sink.add(message);
  }

  int _recivdBytes = 0;

  /// CB for called for each new message from the channel/ws
  _onChannelMessage(message) {
    Map<String, dynamic> result = jsonDecode(message);
    int? mId = result['id'];
    String? method = result['method'];
    Map<String, dynamic>? error = result['error'];
    talker.debug('$logPrefix @Rec (messageId: $mId, method: $method): $message');

    if (kDebugMode) {
      final int messageLength = message.length;
      _recivdBytes += messageLength;
      // talker.info('$logPrefix ${message.length}@Rec  (Total: $_recivdBytes) (messageId: $mId, method: $method)');
    }

    if (method != null) {
      _methodListeners[method]?.forEach((e) => e(result));
      _methodListeners[WILDCARD_METHOD]?.forEach((e) => e(result));
    } else if (error != null || mId != null) {
      _completerCallback(result, err: error);
    }
  }

  /// Helper method used as callback if a normal async/future send is requested
  _completerCallback(Map<String, dynamic> response, {Map<String, dynamic>? err}) {
    var mId = response['id'];
    talker.debug('$logPrefix Received(Blocking) for id: "$mId"');
    if (_pendingRequests.containsKey(mId)) {
      var request = _pendingRequests.remove(mId)!;
      if (err != null) {
        // talker.error('Completing $mId with error $err,\n${StackTrace.current}',);
        request.completer.completeError(JRpcError(err['code'], err['message']), request.stacktrace);
      } else {
        response = switch (response['result']) {
          // do some trickery here because the gcode response (Why idk) returns `result:ok` instead of an empty map/wrapped in a map..
          'ok' => {...response, 'result': <String, dynamic>{}},
          // Some trickery for spoolman API
          List() => {
              ...response,
              'result': <String, dynamic>{'list': response['result']}
            },
          _ => response
        };

        request.completer.complete(RpcResponse.fromJson(response));
      }
    } else {
      talker.warning('$logPrefix Received response for unknown id "$mId"');
    }
  }

  _onChannelDone(WebSocketChannel ioChannel) async {
    // A channel that was replaced (new connect attempt) closing is not a lost connection.
    if (!identical(ioChannel, _channel)) return;
    if (_disposed) {
      talker.info('$logPrefix WS-Stream is DONE!');
      return;
    }
    var closedNormally = await ioChannel.ready.then((value) => true, onError: (_, __) => false);
    if (closedNormally) {
      _onChannelClosedNormally(ioChannel);
    } else {
      _onChannelClosedAbnormally();
    }
  }

  _onChannelClosedNormally(WebSocketChannel ioChannel) {
    var closeCode = ioChannel.closeCode;
    var closeReason = ioChannel.closeReason;

    talker.info('$logPrefix WS-Stream closed normal! Code: $closeCode, Reason: $closeReason');

    ClientState t = curState;
    if (t != ClientState.error) {
      t = ClientState.disconnected;
    }
    if (!_stateStream.isClosed) curState = t;
    // Can not reconnect if the close code is 1002 (protocol error)
    if (closeCode == 1002) {
      talker.info('$logPrefix Reconnecting is not possible, because the close code is 1002 (protocol error)');
      return;
    }
    // Not openChannel(): an automatic reconnect is not an explicit one and must not reset the forced-retry budget.
    _tryConnect();
  }

  _onChannelClosedAbnormally() async {
    talker.info('$logPrefix WS-Stream closed abnormally!');
    // Here we figure out exactly what is the problem!
    var httpUri = uri.toHttpUri();
    // Everything below is about THIS closed channel. If a newer connect attempt starts while the probe is in flight,
    // its outcome is stale: it must neither trigger a forced refresh nor flip the newer attempt's state to error.
    final gen = _connectGen;
    final staleToken = _lastToken;
    try {
      talker.warning('$logPrefix Sending GET to ${httpUri.obfuscate()} to determine error reason');
      var request = await _httpClient.openUrl('GET', httpUri);
      // OIDC: a redirect to the IdP must be seen as such (auth failure), not followed into a 200 login page.
      if (accessTokenSupplier != null) request.followRedirects = false;
      _effectiveHeaders.forEach((key, value) {
        request.headers.add(key, value);
      });

      HttpClientResponse response = await request.close();
      talker.info('$logPrefix Got Response to determine error reason: ${response.statusCode}');
      if (gen != _connectGen) {
        talker.info('$logPrefix Ignoring probe result: a newer connect attempt has started');
        return;
      }
      if (accessTokenSupplier != null && _isAuthRejection(response, httpUri)) {
        await _retryAfterAuthRejection(gen, staleToken);
        return;
      }
      verifyHttpResponseCodes(response.statusCode, clientType);
      // openChannel(); // If no exception was thrown, we just try again!
    } catch (e) {
      if (gen != _connectGen) return;
      _updateError(e);
    }
  }

  /// One forced-refresh reconnect with the token the proxy just rejected passed as stale. A second rejection, no
  /// fresh token or a sign-in required outcome ends in [ClientState.error] with an [OidcException] as [errorReason],
  /// and nothing reconnects until the next explicit [openChannel]/[ensureConnection].
  Future<void> _retryAfterAuthRejection(int gen, String? stale) async {
    if (_disposed) return;
    if (_forcedRetryUsed) {
      talker.warning('$logPrefix Handshake rejected again after token refresh, sign-in required');
      _updateError(const OidcSignInRequiredException());
      return;
    }
    _forcedRetryUsed = true;
    final String? fresh;
    try {
      fresh = await guardOidc(() => accessTokenSupplier!(forceRefresh: true, staleToken: stale));
    } on OidcException catch (e) {
      // A transient failure (offline, storage, token endpoint down) did not show that the token is bad: the next
      // connect must get its forced refresh again.
      if (e is OidcNetworkException || e is OidcStorageException || e is OidcUnexpectedException || e is OidcTokenException || e is OidcDiscoveryException) {
        _forcedRetryUsed = false;
      }
      if (gen == _connectGen) _updateError(e);
      return;
    }
    if (gen != _connectGen) return; // an explicit connect started meanwhile and owns the state now
    if (fresh == null || fresh == stale) {
      _updateError(const OidcSignInRequiredException());
      return;
    }
    if (_disposed) return;
    talker.info('$logPrefix Handshake rejected by auth proxy, reconnecting once with a refreshed token');
    await _tryConnect(token: fresh);
  }

  /// 401, or a redirect that leaves the host (an IdP login page).
  ///
  /// Known limitation: an IdP on the SAME host as the printer cannot be told apart from an ordinary redirect of the
  /// application itself, so a same-host redirect is NOT treated as an auth failure (no forced refresh). Treating every
  /// same-host redirect as one would turn normal Moonraker redirects into refresh loops.
  static bool _isAuthRejection(HttpClientResponse response, Uri requestUri) {
    final status = response.statusCode;
    if (status == 401) return true;
    if (status < 300 || status >= 400) return false;
    final location = response.headers.value('location');
    if (location == null) return false;
    final target = Uri.tryParse(location);
    if (target == null || !target.hasAuthority) return false; // relative: same host
    return target.host != requestUri.host;
  }

  _onChannelError(error) async {
    talker.warning('$logPrefix Got channel error $error');
    // _updateError(error);
  }

  _updateError(error) {
    if (_disposed) return;
    talker.error('$logPrefix WS-Stream error: $error');
    errorReason = error;
    curState = ClientState.error;
  }

  Future<bool> _obicoConnectionIsValid(HttpClient client) async {
    var httpUri = uri.toHttpUri().replace(path: '/server/info');

    try {
      talker.warning('$logPrefix Sending GET to ${httpUri.obfuscate()} to determine obico statusCode');

      var request = await client.openUrl('GET', httpUri);
      headers.forEach((key, value) {
        request.headers.add(key, value);
      });
      HttpClientResponse response = await request.close();
      talker.info('$logPrefix Got Response to determine obico statusCode: ${response.statusCode}');

      verifyHttpResponseCodes(response.statusCode, clientType);
    } catch (e) {
      _updateError(e);
      return false;
    }
    return true;
  }

  dispose() async {
    _disposed = true;

    if (_pendingRequests.isNotEmpty) {
      talker.info(
          '$logPrefix Found ${_pendingRequests.length} hanging requests, waiting for them before completly disposing client');
      try {
        await Future.wait(_pendingRequests.values.map((e) => e.completer.future)).timeout(const Duration(seconds: 30));
      } on TimeoutException catch (_) {
        talker.info('$logPrefix Was unable to complete all hanging JRPC requests after 30sec...');
      } on JRpcError catch (_) {
        // Just catch the JRPC errors that might be returned in the futures to prevent async gap errors...
        // These errors should be handled in the respective caller!
      } finally {
        talker.info('$logPrefix All hanging requests finished!');
      }
    }

    _pendingRequests.forEach((key, value) => value.completer.completeError(
        StateError('Websocket is closing, request id=$key, method ${value.method} never got an response!'),
        StackTrace.current));
    _methodListeners.clear();
    _channelSub?.cancel();

    _resetChannel();
    _stateStream.close();
    _httpClient.close();
    talker.info('$logPrefix JsonRpcClient disposed!');
  }

  String get logPrefix => '[$clientType@${uri.obfuscate()} #${identityHashCode(this)}]';

  String get headersLogSafe => headersLogSafeOf(_effectiveHeaders.isEmpty ? headers : _effectiveHeaders);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is JsonRpcClient &&
          runtimeType == other.runtimeType &&
          clientType == other.clientType &&
          uri == other.uri &&
          timeout == other.timeout &&
          mapEquals(headers, other.headers) &&
          _httpClient == other._httpClient &&
          errorReason == other.errorReason &&
          _disposed == other._disposed &&
          _channel == other._channel &&
          _channelSub == other._channelSub &&
          _idCounter == other._idCounter &&
          _stateStream == other._stateStream &&
          mapEquals(_methodListeners, other._methodListeners) &&
          mapEquals(_pendingRequests, other._pendingRequests) &&
          _curState == other._curState;

  @override
  int get hashCode =>
      clientType.hashCode ^
      uri.hashCode ^
      timeout.hashCode ^
      _httpClient.hashCode ^
      headers.hashCode ^
      errorReason.hashCode ^
      _disposed.hashCode ^
      _channel.hashCode ^
      _channelSub.hashCode ^
      _idCounter.hashCode ^
      _stateStream.hashCode ^
      _methodListeners.hashCode ^
      _pendingRequests.hashCode ^
      _curState.hashCode;
}

class _Request {
  final String method;
  final Completer<RpcResponse> completer;
  final StackTrace stacktrace;

  _Request(this.method, this.completer, this.stacktrace);
}


/// Headers formatted for logs. Authorization (Basic or Bearer) is redacted completely, everything else is obfuscated.
String headersLogSafeOf(Map<String, dynamic> headers) => '{${headers.entries.map((e) {
  final value = e.key.toLowerCase() == 'authorization' ? '********' : e.value.toString().obfuscate(5);
  return '${e.key}: $value';
}).join(', ')}}';
