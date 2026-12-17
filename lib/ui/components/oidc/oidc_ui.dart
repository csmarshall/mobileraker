/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/network/jrpc_client_provider.dart';
import 'package:common/service/machine_service.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_login_service.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/ui/snackbar_service_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'oidc_ui.g.dart';

/// A client secret change entered in the remote connection sheet that still has to be stored once the machine itself
/// has been saved ([secret] null = remove the stored secret). A null provider state means "leave the secret alone".
/// Only held in memory; never persisted via Hive.
@immutable
class PendingOidcSecret {
  const PendingOidcSecret(this.secret);

  final String? secret;
}

@Riverpod(keepAlive: true)
class PendingOidcSecretNotifier extends _$PendingOidcSecretNotifier {
  @override
  PendingOidcSecret? build(String machineUuid) => null;

  void set(PendingOidcSecret? value) => state = value;
}

/// Drops any pending client secret of [machineUuid] when the calling page is left (saved or not), so an abandoned
/// secret can never be applied by a later save. Also clears stale state on entry.
void usePendingOidcSecretReset(WidgetRef ref, String machineUuid) {
  final notifier = ref.read(pendingOidcSecretProvider(machineUuid).notifier);
  useEffect(() {
    Future.microtask(() => notifier.set(null));
    // Deferred: providers must not be modified while the widget tree is being torn down.
    return () => Future.microtask(() => notifier.set(null));
  }, [machineUuid]);
}

/// Outcome of validating the OIDC part of the remote connection form.
@immutable
class OidcFormResult {
  const OidcFormResult({required this.config, required this.pendingSecret});

  /// Null when the section is left empty (no OIDC).
  final OidcConfig? config;

  /// Null = leave the stored secret untouched.
  final PendingOidcSecret? pendingSecret;
}

/// Builds the OIDC config of the form. Empty issuer and client ID mean "no OIDC". Throws a [FormatException] (from
/// [OidcConfig.create] or for a missing field) whose message is safe to show inline.
OidcFormResult parseOidcForm({
  required String? issuer,
  required String? clientId,
  required String? scopes,
  required String? secretInput,
  required bool clearSecret,
  required bool hadSecret,
}) {
  final issuerText = issuer?.trim() ?? '';
  final clientText = clientId?.trim() ?? '';
  if (issuerText.isEmpty && clientText.isEmpty) {
    return const OidcFormResult(config: null, pendingSecret: null);
  }

  final secret = secretInput?.trim() ?? '';
  final hasSecret = secret.isNotEmpty || (hadSecret && !clearSecret);
  final scopeList = (scopes ?? '').split(RegExp(r'[\s,]+')).where((e) => e.isNotEmpty).toList();

  final config = OidcConfig.create(
    issuer: Uri.parse(issuerText),
    clientId: clientText,
    scopes: scopeList.isEmpty ? null : scopeList,
    hasClientSecret: hasSecret,
  );

  PendingOidcSecret? pending;
  if (secret.isNotEmpty) {
    pending = PendingOidcSecret(secret);
  } else if (clearSecret && hadSecret) {
    pending = const PendingOidcSecret(null);
  }
  return OidcFormResult(config: config, pendingSecret: pending);
}

/// Validator message for the issuer field (null = valid).
String? validateOidcFields({required String? issuer, required String? clientId, required String? scopes}) {
  try {
    parseOidcForm(
      issuer: issuer,
      clientId: clientId,
      scopes: scopes,
      secretInput: null,
      clearSecret: false,
      hadSecret: false,
    );
    return null;
  } on FormatException catch (e) {
    // FormatException.toString() would append the offending source; the message alone is the curated text.
    return e.message;
  }
}

/// Persists the machine FIRST and the client secret second. [MachineService.updateMachine] wipes the stored OIDC
/// credentials when issuer/clientId change or the secret flag goes true -> false, so a secret written before it
/// would be deleted again.
Future<void> saveMachineAndOidcSecret({
  required MachineService machineService,
  required OidcLoginService loginService,
  required Machine machine,
  required PendingOidcSecret? pendingSecret,
}) async {
  await machineService.updateMachine(machine);
  final config = machine.remoteInterface?.oidc;
  if (pendingSecret == null || config == null) return;
  await loginService.setClientSecret(machine.uuid, pendingSecret.secret);
}

/// Localization key (below `oidc.error`) for a failed sign-in. Never derived from the exception text, which could
/// carry URLs.
String oidcErrorKey(OidcException e) => switch (e) {
  OidcDiscoveryException() => 'oidc.error.discovery',
  OidcStateMismatchException() => 'oidc.error.callback',
  OidcAuthorizationException() => 'oidc.error.denied',
  OidcInvalidGrantException() => 'oidc.error.invalid_grant',
  OidcTokenException() => 'oidc.error.token',
  OidcNetworkException() => 'oidc.error.network',
  OidcSignInRequiredException() => 'oidc.error.sign_in_required',
  OidcClientSecretMissingException() => 'oidc.error.secret_missing',
  OidcBrowserException() => 'oidc.error.browser',
  OidcStorageException() => 'oidc.error.storage',
  OidcUnexpectedException() => 'oidc.error.unexpected',
};

/// True if [error] is, or wraps (Dio), an [OidcSignInRequiredException].
bool isOidcSignInRequired(Object? error) {
  if (error is OidcSignInRequiredException) return true;
  if (error is DioException) return isOidcSignInRequired(error.error);
  return false;
}

/// Runs the interactive sign-in and reports the outcome in a snackbar. Returns true on success.
Future<bool> signInWithFeedback({
  required OidcLoginService loginService,
  required SnackBarService snackBarService,
  required String machineUuid,
  required OidcConfig config,
}) async {
  final result = await loginService.signIn(machineUuid, config);
  switch (result) {
    case OidcLoginSuccess():
      snackBarService.show(
        SnackBarConfig(type: SnackbarType.info, title: tr('oidc.sign_in_success.title'), message: tr('oidc.sign_in_success.body')),
      );
      return true;
    case OidcLoginCancelled():
      return false;
    case OidcLoginFailure(:final error):
      snackBarService.show(
        SnackBarConfig(type: SnackbarType.error, title: tr('oidc.sign_in_failed'), message: tr(oidcErrorKey(error))),
      );
      return false;
  }
}

/// Signs in and, on success, reconnects the machine's JSON-RPC client.
Future<void> signInAndReconnect(WidgetRef ref, Machine machine, OidcConfig config) async {
  final ok = await signInWithFeedback(
    loginService: ref.read(oidcLoginServiceProvider),
    snackBarService: ref.read(snackBarServiceProvider),
    machineUuid: machine.uuid,
    config: config,
  );
  if (ok) await ref.read(jrpcClientProvider(machine.uuid)).ensureConnection();
}

/// Session status of a machine's OIDC login with a Sign in or Sign out button (printer edit page).
class OidcSessionStatus extends ConsumerWidget {
  const OidcSessionStatus({super.key, required this.machine, required this.config});

  final Machine machine;
  final OidcConfig config;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(oidcSessionProvider(machine.uuid, config));
    return OidcSessionStatusView(
      session: session,
      onSignIn: () => signInAndReconnect(ref, machine, config),
      onSignOut: () => ref.read(oidcSessionProvider(machine.uuid, config).notifier).signOut(),
    );
  }
}

/// Stateless rendering of [OidcSessionStatus]. Exactly one action is shown: Sign out when authenticated, otherwise
/// Sign in.
class OidcSessionStatusView extends StatelessWidget {
  const OidcSessionStatusView({super.key, required this.session, required this.onSignIn, required this.onSignOut});

  final OidcSessionState session;
  final VoidCallback onSignIn;
  final VoidCallback onSignOut;

  @override
  Widget build(BuildContext context) {
    final themeData = Theme.of(context);

    final String status = switch (session) {
      OidcSignedOut() => tr('oidc.status.signed_out'),
      OidcAuthenticated(:final expiresAt) => tr(
        'oidc.status.signed_in',
        args: [DateFormat.yMd(context.locale.toString()).add_Hm().format(expiresAt.toLocal())],
      ),
      OidcSignInRequired() => tr('oidc.status.sign_in_required'),
    };

    final signedIn = session is OidcAuthenticated;
    return Card(
      child: ListTile(
        leading: Icon(
          signedIn ? Icons.verified_user_outlined : Icons.lock_outline,
          color: session is OidcSignInRequired ? themeData.colorScheme.error : null,
        ),
        title: const Text('oidc.status.title').tr(),
        subtitle: Text(status),
        trailing: signedIn
            ? TextButton(onPressed: onSignOut, child: const Text('oidc.sign_out').tr())
            : TextButton(onPressed: onSignIn, child: const Text('oidc.sign_in').tr()),
      ),
    );
  }
}
