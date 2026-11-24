/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:dio/dio.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

export 'package:common/service/oidc/oidc_credential_store.dart' show oidcCredentialStoreProvider;

part 'oidc_session.g.dart';

/// Tokens that expire within this window are refreshed before use.
const Duration oidcRefreshSkew = Duration(seconds: 60);

/// Dedicated Dio for the token endpoint. Deliberately NO logging interceptors: bodies contain secrets.
@Riverpod(keepAlive: true)
OidcClient oidcClient(Ref ref) => OidcClient(dio: Dio());

@Riverpod(keepAlive: true)
DateTime Function() oidcClock(Ref ref) => DateTime.now;

enum OidcSignInReason { refreshTokenRejected, noRefreshToken }

/// Session state. Never carries token values.
sealed class OidcSessionState {
  const OidcSessionState();
}

class OidcSignedOut extends OidcSessionState {
  const OidcSignedOut();

  @override
  bool operator ==(Object other) => other is OidcSignedOut;

  @override
  int get hashCode => (OidcSignedOut).hashCode;

  @override
  String toString() => 'OidcSignedOut';
}

class OidcAuthenticated extends OidcSessionState {
  const OidcAuthenticated(this.expiresAt);

  final DateTime expiresAt;

  @override
  bool operator ==(Object other) => other is OidcAuthenticated && other.expiresAt == expiresAt;

  @override
  int get hashCode => Object.hash(OidcAuthenticated, expiresAt);

  @override
  String toString() => 'OidcAuthenticated(expiresAt: $expiresAt)';
}

class OidcSignInRequired extends OidcSessionState {
  const OidcSignInRequired(this.reason);

  final OidcSignInReason reason;

  @override
  bool operator ==(Object other) => other is OidcSignInRequired && other.reason == reason;

  @override
  int get hashCode => Object.hash(OidcSignInRequired, reason);

  @override
  String toString() => 'OidcSignInRequired(${reason.name})';
}

/// OIDC session of one machine. [config] comes from the machine's RemoteInterface.oidc.
@Riverpod(keepAlive: true)
class OidcSession extends _$OidcSession {
  Future<String?>? _inFlight;
  OidcProviderMetadata? _metadata;

  OidcCredentialStore get _store => ref.read(oidcCredentialStoreProvider);
  OidcClient get _client => ref.read(oidcClientProvider);
  DateTime _now() => ref.read(oidcClockProvider)();

  @override
  OidcSessionState build(String machineUuid, OidcConfig config) {
    unawaited(_hydrate());
    return const OidcSignedOut();
  }

  Future<void> _hydrate() async {
    final tokens = await _store.readTokens(machineUuid);
    if (tokens != null && ref.mounted && state is OidcSignedOut) state = OidcAuthenticated(tokens.expiresAt);
  }

  /// Called after a successful sign-in.
  Future<void> setTokens(OidcTokens tokens) async {
    await _store.writeTokens(machineUuid, tokens);
    state = OidcAuthenticated(tokens.expiresAt);
  }

  /// Clears the tokens but keeps the client secret.
  Future<void> signOut() async {
    await _store.clearTokens(machineUuid);
    state = const OidcSignedOut();
  }

  /// A valid access token, or null if sign-in is required (or nothing is stored).
  ///
  /// Pass [forceRefresh] (+ the [staleToken] the server rejected) after a 401. Network failures are rethrown
  /// as [OidcException] and leave tokens and state untouched.
  Future<String?> accessToken({bool forceRefresh = false, String? staleToken}) async {
    final pending = _inFlight;
    if (pending != null) return pending;

    final tokens = await _store.readTokens(machineUuid);
    if (tokens == null) return null;
    if (!_needsRefresh(tokens, forceRefresh, staleToken)) return tokens.accessToken;

    // Re-check: another caller may have started (or finished) a refresh while we were reading.
    final started = _inFlight;
    if (started != null) return started;
    final future = _refresh(forceRefresh, staleToken);
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) _inFlight = null;
    }
  }

  bool _needsRefresh(OidcTokens tokens, bool force, String? stale) {
    if (force) return stale == null || tokens.accessToken == stale;
    return !tokens.expiresAt.isAfter(_now().add(oidcRefreshSkew));
  }

  Future<String?> _refresh(bool force, String? stale) async {
    // Re-read: a refresh that completed just before us must not be repeated with the old (revoked) refresh token.
    final tokens = await _store.readTokens(machineUuid);
    if (tokens == null) return null;
    if (!_needsRefresh(tokens, force, stale)) return tokens.accessToken;

    final refreshToken = tokens.refreshToken;
    if (refreshToken == null) {
      await _store.clearTokens(machineUuid);
      state = const OidcSignInRequired(OidcSignInReason.noRefreshToken);
      return null;
    }

    try {
      final secret = await _store.readClientSecret(machineUuid);
      final metadata = _metadata ??= await _client.discover(config);
      final fresh = await _client.refresh(metadata: metadata, config: config, refreshToken: refreshToken, clientSecret: secret);
      // Rotation: persist BEFORE any caller sees the new access token.
      await _store.writeTokens(machineUuid, fresh);
      state = OidcAuthenticated(fresh.expiresAt);
      return fresh.accessToken;
    } on OidcInvalidGrantException {
      await _store.clearTokens(machineUuid);
      state = const OidcSignInRequired(OidcSignInReason.refreshTokenRejected);
      return null;
    }
  }
}
