/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/service/oidc/oidc_cleanup.dart';
import 'package:common/service/oidc/oidc_login_service.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/oidc/protected_resource_discovery.dart';
import 'package:flutter/foundation.dart';
import 'package:mobileraker/ui/components/oidc/oidc_ui.dart';
import 'package:mobileraker/ui/screens/printers/add/printers_add_controller.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'printers_add_oidc_controller.g.dart';

/// Keeps [printerAddOidcControllerProvider] alive for the whole wizard. Call from the wizard page.
///
/// Without it the controller lives only while the Test step's card is on screen: moving to the next step on submit
/// disposed it BEFORE the machine insert finished (`addedMachine` still unset), and the orphan cleanup then wiped the
/// tokens of the machine that was just being added. The cleanup now only runs when the wizard itself is left.
void keepPrinterAddOidcAlive(WidgetRef ref) {
  ref.listen(printerAddOidcControllerProvider, (_, _) {});
}

enum PrinterAddOidcPhase {
  /// Nothing detected (or the user dismissed the prompt).
  idle,
  discovering,

  /// Discovery found everything: ask the user to confirm the issuer.
  confirm,

  /// The user has to enter (part of) the OIDC settings: no metadata, or no client ID hint.
  manual,
  signingIn,

  /// Signed in; the connection test has been re-run with the token.
  signedIn,
}

@immutable
class PrinterAddOidcState {
  const PrinterAddOidcState({
    this.phase = PrinterAddOidcPhase.idle,
    this.resourceName,
    this.issuer,
    this.clientId,
    this.scopes,
    this.errorKey,
    this.dismissed = false,
  });

  final PrinterAddOidcPhase phase;
  final String? resourceName;
  final Uri? issuer;

  /// Prefill for the manual form (null/empty: the user must type it).
  final String? clientId;
  final List<String>? scopes;

  /// Localization key of a message to show with the card (discovery or sign-in failure). Never carries URLs.
  final String? errorKey;

  /// The user pressed Cancel: do not prompt again for this machine.
  final bool dismissed;

  /// Host the user is asked to trust. Shown instead of the full URL so a long look-alike path cannot hide it.
  String? get issuerHost => issuer?.host;

  PrinterAddOidcState copyWith({
    PrinterAddOidcPhase? phase,
    String? resourceName,
    Uri? issuer,
    String? clientId,
    List<String>? scopes,
    String? errorKey,
    bool clearError = false,
    bool? dismissed,
  }) => PrinterAddOidcState(
    phase: phase ?? this.phase,
    resourceName: resourceName ?? this.resourceName,
    issuer: issuer ?? this.issuer,
    clientId: clientId ?? this.clientId,
    scopes: scopes ?? this.scopes,
    errorKey: clearError ? null : (errorKey ?? this.errorKey),
    dismissed: dismissed ?? this.dismissed,
  );
}

/// Drives "this printer is behind an OIDC login" in the add wizard: discovery after a 401 on the connection test, the
/// confirmation, the sign-in, and attaching the OIDC config to the machine that is being added.
///
/// Wiring decision: the typed URL is the printer's only address, so it becomes BOTH the machine's `httpUri` and the
/// `RemoteInterface.remoteUri` carrying the OIDC config; `oidcForLocalClient` (common) lets the local client use that
/// config because the origins are equal. Nothing is stored (no machine, no tokens) before the user confirms, and a
/// cancelled or failed sign-in clears what the attempt wrote.
@riverpod
class PrinterAddOidcController extends _$PrinterAddOidcController {
  @override
  PrinterAddOidcState build() {
    // A different machine (the user went back and typed another URL) starts from scratch. The same machine getting its
    // remote interface attached must NOT reset the state.
    ref.watch(printerAddViewControllerProvider.select((s) => s.machineToAdd?.uuid));
    _committed = false;
    ref.listen(printerAddViewControllerProvider.select((s) => s.addedMachine == true), (_, added) {
      if (added) _committed = true;
    });

    // Orphan cleanup: a sign-in whose machine never got added (wizard left, or another URL typed) must not leave
    // tokens (possibly a long-lived refresh token) in secure storage. Never throws and never blocks the disposal.
    final store = ref.read(oidcCredentialStoreProvider);
    final container = ref.container;
    ref.onDispose(() {
      final pending = _pending;
      _pending = null;
      if (pending == null || _committed) return;
      try {
        container.invalidate(oidcSessionProvider(pending.$1, pending.$2));
      } catch (_) {}
      store.clearAll(pending.$1).catchError((_) {});
    });
    return const PrinterAddOidcState();
  }

  /// (uuid, config) of a successful sign-in that is not yet backed by an added machine.
  (String, OidcConfig)? _pending;
  bool _committed = false;

  Machine? get _machine => ref.read(printerAddViewControllerProvider).machineToAdd;

  /// Called by the connection test with the response of the probe request against the typed URL.
  ///
  /// Returns true when the user is being prompted. A cross-host redirect ([isRedirect]) that yields no usable metadata
  /// returns false and leaves the state idle: that is an ordinary redirecting proxy and the caller keeps following it,
  /// as the test always did.
  Future<bool> onProbeResult({
    required int statusCode,
    required Map<String, List<String>> headers,
    bool isRedirect = false,
  }) async {
    final machine = _machine;
    if (machine == null) return false;
    // Already configured, already asking, or dismissed: never loop on a token that is still rejected.
    if (state.dismissed || state.phase != PrinterAddOidcPhase.idle || machine.remoteInterface?.oidc != null) {
      return state.phase != PrinterAddOidcPhase.idle && state.phase != PrinterAddOidcPhase.signedIn;
    }

    state = state.copyWith(phase: PrinterAddOidcPhase.discovering, clearError: true);
    final result = await ref
        .read(protectedResourceDiscoveryProvider)
        .discover(machine.httpUri, statusCode: statusCode, headers: headers);
    if (!ref.mounted) return false;

    if (isRedirect && result is! ProtectedResourceFound) {
      state = state.copyWith(phase: PrinterAddOidcPhase.idle);
      return false;
    }
    switch (result) {
      case ProtectedResourceNotProtected():
        state = state.copyWith(phase: PrinterAddOidcPhase.idle);
      case ProtectedResourceFound():
        state = PrinterAddOidcState(
          phase: result.clientId == null ? PrinterAddOidcPhase.manual : PrinterAddOidcPhase.confirm,
          resourceName: result.resourceName,
          issuer: result.issuer,
          clientId: result.clientId,
          scopes: result.scopes,
        );
      case ProtectedResourceNoMetadata():
        state = const PrinterAddOidcState(phase: PrinterAddOidcPhase.manual);
      case ProtectedResourceError():
        state = const PrinterAddOidcState(
          phase: PrinterAddOidcPhase.manual,
          errorKey: 'pages.printer_add.oidc.discovery_failed',
        );
    }
    return state.phase != PrinterAddOidcPhase.idle;
  }

  /// "Cancel" on the card. Nothing was stored, so there is nothing to undo.
  void cancel() {
    state = PrinterAddOidcState(dismissed: true, resourceName: state.resourceName);
  }

  /// "Sign in". [issuer], [clientId] and [scopes] are only used in the manual phase (form input); in the confirm phase
  /// the discovered values are used unchanged.
  Future<void> signIn({String? issuer, String? clientId, String? scopes}) async {
    final machine = _machine;
    final phase = state.phase;
    if (machine == null || (phase != PrinterAddOidcPhase.confirm && phase != PrinterAddOidcPhase.manual)) return;

    final OidcConfig config;
    try {
      config = phase == PrinterAddOidcPhase.confirm
          ? OidcConfig.create(issuer: state.issuer!, clientId: state.clientId!, scopes: state.scopes)
          : parseOidcForm(
              issuer: issuer,
              clientId: clientId,
              scopes: scopes,
              secretInput: null,
              clearSecret: false,
              hadSecret: false,
            ).config ??
                (throw const FormatException('issuer required'));
    } on FormatException {
      state = state.copyWith(errorKey: 'pages.printer_add.oidc.invalid_input');
      return;
    }

    state = state.copyWith(phase: PrinterAddOidcPhase.signingIn, clearError: true);
    final result = await ref.read(oidcLoginServiceProvider).signIn(machine.uuid, config);
    if (!ref.mounted) return;

    switch (result) {
      case OidcLoginSuccess():
        _pending = (machine.uuid, config);
        state = state.copyWith(phase: PrinterAddOidcPhase.signedIn);
        // Changing machineToAdd re-creates the connection test, which now sends the token: the "retest".
        ref
            .read(printerAddViewControllerProvider.notifier)
            .replaceMachine(
              machine.copyWith(
                remoteInterface: RemoteInterface(
                  remoteUri: machine.httpUri,
                  oidcJson: config.toJson(),
                  lastModified: DateTime.now(),
                ),
              ),
            );
      case OidcLoginCancelled():
        await _rollback(machine.uuid, config);
        state = state.copyWith(phase: phase);
      case OidcLoginFailure(:final error):
        await _rollback(machine.uuid, config);
        state = state.copyWith(phase: phase, errorKey: oidcErrorKey(error));
    }
  }

  Future<void> _rollback(String uuid, OidcConfig config) => clearOidcCredentials(ref, uuid, config);
}
