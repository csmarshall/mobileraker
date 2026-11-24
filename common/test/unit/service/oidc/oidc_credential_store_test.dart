/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const uuid = 'machine-1';
  const fp = 'https://auth.example.com/\nclient-a';
  final tokens = OidcTokens(
    accessToken: 'AT-secret',
    refreshToken: 'RT-secret',
    expiresAt: DateTime.utc(2026, 1, 1, 12, 30),
  );

  late FlutterSecureStorage storage;
  late OidcCredentialStore store;

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({'hive_key': 'existing-app-secret'});
    storage = const FlutterSecureStorage();
    store = OidcCredentialStore(storage);
  });

  test('tokens round trip', () async {
    await store.writeTokens(uuid, tokens, fingerprint: fp);
    final read = await store.readTokens(uuid, fingerprint: fp);
    expect(read!.accessToken, 'AT-secret');
    expect(read.refreshToken, 'RT-secret');
    expect(read.expiresAt, tokens.expiresAt);
    expect(read.expiresAt.isUtc, isTrue);
  });

  test('tokens without refresh token round trip', () async {
    await store.writeTokens(uuid, OidcTokens(accessToken: 'a', expiresAt: DateTime.utc(2026)), fingerprint: fp);
    expect((await store.readTokens(uuid, fingerprint: fp))!.refreshToken, isNull);
  });

  test('tokens are one JSON value with ISO-8601 UTC expiry under a namespaced key', () async {
    await store.writeTokens(uuid, tokens, fingerprint: fp);
    final all = await storage.readAll();
    expect(all.keys, containsAll(['hive_key', 'oidc.machine-1.tokens']));
    expect(all['oidc.machine-1.tokens'], contains('2026-01-01T12:30:00.000Z'));
  });

  test('missing tokens read as null', () async {
    expect(await store.readTokens(uuid, fingerprint: fp), isNull);
  });

  test('tokens are keyed per machine', () async {
    await store.writeTokens('a', tokens, fingerprint: fp);
    expect(await store.readTokens('b', fingerprint: fp), isNull);
  });

  test('corrupt json reads as null and deletes the entry', () async {
    for (final bad in ['not json', '[]', '{"access_token":5}', '{"access_token":"a","expires_at":"garbage"}', '{}']) {
      FlutterSecureStorage.setMockInitialValues({'oidc.machine-1.tokens': bad});
      expect(await store.readTokens(uuid, fingerprint: fp), isNull, reason: bad);
      expect(await storage.containsKey(key: 'oidc.machine-1.tokens'), isFalse, reason: bad);
    }
  });

  test('a storage READ error is a typed OidcStorageException, not "no tokens", and carries no message', () async {
    final failing = OidcCredentialStore(_ThrowingStorage());
    await expectLater(
      failing.readTokens(uuid, fingerprint: fp),
      throwsA(isA<OidcStorageException>().having((e) => e.toString(), 'toString', isNot(contains('keystore')))),
    );
    await expectLater(failing.readClientSecret(uuid), throwsA(isA<OidcStorageException>()));
  });

  test('tokens bound to another config identity read as null and are deleted', () async {
    await store.writeTokens(uuid, tokens, fingerprint: fp);
    expect(await store.readTokens(uuid, fingerprint: 'https://other.example.com/\nclient-a'), isNull);
    expect(await storage.containsKey(key: 'oidc.machine-1.tokens'), isFalse);
    // ...and are gone for the original identity too.
    expect(await store.readTokens(uuid, fingerprint: fp), isNull);
  });

  test('legacy token records without a fingerprint are a mismatch (sign in again) and are deleted', () async {
    FlutterSecureStorage.setMockInitialValues({
      'oidc.machine-1.tokens': '{"access_token":"a","refresh_token":"r","expires_at":"2026-01-01T12:30:00.000Z"}',
    });
    expect(await store.readTokens(uuid, fingerprint: fp), isNull);
    expect(await storage.containsKey(key: 'oidc.machine-1.tokens'), isFalse);
  });

  test('oidcConfigFingerprint covers normalised issuer + clientId only', () {
    final a = OidcConfig.create(issuer: Uri.parse('https://Auth.example.com/realm'), clientId: ' c ');
    final b = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/realm/'), clientId: 'c', scopes: ['openid'], hasClientSecret: true);
    final otherClient = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/realm/'), clientId: 'd');
    final otherIssuer = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/other/'), clientId: 'c');
    expect(oidcConfigFingerprint(a), oidcConfigFingerprint(b));
    expect(oidcConfigFingerprint(a), isNot(oidcConfigFingerprint(otherClient)));
    expect(oidcConfigFingerprint(a), isNot(oidcConfigFingerprint(otherIssuer)));
  });

  test('issuedAt round trips and old records without it still parse', () async {
    final t = OidcTokens(accessToken: 'a', expiresAt: DateTime.utc(2026, 1, 1, 13), issuedAt: DateTime.utc(2026, 1, 1, 12));
    await store.writeTokens(uuid, t, fingerprint: fp);
    expect((await store.readTokens(uuid, fingerprint: fp))!.issuedAt, DateTime.utc(2026, 1, 1, 12));
    await store.writeTokens(uuid, tokens, fingerprint: fp);
    expect((await store.readTokens(uuid, fingerprint: fp))!.issuedAt, isNull);
  });

  test('clearTokens removes only tokens', () async {
    await store.writeTokens(uuid, tokens, fingerprint: fp);
    await store.writeClientSecret(uuid, 'CS');
    await store.clearTokens(uuid);
    expect(await store.readTokens(uuid, fingerprint: fp), isNull);
    expect(await store.readClientSecret(uuid), 'CS');
  });

  test('client secret write, read, null deletes', () async {
    expect(await store.readClientSecret(uuid), isNull);
    await store.writeClientSecret(uuid, 'CS');
    expect(await store.readClientSecret(uuid), 'CS');
    expect((await storage.readAll()).keys, contains('oidc.machine-1.client_secret'));
    await store.writeClientSecret(uuid, null);
    expect(await store.readClientSecret(uuid), isNull);
    expect((await storage.readAll()).keys, isNot(contains('oidc.machine-1.client_secret')));
  });

  test('clearAll removes tokens and secret of that machine only, leaves foreign keys', () async {
    await store.writeTokens(uuid, tokens, fingerprint: fp);
    await store.writeClientSecret(uuid, 'CS');
    await store.writeTokens('other', tokens, fingerprint: fp);
    await store.clearAll(uuid);
    final keys = (await storage.readAll()).keys.toSet();
    expect(keys, {'hive_key', 'oidc.other.tokens'});
  });
}

class _ThrowingStorage extends FlutterSecureStorage {
  _ThrowingStorage();

  @override
  Future<String?> read({required String key, AppleOptions? iOptions, AndroidOptions? aOptions, LinuxOptions? lOptions, WebOptions? webOptions, AppleOptions? mOptions, WindowsOptions? wOptions}) =>
      throw Exception('keystore unavailable');

  @override
  Future<void> delete({required String key, AppleOptions? iOptions, AndroidOptions? aOptions, LinuxOptions? lOptions, WebOptions? webOptions, AppleOptions? mOptions, WindowsOptions? wOptions}) =>
      throw Exception('keystore unavailable');
}
