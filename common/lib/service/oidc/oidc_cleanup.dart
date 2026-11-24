/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/util/logger.dart';
import 'package:riverpod/riverpod.dart';

/// Forgets everything OIDC of one machine: tokens and client secret in secure storage, and the live session.
///
/// Used when a machine is deleted or its OIDC config is removed. A failure to clear (secure storage unavailable) is
/// logged without values and never rethrown, so it cannot block the delete/update that triggered it.
/// [config] is the config the session was created with; without it only the stored credentials can be cleared.
Future<void> clearOidcCredentials(Ref ref, String machineUUID, OidcConfig? config) async {
  // Invalidate FIRST: the session supersedes any refresh in flight, so one that completes while we clear cannot write
  // its (now orphaned) tokens back to storage.
  if (config != null) ref.invalidate(oidcSessionProvider(machineUUID, config));
  try {
    await ref.read(oidcCredentialStoreProvider).clearAll(machineUUID);
  } catch (e) {
    talker.warning('Could not clear stored OIDC credentials of machine $machineUUID (${e.runtimeType})');
  }
}
