/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:convert';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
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

/// Identity of the OIDC config the tokens belong to: normalised issuer + clientId (scopes and the secret flag do not
/// matter). Tokens issued for one identity are useless, and a leak, for another.
String oidcConfigFingerprint(OidcConfig config) => '${config.issuer}\n${config.clientId}';

/// Per-machine OIDC credentials in platform secure storage. Nothing here ever goes to Hive.
///
/// Keys are namespaced `oidc.<machine uuid>.*` so they cannot collide with the existing `hive_key` entry.
/// Corrupt data counts as "no credentials"; storage failures surface as [OidcStorageException].
class OidcCredentialStore {
  const OidcCredentialStore(this._storage);

  final FlutterSecureStorage _storage;

  static String _tokensKey(String uuid) => 'oidc.$uuid.tokens';
  static String _secretKey(String uuid) => 'oidc.$uuid.client_secret';

  /// Tokens stored for [uuid] AND bound to [fingerprint] (see [oidcConfigFingerprint]); otherwise null.
  ///
  /// Corrupt data, a record without a fingerprint (legacy) and a record for another config identity are all deleted
  /// and read as null (sign in again). A storage READ error is NOT "no tokens": it throws [OidcStorageException] so
  /// callers retry later instead of asking the user to sign in.
  Future<OidcTokens?> readTokens(String uuid, {required String fingerprint}) async {
    final key = _tokensKey(uuid);
    final String? raw;
    try {
      raw = await _storage.read(key: key);
    } catch (e) {
      _warn('Could not read stored OIDC tokens (${e.runtimeType})');
      throw OidcStorageException(e.runtimeType.toString());
    }
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map<String, dynamic>) throw const FormatException('not an object');
      final stored = json['fingerprint'];
      if (stored is! String || stored != fingerprint) {
        _warn('Discarding stored OIDC tokens: they belong to a different (or unknown) OIDC config');
        await _safeDelete(key);
        return null;
      }
      return OidcTokens.fromJson(json);
    } on FormatException {
      // Never log the raw value.
      _warn('Discarding corrupt stored OIDC tokens');
      await _safeDelete(key);
      return null;
    }
  }

  Future<void> writeTokens(String uuid, OidcTokens tokens, {required String fingerprint}) =>
      _wrapWrite(() => _storage.write(key: _tokensKey(uuid), value: jsonEncode({...tokens.toJson(), 'fingerprint': fingerprint})));

  Future<void> clearTokens(String uuid) => _wrapWrite(() => _storage.delete(key: _tokensKey(uuid)));

  Future<String?> readClientSecret(String uuid) async {
    try {
      return await _storage.read(key: _secretKey(uuid));
    } catch (e) {
      _warn('Could not read stored OIDC client secret (${e.runtimeType})');
      throw OidcStorageException(e.runtimeType.toString());
    }
  }

  /// Passing null (or an empty string) deletes the secret.
  Future<void> writeClientSecret(String uuid, String? secret) => _wrapWrite(
    () => secret == null || secret.isEmpty
        ? _storage.delete(key: _secretKey(uuid))
        : _storage.write(key: _secretKey(uuid), value: secret),
  );

  static Future<void> _wrapWrite(Future<void> Function() op) async {
    try {
      await op();
    } catch (e) {
      throw OidcStorageException(e.runtimeType.toString());
    }
  }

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
