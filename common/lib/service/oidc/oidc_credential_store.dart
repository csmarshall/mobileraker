/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:convert';

import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/util/logger.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'oidc_credential_store.g.dart';

@Riverpod(keepAlive: true)
OidcCredentialStore oidcCredentialStore(Ref ref) => OidcCredentialStore(
  const FlutterSecureStorage(
    // Android: defaults. encryptedSharedPreferences is deprecated in v10 and ignored (data is migrated automatically).
    // iOS/macOS: readable after the first unlock so background token refresh works, and ThisDeviceOnly so the
    // credentials never migrate to another device via backup/restore.
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
    mOptions: MacOsOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  ),
);

/// Per-machine OIDC credentials in platform secure storage. Nothing here ever goes to Hive.
///
/// Keys are namespaced `oidc.<machine uuid>.*` so they cannot collide with the existing `hive_key` entry.
/// Reads never throw: unreadable or corrupt data counts as "no credentials".
class OidcCredentialStore {
  const OidcCredentialStore(this._storage);

  final FlutterSecureStorage _storage;

  static String _tokensKey(String uuid) => 'oidc.$uuid.tokens';
  static String _secretKey(String uuid) => 'oidc.$uuid.client_secret';

  Future<OidcTokens?> readTokens(String uuid) async {
    final key = _tokensKey(uuid);
    try {
      final raw = await _storage.read(key: key);
      if (raw == null) return null;
      try {
        final json = jsonDecode(raw);
        if (json is! Map<String, dynamic>) throw const FormatException('not an object');
        return OidcTokens.fromJson(json);
      } on FormatException {
        // Never log the raw value.
        _warn('Discarding corrupt stored OIDC tokens');
        await _safeDelete(key);
        return null;
      }
    } catch (_) {
      _warn('Could not read stored OIDC tokens');
      return null;
    }
  }

  Future<void> writeTokens(String uuid, OidcTokens tokens) =>
      _storage.write(key: _tokensKey(uuid), value: jsonEncode(tokens.toJson()));

  Future<void> clearTokens(String uuid) => _storage.delete(key: _tokensKey(uuid));

  Future<String?> readClientSecret(String uuid) async {
    try {
      return await _storage.read(key: _secretKey(uuid));
    } catch (_) {
      _warn('Could not read stored OIDC client secret');
      return null;
    }
  }

  /// Passing null (or an empty string) deletes the secret.
  Future<void> writeClientSecret(String uuid, String? secret) => secret == null || secret.isEmpty
      ? _storage.delete(key: _secretKey(uuid))
      : _storage.write(key: _secretKey(uuid), value: secret);

  /// Tokens and client secret of one machine, e.g. when the machine is deleted.
  Future<void> clearAll(String uuid) async {
    await clearTokens(uuid);
    await writeClientSecret(uuid, null);
  }

  /// Logging must never turn a read into a failure (the global talker is `late` and may be unset, e.g. in tests).
  static void _warn(String message) {
    try {
      talker.warning(message);
    } catch (_) {}
  }

  Future<void> _safeDelete(String key) async {
    try {
      await _storage.delete(key: key);
    } catch (_) {}
  }
}
