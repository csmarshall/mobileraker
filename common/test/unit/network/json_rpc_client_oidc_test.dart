/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:io';

import 'package:common/network/json_rpc_client.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/util/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:talker_flutter/talker_flutter.dart';

/// Real loopback server: upgrades to a websocket only with `Authorization: Bearer good`.
class _Server {
  _Server._(this._server, this.rejectWith);

  final HttpServer _server;
  final int rejectWith; // 401 or 302
  final List<String?> upgradeAuth =
      []; // Authorization of every request that tried to upgrade
  final List<String?> probeAuth =
      []; // Authorization of plain (non-upgrade) requests
  final List<WebSocket> sockets = [];

  /// Number of Authorization header values on every upgrade request.
  final List<int> upgradeAuthCounts = [];

  /// If set, plain (non-upgrade) probe requests are held until it completes.
  Completer<void>? probeGate;

  static Future<_Server> start({int rejectWith = 401}) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final s = _Server._(server, rejectWith);
    server.listen(s._handle);
    return s;
  }

  Uri get wsUri => Uri.parse('ws://127.0.0.1:${_server.port}/websocket');

  int get attempts => upgradeAuth.length;

  Future<void> _handle(HttpRequest req) async {
    final all = req.headers['authorization'];
    final auth = all == null ? null : all.join(', ');
    final isUpgrade = WebSocketTransformer.isUpgradeRequest(req);
    if (isUpgrade) upgradeAuthCounts.add(all?.length ?? 0);
    (isUpgrade ? upgradeAuth : probeAuth).add(auth);
    if (!isUpgrade && probeGate != null) await probeGate!.future;
    if (auth == 'Bearer good') {
      if (isUpgrade) {
        sockets.add(await WebSocketTransformer.upgrade(req));
      } else {
        req.response.statusCode = 400;
        await req.response.close();
      }
      return;
    }
    req.response.statusCode = rejectWith;
    if (rejectWith == 302) {
      req.response.headers.set('location', 'http://idp.invalid/login');
    }
    await req.response.close();
  }

  Future<void> close() async {
    for (final s in sockets) {
      await s.close();
    }
    await _server.close(force: true);
  }
}

Future<void> _waitFor(bool Function() cond) async {
  for (var i = 0; i < 200 && !cond(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  late _Server server;
  late List<JsonRpcClient> clients;

  setUpAll(() {
    talker = Talker(
      logger: TalkerLogger(
        settings: TalkerLoggerSettings(
          level: LogLevel.debug,
          enableColors: false,
        ),
      ),
    );
  });

  JsonRpcClient make({
    AccessTokenSupplier? supplier,
    Map<String, dynamic> headers = const {},
  }) {
    final c = JsonRpcClient(
      uri: server.wsUri,
      headers: headers,
      accessTokenSupplier: supplier,
      timeout: const Duration(seconds: 2),
    );
    clients.add(c);
    return c;
  }

  setUp(() => clients = []);
  tearDown(() async {
    for (final c in clients) {
      await c.dispose();
    }
    await server.close();
  });

  group('401 handshake', () {
    setUp(() async => server = await _Server.start());

    test('supplier token is sent on connect', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async =>
            'good',
      );
      expect(await client.openChannel(), isTrue);
      expect(server.upgradeAuth, ['Bearer good']);
      expect(client.curState, ClientState.connected);
    });

    test('the supplier is asked again on every connect', () async {
      var token = 'good';
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async =>
            token,
      );
      expect(await client.openChannel(), isTrue);
      token = 'other';
      await client.openChannel();
      expect(server.upgradeAuth.take(2), ['Bearer good', 'Bearer other']);
    });

    test(
      'static-only client is unchanged (static headers, no Authorization added)',
      () async {
        final client = make(headers: {'X-Test': 'a'});
        expect(await client.openChannel(), isFalse);
        expect(server.upgradeAuth, [null]);
        await _waitFor(() => client.curState == ClientState.error);
        expect(client.curState, ClientState.error);
        expect(client.errorReason, isNot(isA<OidcException>()));
        expect(server.probeAuth, [null]);
      },
    );

    test(
      '401 -> one forced refresh with the stale token -> reconnect succeeds',
      () async {
        final calls = <(bool, String?)>[];
        final client = make(
          supplier: ({bool forceRefresh = false, String? staleToken}) async {
            calls.add((forceRefresh, staleToken));
            return forceRefresh ? 'good' : 'expired';
          },
        );
        await client.openChannel();
        await _waitFor(() => client.curState == ClientState.connected);
        expect(client.curState, ClientState.connected);
        expect(calls, [(false, null), (true, 'expired')]);
        expect(server.upgradeAuth, ['Bearer expired', 'Bearer good']);
        // The probe carried the same effective headers as the handshake.
        expect(server.probeAuth, ['Bearer expired']);
      },
    );

    test(
      'persistent 401 -> sign-in required, bounded attempts, no loop',
      () async {
        var n = 0;
        final client = make(
          supplier: ({bool forceRefresh = false, String? staleToken}) async =>
              'bad${n++}',
        );
        await client.openChannel();
        await _waitFor(() => client.errorReason is OidcSignInRequiredException);
        expect(client.curState, ClientState.error);
        expect(client.errorReason, isA<OidcSignInRequiredException>());
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(server.attempts, 2);
        expect(n, 2);
      },
    );

    test(
      'supplier returning null after the 401 -> sign-in required, no second connect',
      () async {
        final client = make(
          supplier: ({bool forceRefresh = false, String? staleToken}) async =>
              forceRefresh ? null : 'expired',
        );
        await client.openChannel();
        await _waitFor(() => client.errorReason is OidcSignInRequiredException);
        expect(client.errorReason, isA<OidcSignInRequiredException>());
        expect(server.attempts, 1);
      },
    );

    test('supplier null up front -> no connect attempt at all', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async =>
            null,
      );
      expect(await client.openChannel(), isFalse);
      expect(client.errorReason, isA<OidcSignInRequiredException>());
      expect(client.curState, ClientState.error);
      expect(server.attempts, 0);
      expect(server.probeAuth, isEmpty);
    });

    test(
      'supplier throwing an OidcException surfaces it without connecting',
      () async {
        final client = make(
          supplier: ({bool forceRefresh = false, String? staleToken}) async =>
              throw const OidcNetworkException('offline'),
        );
        expect(await client.openChannel(), isFalse);
        expect(client.errorReason, isA<OidcNetworkException>());
        expect(server.attempts, 0);
      },
    );

    test('a network-failed forced refresh does not burn the single forced retry: a later genuine 401 still gets one',
        () async {
      var failNextForced = true;
      var round = 0;
      final forced = <String?>[];
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async {
          if (!forceRefresh) return 'expired${round++}';
          forced.add(staleToken);
          if (failNextForced) {
            failNextForced = false;
            throw const OidcNetworkException('offline');
          }
          return 'good';
        },
      );
      await client.openChannel();
      await _waitFor(() => client.errorReason is OidcNetworkException);
      expect(client.errorReason, isA<OidcNetworkException>());
      expect(client.curState, ClientState.error);

      // Network is back; the next explicit connect meets a genuine 401 and must still get its forced refresh.
      await client.openChannel();
      await _waitFor(() => client.curState == ClientState.connected);
      expect(client.curState, ClientState.connected);
      expect(forced, ['expired0', 'expired1']);
    });

    test('a stale probe (attempt A) answering 401 after attempt B started neither refreshes nor flips B to error', () async {
      server.probeGate = Completer<void>();
      final forcedCalls = <String?>[];
      var plain = 0;
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async {
          if (forceRefresh) {
            forcedCalls.add(staleToken);
            return 'other-good';
          }
          return plain++ == 0 ? 'expired' : 'good';
        },
      );
      await client.openChannel(); // A: 401, its probe is now held by the server
      await _waitFor(() => server.probeAuth.isNotEmpty);
      expect(server.probeAuth, ['Bearer expired']);

      expect(await client.openChannel(), isTrue); // B connects with a good token
      server.probeGate!.complete(); // A's probe now answers 401
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(forcedCalls, isEmpty);
      expect(client.curState, ClientState.connected);
      expect(client.errorReason, isNull);
      expect(server.sockets.where((s) => s.readyState == WebSocket.open), hasLength(1));
    });

    test('an explicit openChannel after a spent forced retry gets a fresh forced retry (open-time reset)', () async {
      var round = 0;
      var sameTokenOnForce = true;
      final forced = <String?>[];
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async {
          if (!forceRefresh) return 'expired${round++}';
          forced.add(staleToken);
          // First time the "refresh" yields the very token that was rejected: a real rejected->refreshed->rejected end.
          return sameTokenOnForce ? staleToken : 'good';
        },
      );
      await client.openChannel();
      await _waitFor(() => client.errorReason is OidcSignInRequiredException);
      expect(client.errorReason, isA<OidcSignInRequiredException>());

      sameTokenOnForce = false; // the user signed in again meanwhile
      await client.openChannel();
      await _waitFor(() => client.curState == ClientState.connected);
      expect(client.curState, ClientState.connected);
      expect(forced, ['expired0', 'expired1']);
    });

    test('overlapping openChannel calls leave exactly one live channel', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          return 'good';
        },
      );
      final a = client.openChannel();
      final b = client.openChannel();
      await Future.wait([a, b]);
      await _waitFor(() => client.curState == ClientState.connected);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(client.curState, ClientState.connected);
      final live = server.sockets.where((s) => s.readyState == WebSocket.open).length;
      expect(live, 1);
    });

    test('a non-OidcException from the supplier ends in an OidcException error state, not stuck in connecting', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async => throw StateError('SECRET-detail'),
      );
      expect(await client.openChannel(), isFalse);
      expect(client.curState, ClientState.error);
      expect(client.errorReason, isA<OidcUnexpectedException>());
      expect(client.errorReason.toString(), isNot(contains('SECRET')));
      expect(server.attempts, 0);
    });

    test('a non-OidcException from the forced refresh also ends in an error state', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async =>
            forceRefresh ? throw StateError('x') : 'expired',
      );
      await client.openChannel();
      await _waitFor(() => client.errorReason is OidcUnexpectedException);
      expect(client.errorReason, isA<OidcUnexpectedException>());
      expect(client.curState, ClientState.error);
    });

    test('user headers containing a lowercase authorization are replaced, never duplicated', () async {
      final client = make(
        headers: {'authorization': 'Basic abc', 'X-Test': 'a'},
        supplier: ({bool forceRefresh = false, String? staleToken}) async => 'good',
      );
      expect(await client.openChannel(), isTrue);
      expect(server.upgradeAuth, ['Bearer good']);
      expect(server.upgradeAuthCounts, [1]);
    });

    test('Authorization / token never appear in the log', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async =>
            forceRefresh ? 'good' : 'sekrit-expired',
      );
      await client.openChannel();
      await _waitFor(() => client.curState == ClientState.connected);
      final log = talker.history.map((e) => e.message ?? '').join('\n');
      expect(log, contains('Using headers'));
      expect(log, isNot(contains('sekrit-expired')));
      expect(log, isNot(contains('Bearer')));
      expect(client.headersLogSafe, isNot(contains('good')));
    });

    test(
      'an open websocket stays open (no reconnect when the token would expire)',
      () async {
        var asked = 0;
        final client = make(
          supplier: ({bool forceRefresh = false, String? staleToken}) async {
            asked++;
            return 'good';
          },
        );
        await client.openChannel();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(client.curState, ClientState.connected);
        expect(asked, 1);
      },
    );
  });

  group('302 handshake', () {
    setUp(() async => server = await _Server.start(rejectWith: 302));

    test(
      'cross-host redirect counts as auth failure and is not followed',
      () async {
        final client = make(
          supplier: ({bool forceRefresh = false, String? staleToken}) async =>
              forceRefresh ? 'good' : 'expired',
        );
        await client.openChannel();
        await _waitFor(() => client.curState == ClientState.connected);
        expect(client.curState, ClientState.connected);
        expect(server.upgradeAuth, ['Bearer expired', 'Bearer good']);
      },
    );

    test('persistent redirect -> sign-in required', () async {
      final client = make(
        supplier: ({bool forceRefresh = false, String? staleToken}) async =>
            'nope${DateTime.now().microsecondsSinceEpoch}',
      );
      await client.openChannel();
      await _waitFor(() => client.errorReason is OidcSignInRequiredException);
      expect(client.errorReason, isA<OidcSignInRequiredException>());
      expect(server.attempts, 2);
    });
  });
}
