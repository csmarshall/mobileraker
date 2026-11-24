/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const uuid = 'machine-1';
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
    await store.writeTokens(uuid, tokens);
    final read = await store.readTokens(uuid);
    expect(read!.accessToken, 'AT-secret');
    expect(read.refreshToken, 'RT-secret');
    expect(read.expiresAt, tokens.expiresAt);
    expect(read.expiresAt.isUtc, isTrue);
  });

  test('tokens without refresh token round trip', () async {
    await store.writeTokens(uuid, OidcTokens(accessToken: 'a', expiresAt: DateTime.utc(2026)));
    expect((await store.readTokens(uuid))!.refreshToken, isNull);
  });

  test('tokens are one JSON value with ISO-8601 UTC expiry under a namespaced key', () async {
    await store.writeTokens(uuid, tokens);
    final all = await storage.readAll();
    expect(all.keys, containsAll(['hive_key', 'oidc.machine-1.tokens']));
    expect(all['oidc.machine-1.tokens'], contains('2026-01-01T12:30:00.000Z'));
  });

  test('missing tokens read as null', () async {
    expect(await store.readTokens(uuid), isNull);
  });

  test('tokens are keyed per machine', () async {
    await store.writeTokens('a', tokens);
    expect(await store.readTokens('b'), isNull);
  });

  test('corrupt json reads as null and deletes the entry', () async {
    for (final bad in ['not json', '[]', '{"access_token":5}', '{"access_token":"a","expires_at":"garbage"}', '{}']) {
      FlutterSecureStorage.setMockInitialValues({'oidc.machine-1.tokens': bad});
      expect(await store.readTokens(uuid), isNull, reason: bad);
      expect(await storage.containsKey(key: 'oidc.machine-1.tokens'), isFalse, reason: bad);
    }
  });

  test('storage exceptions never reach callers on read', () async {
    final failing = OidcCredentialStore(_ThrowingStorage());
    expect(await failing.readTokens(uuid), isNull);
    expect(await failing.readClientSecret(uuid), isNull);
  });

  test('clearTokens removes only tokens', () async {
    await store.writeTokens(uuid, tokens);
    await store.writeClientSecret(uuid, 'CS');
    await store.clearTokens(uuid);
    expect(await store.readTokens(uuid), isNull);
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
    await store.writeTokens(uuid, tokens);
    await store.writeClientSecret(uuid, 'CS');
    await store.writeTokens('other', tokens);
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
