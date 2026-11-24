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
///
/// Concurrency model: every change of the credentials made from outside a refresh (setTokens, signOut, clear, provider
/// disposal) bumps [_generation]. A refresh remembers the generation it started under; if it finds a newer one after
/// an await it was superseded and must not write storage, clear tokens, or set state, and instead returns the token of
/// the NEW state. The current tokens are cached in memory so a request does not hit secure storage every time.
@Riverpod(keepAlive: true)
class OidcSession extends _$OidcSession {
  Future<String?>? _inFlight;
  OidcProviderMetadata? _metadata;
  int _generation = 0;

  /// In-memory copy of the stored tokens, valid only while [_cacheKnown]. A read that finds nothing is not cached
  /// (cheap, and keeps externally written tokens visible); explicit signOut/clear cache "nothing".
  OidcTokens? _cache;
  bool _cacheKnown = false;

  OidcCredentialStore get _store => ref.read(oidcCredentialStoreProvider);
  OidcClient get _client => ref.read(oidcClientProvider);
  DateTime _now() => ref.read(oidcClockProvider)();
  String get _fingerprint => oidcConfigFingerprint(config);

  @override
  OidcSessionState build(String machineUuid, OidcConfig config) {
    ref.onDispose(() {
      // Also runs on invalidate/rebuild, where this notifier instance lives on: forget everything about the old run.
      _generation++;
      _inFlight = null;
      _cache = null;
      _cacheKnown = false;
    });
    unawaited(_hydrate());
    return const OidcSignedOut();
  }

  void _setCache(OidcTokens? tokens) {
    _cache = tokens;
    _cacheKnown = true;
  }

  void _invalidateCache() {
    _cache = null;
    _cacheKnown = false;
  }

  Future<OidcTokens?> _loadTokens(OidcCredentialStore store) async {
    if (_cacheKnown) return _cache;
    final gen = _generation;
    final tokens = await store.readTokens(machineUuid, fingerprint: _fingerprint);
    if (tokens != null && gen == _generation) _setCache(tokens);
    return tokens;
  }

  Future<void> _hydrate() async {
    final gen = _generation;
    try {
      final tokens = await _store.readTokens(machineUuid, fingerprint: _fingerprint);
      if (tokens != null && ref.mounted && gen == _generation && state is OidcSignedOut) {
        state = OidcAuthenticated(tokens.expiresAt);
      }
    } on OidcException {
      // Unreadable storage: stay signed out; the first accessToken() surfaces the error to its caller.
    } catch (_) {
      // e.g. a disposed ref
    }
  }

  /// Called after a successful sign-in.
  Future<void> setTokens(OidcTokens tokens) async {
    final store = _store;
    _generation++;
    _setCache(tokens);
    try {
      await store.writeTokens(machineUuid, tokens, fingerprint: _fingerprint);
    } catch (_) {
      _invalidateCache();
      rethrow;
    }
    if (ref.mounted) state = OidcAuthenticated(tokens.expiresAt);
  }

  /// Clears the tokens but keeps the client secret.
  Future<void> signOut() async {
    final store = _store;
    _generation++;
    _setCache(null);
    try {
      await store.clearTokens(machineUuid);
    } catch (_) {
      _invalidateCache();
      rethrow;
    }
    if (ref.mounted) state = const OidcSignedOut();
  }

  /// A valid access token, or null if sign-in is required (or nothing is stored).
  ///
  /// Pass [forceRefresh] (+ the [staleToken] the server rejected) after a 401. Network failures are rethrown
  /// as [OidcException] and leave tokens and state untouched. A storage read error is an [OidcStorageException],
  /// never "sign-in required".
  Future<String?> accessToken({bool forceRefresh = false, String? staleToken}) async {
    final pending = _inFlight;
    if (pending != null) return pending;

    final store = _store;
    final tokens = await _loadTokens(store);
    if (tokens == null) return null;
    if (!_needsRefresh(tokens, forceRefresh, staleToken)) return tokens.accessToken;

    // Re-check: another caller may have started (or finished) a refresh while we were reading.
    final started = _inFlight;
    if (started != null) return started;
    final future = _refresh(store, _client, _now, forceRefresh, staleToken);
    _inFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlight, future)) _inFlight = null;
    }
  }

  bool _needsRefresh(OidcTokens tokens, bool force, String? stale) {
    if (force) return stale == null || tokens.accessToken == stale;
    return !tokens.expiresAt.isAfter(_now().add(_skewFor(tokens)));
  }

  /// min([oidcRefreshSkew], lifetime / 2): a short-lived token must not count as expired from the moment it is issued.
  /// Records without an issue time keep the full skew.
  static Duration _skewFor(OidcTokens tokens) {
    final issued = tokens.issuedAt;
    if (issued == null) return oidcRefreshSkew;
    final half = tokens.expiresAt.difference(issued) ~/ 2;
    if (half <= Duration.zero) return Duration.zero;
    return half < oidcRefreshSkew ? half : oidcRefreshSkew;
  }

  /// The token of the current state, for a refresh that was superseded while it was running.
  Future<String?> _currentToken(OidcCredentialStore store) async {
    if (!ref.mounted) return null;
    return (await _loadTokens(store))?.accessToken;
  }

  // [store]/[client]/[now] are captured by the caller: after an await the ref may be disposed and ref.read would throw.
  Future<String?> _refresh(
    OidcCredentialStore store,
    OidcClient client,
    DateTime Function() now,
    bool force,
    String? stale,
  ) async {
    final gen = _generation;
    final fingerprint = _fingerprint;
    // Re-read: a refresh that completed just before us must not be repeated with the old (revoked) refresh token.
    final tokens = await _loadTokens(store);
    if (gen != _generation) return await _currentToken(store);
    if (tokens == null) return null;
    if (!_needsRefresh(tokens, force, stale)) return tokens.accessToken;

    final refreshToken = tokens.refreshToken;
    if (refreshToken == null) {
      await store.clearTokens(machineUuid);
      if (gen == _generation) {
        _setCache(null);
        if (ref.mounted) state = const OidcSignInRequired(OidcSignInReason.noRefreshToken);
      }
      return null;
    }

    try {
      final secret = await store.readClientSecret(machineUuid);
      final metadata = _metadata ??= await client.discover(config);
      // Signed out (or replaced) while we were reading the secret / discovering: do not spend a refresh token that no
      // longer belongs to this session.
      if (gen != _generation || !ref.mounted) return await _currentToken(store);
      final fresh = await client.refresh(metadata: metadata, config: config, refreshToken: refreshToken, clientSecret: secret);
      if (gen != _generation || !ref.mounted) return await _currentToken(store);
      // Rotation: persist BEFORE any caller sees the new access token.
      _setCache(fresh);
      try {
        await store.writeTokens(machineUuid, fresh, fingerprint: fingerprint);
      } catch (_) {
        if (gen == _generation) _invalidateCache();
        rethrow;
      }
      if (gen != _generation || !ref.mounted) return await _currentToken(store);
      state = OidcAuthenticated(fresh.expiresAt);
      return fresh.accessToken;
    } on OidcInvalidGrantException {
      // A superseded refresh must not clear what someone else just wrote.
      if (gen != _generation || !ref.mounted) return await _currentToken(store);
      _generation++; // so a refresh racing this one cannot resurrect or clear on top of us
      _setCache(null);
      await store.clearTokens(machineUuid);
      if (ref.mounted) state = const OidcSignInRequired(OidcSignInReason.refreshTokenRejected);
      return null;
    }
  }
}
