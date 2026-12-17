/*
 * Copyright (c) 2023-2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:common/data/dto/obico/platform_info.dart';
import 'package:common/data/dto/octoeverywhere/app_connection_info_response.dart';
import 'package:common/data/dto/octoeverywhere/app_portal_result.dart';
import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/octoeverywhere.dart';
import 'package:common/exceptions/obico_exception.dart';
import 'package:common/exceptions/octo_everywhere_exception.dart';
import 'package:common/network/dio_provider.dart';
import 'package:common/network/http_client_factory.dart';
import 'package:common/network/json_rpc_client.dart';
import 'package:common/service/app_router.dart';
import 'package:common/service/demo/demo_printer.dart';
import 'package:common/service/firebase/remote_config.dart';
import 'package:common/service/machine_service.dart';
import 'package:common/service/obico/obico_tunnel_service.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/octoeverywhere/app_connection_service.dart';
import 'package:common/service/payment_service.dart';
import 'package:common/service/ui/snackbar_service_interface.dart';
import 'package:common/ui/theme/theme_pack.dart';
import 'package:common/util/extensions/dio_options_extension.dart';
import 'package:common/util/extensions/object_extension.dart';
import 'package:common/util/extensions/ref_extension.dart';
import 'package:common/util/extensions/uri_extension.dart';
import 'package:common/util/logger.dart';
import 'package:common/util/misc.dart';
import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:hashlib/hashlib.dart';
import 'package:hashlib_codecs/hashlib_codecs.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:mobileraker/routing/app_router.dart';
// import 'package:mobileraker/ui/screens/printers/components/http_headers.dart';
import 'package:mobileraker/ui/screens/printers/add/printers_add_oidc_controller.dart';
import 'package:mobileraker/ui/screens/qr_scanner/qr_scanner_page.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

// import '../components/ssl_settings.dart';

part 'printers_add_controller.freezed.dart';
part 'printers_add_controller.g.dart';

/// The https address to adopt when [target] (a redirect location) only upgrades [typed] from http to https on the SAME
/// host: port 80 -> 443, or the same explicit port. Null for anything else (downgrade, other host, other port).
Uri? httpsUpgradeOf(Uri typed, Uri target) {
  if (typed.scheme != 'http' || target.scheme != 'https' || typed.host != target.host) return null;
  final defaultPorts = typed.port == 80 && target.port == 443;
  if (!defaultPorts && typed.port != target.port) return null;
  return Uri(
    scheme: 'https',
    host: typed.host,
    port: target.hasPort && target.port != 443 ? target.port : null,
    path: typed.path,
    query: typed.hasQuery ? typed.query : null,
  );
}

@riverpod
GlobalKey<FormBuilderState> formKey(Ref _) {
  return GlobalKey<FormBuilderState>();
}

@riverpod
class PrinterAddViewController extends _$PrinterAddViewController {
  @override
  PrinterAddState build() {
    var isSupporter = ref.watch(isSupporterProvider);
    var maxNonSupporterMachines = ref.watch(remoteConfigIntProvider('non_suporters_max_printers'));
    if (!isSupporter && maxNonSupporterMachines > 0) {
      // The demo printer never counts towards the limit.
      ref.read(allMachinesProvider.selectAsync((data) => data.where((m) => !m.isDemo).length)).then((value) {
        if (value >= maxNonSupporterMachines) {
          state = state.copyWith(
            nonSupporterError: tr(
              'components.supporter_only_feature.printer_add',
              args: [maxNonSupporterMachines.toString()],
            ),
          );
        }
      });
    }
    talker.info('PrinterAddViewController.build()');
    return const PrinterAddState();
  }

  onStepTapped(int step) {
    if (state.nonSupporterError != null) return;
    state = state.copyWith(step: step);
  }

  previousStep() {
    if (state.nonSupporterError != null) return;
    state = state.copyWith(step: max(0, state.step - 1));
  }

  addFromOcto() async {
    if (state.nonSupporterError != null) return;
    state = state.copyWith(step: 3);
    var appConnectionService = ref.read(appConnectionServiceProvider);

    try {
      AppPortalResult appPortalResult = await appConnectionService.linkAppWithOcto();
      AppConnectionInfoResponse appConnectionInfo = await appConnectionService.getInfo(appPortalResult.appApiToken);

      var infoResult = appConnectionInfo.result;
      var localIp = infoResult.printerLocalIp;
      talker.info('OctoEverywhere returned Local IP: $localIp');

      if (localIp == null) {
        throw const OctoEverywhereException(
          'Could not retrieve Printer\'s local IP.',
        );
      }

      var httpUri = buildMoonrakerHttpUri(localIp);
      if (httpUri == null) {
        throw const OctoEverywhereException(
          'Could not retrieve Printer\'s local IP.',
        );
      }

      var machine = Machine(
        uuid: Uuid().v4(),
        name: infoResult.printerName,
        httpUri: httpUri,
        octoEverywhere: OctoEverywhere.fromDto(appPortalResult),
      );
      machine = await ref.read(machineServiceProvider).addMachine(machine);
      state = state.copyWith(addedMachine: true, machineToAdd: machine);
    } on OctoEverywhereException catch (e, s) {
      talker.error('Error while trying to add printer via Octo', e, s);
      _thirdPartyAddError('OctoEverywhere-Error:', e.message);
    } catch (e, s) {
      talker.error('Error while trying to add printer via Octo', e, s);
      _thirdPartyAddError('Error:', e.toString());
    }
  }

  addFromObico() async {
    if (state.nonSupporterError != null) return;
    state = state.copyWith(step: 3);
    var keepAliveExternally = ref.keepAliveExternally(obicoTunnelServiceProvider());
    var tunnelService = keepAliveExternally.read();

    try {
      var tunnel = await tunnelService.linkApp();
      talker.info('Tunnel to obico was established successfully!');
      PlatformInfo platformInfo = await tunnelService.retrievePlatformInfo(tunnel);
      talker.info('Local Platform Info used by obico client app: $platformInfo');

      // Build via Uri so IPv6 hosts are bracketed correctly
      var localAddress = Uri(scheme: 'http', host: platformInfo.host, port: platformInfo.port);
      var httpUri = buildMoonrakerHttpUri(localAddress.toString());
      if (httpUri == null) {
        throw const ObicoException('Could not retrieve Printer\'s local IP.');
      }

      var machine = Machine(
        uuid: Uuid().v4(),
        name: platformInfo.name ?? 'Obico Printer',
        httpUri: httpUri,
        obicoTunnel: tunnel,
      );
      machine = await ref.read(machineServiceProvider).addMachine(machine);
      state = state.copyWith(addedMachine: true, machineToAdd: machine);
    } on ObicoException catch (e, s) {
      talker.error('Error while trying to add printer via Obico', e, s);
      _thirdPartyAddError('Obico-Error:', e.message);
    } catch (e, s) {
      talker.error('Error while trying to add printer via Obico', e, s);
      _thirdPartyAddError('Error', e.toString());
    } finally {
      keepAliveExternally.close();
    }
  }

  void onPopInvoked(bool isPop, Object? _) {
    if (!isPop) previousStep();
  }

  selectMode(bool isExpert) {
    if (isExpert != state.isExpert) {
      ref.invalidate(formKeyProvider);
    }
    state = state.copyWith(isExpert: isExpert, step: 1);
  }

  provideMachine(Machine machine) {
    talker.info('provideMachine got: $machine');
    state = state.copyWith(step: state.step + 1, machineToAdd: machine);
  }

  /// Replaces the machine under construction without advancing the wizard (e.g. after attaching an OIDC login).
  /// Switches the machine under construction to the https address its server redirected to (see [httpsUpgradeOf]).
  /// Returns false (and changes nothing) if [target] is not a pure scheme upgrade of the current address.
  bool adoptHttpsUpgrade(Uri target) {
    final machine = state.machineToAdd;
    final upgraded = machine == null ? null : httpsUpgradeOf(machine.httpUri, target);
    if (machine == null || upgraded == null) return false;
    final remote = machine.remoteInterface;
    final remoteUpgraded = remote == null ? null : httpsUpgradeOf(remote.remoteUri, target);
    state = state.copyWith(
      upgradedToHttps: true,
      machineToAdd: machine.copyWith(
        httpUri: upgraded,
        remoteInterface: remote == null ? null : (remoteUpgraded == null ? remote : remote.copyWith(remoteUri: remoteUpgraded)),
      ),
    );
    return true;
  }

  void replaceMachine(Machine machine) {
    state = state.copyWith(machineToAdd: machine);
  }

  submitMachine() async {
    if (state.nonSupporterError != null) return;
    talker.info('Submitting machine');
    state = state.copyWith(step: state.step + 1);
    await ref.read(machineServiceProvider).addMachine(state.machineToAdd!);
    state = state.copyWith(addedMachine: true);
  }

  goToDashboard() {
    ref.read(goRouterProvider).goNamed(AppRoute.dashBoard.name);
  }

  _thirdPartyAddError(String title, String message) {
    ref.read(snackBarServiceProvider).show(SnackBarConfig(
          type: SnackbarType.error,
          title: title,
          message: message,
        ));
    state = state.copyWith(step: 0);
  }
}

@riverpod
class SimpleFormController extends _$SimpleFormController {
  static String formKey = 'simple';

  FormBuilderState get _formState => ref.read(formKeyProvider).currentState!;

  FormBuilderFieldState get _displayNameField => _formState.fields['simple.name']!;

  FormBuilderFieldState get _urlField => _formState.fields['simple.url']!;

  FormBuilderFieldState get _apiKeyField => _formState.fields['simple.apikey']!;

  @override
  SimpleFormState build() => const SimpleFormState();

  toggleProtocol() {
    state = state.copyWith(isHttps: !state.isHttps);
  }

  openQrScanner(BuildContext context) async {
    Barcode? qr = await Navigator.of(context).push(MaterialPageRoute(builder: (ctx) => const QrScannerPage()));
    if (qr?.rawValue != null) {
      _apiKeyField.didChange(qr!.rawValue);
    }
  }

  proceed() {
    if (!_formState.saveAndValidate()) return;

    ref.read(printerAddViewControllerProvider.notifier).provideMachine(Machine(
        uuid: Uuid().v4(),
          name: _displayNameField.transformedValue,
          httpUri: buildMoonrakerHttpUri(
            '${state.scheme}${_urlField.transformedValue}',
          )!,
          apiKey: _apiKeyField.transformedValue,
        ));
  }

  void focusNext(String key, FocusNode fieldNode, FocusNode nextNode) {
    if (_formState.fields[key]?.validate() == true) {
      nextNode.requestFocus();
    } else {
      fieldNode.requestFocus();
    }
  }
}

@riverpod
class AdvancedFormController extends _$AdvancedFormController {
  static String formKey = 'advanced';

  FormBuilderState get _formState => ref.read(formKeyProvider).currentState!;

  FormBuilderFieldState get _displayNameField => _formState.fields['advanced.name']!;

  FormBuilderFieldState get _httpField => _formState.fields['advanced.http']!;

  FormBuilderFieldState get _wsField => _formState.fields['advanced.ws']!;

  FormBuilderFieldState get _apiKeyField => _formState.fields['advanced.apikey']!;

  FormBuilderFieldState get _localTimeoutField => _formState.fields['advanced.localTimeout']!;

  @override
  AdvancedFormState build() {
    var pState = ref.read(printerAddViewControllerProvider);

    if (pState.machineToAdd != null) {
      return AdvancedFormState(
        headers: pState.machineToAdd!.httpHeaders,
        trustUntrustedCertificate: pState.machineToAdd!.trustUntrustedCertificate,
        pinnedCertificateDER: pState.machineToAdd!.pinnedCertificateDERBase64,
      );
    }

    return const AdvancedFormState();
  }

  openQrScanner(BuildContext context) async {
    Barcode? qr = await Navigator.of(context).push(MaterialPageRoute(builder: (ctx) => const QrScannerPage()));
    if (qr?.rawValue != null) {
      _apiKeyField.didChange(qr!.rawValue);
    }
  }

  proceed() {
    if (!_formState.saveAndValidate()) return;
    var httpInput = _httpField.transformedValue;

    // var headers = ref.read(headersControllerProvider(state.headers));
    // var sslSettings =
    //     ref.read(sslSettingsControllerProvider(state.pinnedCertificateDER, state.trustUntrustedCertificate));

    ref.read(printerAddViewControllerProvider.notifier).provideMachine(Machine(
        uuid: Uuid().v4(),
          name: _displayNameField.transformedValue,
          httpUri: buildMoonrakerHttpUri(httpInput)!,
          apiKey: _apiKeyField.transformedValue,
          timeout: _localTimeoutField.transformedValue,
          // httpHeaders: headers,
          // trustUntrustedCertificate: sslSettings.trustSelfSigned,
          // pinnedCertificateDERBase64: sslSettings.certificateDER,
        ));
  }

  void focusNext(String key, FocusNode fieldNode, [FocusNode? nextNode = null]) {
    if (_formState.fields[key]?.validate() == true) {
      if (nextNode != null) {
        nextNode.requestFocus();
      } else {
        fieldNode.nextFocus();
      }
    } else {
      fieldNode.requestFocus();
    }
  }
}

@riverpod
class TestConnectionController extends _$TestConnectionController {
  StreamSubscription? _testConnectionRPCState;
  late JsonRpcClient _client;
  late HttpClient _httpClient;
  late Map<String, String> _httpHeaders;
  AccessTokenSupplier? _oidcTokenSupplier;

  @override
  TestConnectionState build() {
    PrinterAddState printerAddState = ref.watch(printerAddViewControllerProvider);
    var machineToAdd = printerAddState.machineToAdd;
    if (machineToAdd == null) {
      throw ArgumentError(
        'Expected the machine to add to be available. However it is null?',
      );
    }

    TestConnectionState s;

    final baseOptions = BaseOptions(
      baseUrl: machineToAdd.httpUri.toString(),
      headers: machineToAdd.headerWithApiKey,
      connectTimeout: Duration(seconds: machineToAdd.timeout),
      receiveTimeout: Duration(seconds: machineToAdd.timeout),
    )
      ..trustUntrustedCertificate = machineToAdd.trustUntrustedCertificate
      ..pinnedCertificateFingerPrint =
          machineToAdd.pinnedCertificateDERBase64?.let((it) => sha256.convert(fromBase64(it)))
      ..clientType = ClientType.local;

    final httpClientFactory = ref.read(httpClientFactoryProvider);

    final httpClient = httpClientFactory.fromBaseOptions(baseOptions);

    JsonRpcClientBuilder jsonRpcClientBuilder = JsonRpcClientBuilder.fromBaseOptions(baseOptions);
    jsonRpcClientBuilder.httpClient = httpClient;

    // OIDC (printer discovered behind a login): the ws handshake asks the session for the token on every (re)connect.
    final oidc = oidcForLocalClient(machineToAdd);
    _oidcTokenSupplier = oidc == null
        ? null
        : ({bool forceRefresh = false, String? staleToken}) => ref
            .read(oidcSessionProvider(machineToAdd.uuid, oidc).notifier)
            .accessToken(forceRefresh: forceRefresh, staleToken: staleToken);
    jsonRpcClientBuilder.accessTokenSupplier = _oidcTokenSupplier;

    _httpClient = httpClient;
    _client = jsonRpcClientBuilder.build();
    _httpHeaders = machineToAdd.headerWithApiKey;
    _testWebsocket();

    s = TestConnectionState(
      httpUri: machineToAdd.httpUri,
      wsUri: _client.uri,
    );

    _testHttp(s.httpUri);

    ref.onDispose(() => _testConnectionRPCState?.cancel());
    ref.onDispose(_client.dispose);
    ref.onDispose(_httpClient.close);

    return s;
  }

  proceed() {
    ref.read(printerAddViewControllerProvider.notifier).submitMachine();
  }

  _testWebsocket() {
    _client.openChannel();
    _testConnectionRPCState = _client.stateStream.listen((event) {
      state = switch (event) {
        ClientState.connected => state.copyWith(wsState: event, wsError: null),
        ClientState.error => state.copyWith(
            wsState: event,
            wsError: _client.errorReason?.toString() ?? 'Unknown Error',
          ),
        _ => state.copyWith(wsState: event),
      };
      if (event == ClientState.connected || event == ClientState.error) {
        _testConnectionRPCState?.cancel();
        _client.dispose();

        talker.info(
          'Test connection got a result, cancel stream and dispose client.',
        );
      }
    });
  }

  /// Asks the OIDC controller whether a cross-host redirect is an auth proxy sending us to a login. True = prompt shown.
  Future<bool> _redirectIsOidcLogin(HttpClientResponse response) {
    final headers = <String, List<String>>{};
    response.headers.forEach((name, values) => headers[name] = values);
    return ref
        .read(printerAddOidcControllerProvider.notifier)
        .onProbeResult(statusCode: response.statusCode, headers: headers, isRedirect: true);
  }

  Future<void> _testHttp(Uri? httpUri) async {
    if (httpUri == null) return;
    try {
      final token = await _oidcTokenSupplier?.call();
      var url = httpUri.appendPath('/access/info');
      HttpClientResponse response;
      var hops = 0;
      var crossHost = false;
      while (true) {
        var request = await _httpClient.getUrl(url);
        // Redirects are followed by hand: a redirect to ANOTHER host is the signature of an auth proxy sending the
        // user to its login page, and must not silently end in a 200 HTML page there.
        request.followRedirects = false;
        _httpHeaders.forEach((key, value) {
          request.headers.add(key, value);
        });
        // Only to the typed host, never to wherever a redirect leads.
        if (token != null && url.host == httpUri.host) request.headers.set('Authorization', 'Bearer $token');
        response = await request.close();
        final location = response.isRedirect ? response.headers.value(HttpHeaders.locationHeader) : null;
        if (location == null) break;
        final target = url.resolve(location);
        if (++hops > 5) break;
        if (url.scheme == 'http' &&
            ref.read(printerAddViewControllerProvider.notifier).adoptHttpsUpgrade(target.replace(path: ''))) {
          // The state change rebuilds this controller, which re-runs both tests against the https address.
          return;
        }
        if (target.host != httpUri.host && !await _redirectIsOidcLogin(response)) {
          // Not an auth proxy: an ordinary redirect (e.g. http->https on another hostname). Follow it as the test
          // always did; the token and API key headers below only go to the typed host.
          crossHost = true;
        } else if (target.host != httpUri.host) {
          break;
        }
        await response.drain<void>();
        url = target;
      }
      if (!ref.mounted) return;

      var isSuccess = response.statusCode == 200;
      state = state.copyWith(
        httpState: isSuccess,
        httpError: isSuccess ? null : '${response.statusCode} - ${response.reasonPhrase}',
      );

      if (response.statusCode == 401 || (response.isRedirect && !crossHost)) {
        final headers = <String, List<String>>{};
        response.headers.forEach((name, values) => headers[name] = values);
        unawaited(ref.read(printerAddOidcControllerProvider.notifier).onProbeResult(
              statusCode: response.statusCode,
              headers: headers,
            ));
      }
    } catch (e) {
      talker.warning('_testHttp returned error', e);
      if (!ref.mounted) return;

      state = state.copyWith(httpState: false, httpError: e.toString());
    }
  }
}

@freezed
sealed class PrinterAddState with _$PrinterAddState {
  const PrinterAddState._();

  const factory PrinterAddState({
    String? nonSupporterError,
    @Default(false) bool isExpert,
    @Default(0) int step,
    Machine? machineToAdd,
    // This might be usefull later maybe.
    bool? addedMachine,
    // The server redirected http -> https on the same host and the wizard switched the address.
    @Default(false) bool upgradedToHttps,
  }) = _PrinterAddState;
}

@freezed
sealed class SimpleFormState with _$SimpleFormState {
  const SimpleFormState._();

  const factory SimpleFormState({
    // String? displayName,
    // Uri? wsUri,
    // Uri? httpUri,
    // String? apiKey,
    // @Default(false) bool isValid,
    @Default(false) isHttps,
  }) = _SimpleFormState;

  String get scheme => (isHttps) ? 'https://' : 'http://';
}

@freezed
sealed class AdvancedFormState with _$AdvancedFormState {
  const AdvancedFormState._();

  const factory AdvancedFormState({
    @Default({}) Map<String, String> headers,
    @Default(false) bool trustUntrustedCertificate,
    String? pinnedCertificateDER,
  }) = _AdvancedFormState;
}

@freezed
sealed class TestConnectionState with _$TestConnectionState {
  const TestConnectionState._();

  const factory TestConnectionState({
    Uri? wsUri,
    ClientState? wsState,
    String? wsError,
    Uri? httpUri,
    bool? httpState,
    String? httpError,
  }) = _TestConnectionState;

  bool get hasResults => wsState != null && httpState != null;

  bool get combinedResult => wsState == ClientState.connected && httpState == true;

  String get wsStateText => tr(switch (wsState) {
        ClientState.connected => 'general.valid',
        ClientState.error => 'general.invalid',
        _ => 'general.unknown',
      });

  String get httpStateText => tr(switch (httpState) {
        true => 'general.valid',
        false => 'general.invalid',
        _ => 'general.unknown',
      });

  Color wsStateColor(ThemeData theme) => switch (wsState) {
        ClientState.connected => theme.extension<CustomColors>()?.success ?? Colors.green,
        ClientState.error => theme.extension<CustomColors>()?.danger ?? Colors.yellow,
        _ => theme.extension<CustomColors>()?.info ?? Colors.lightBlue,
      };

  Color httpStateColor(ThemeData theme) => switch (httpState) {
        true => theme.extension<CustomColors>()?.success ?? Colors.green,
        false => theme.extension<CustomColors>()?.danger ?? Colors.yellow,
        _ => theme.extension<CustomColors>()?.info ?? Colors.lightBlue,
      };
}
