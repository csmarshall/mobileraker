/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/network/dio_provider.dart';
import 'package:common/network/json_rpc_client.dart';
import 'package:common/network/jrpc_client_provider.dart';
import 'package:common/network/media_headers_provider.dart';
import 'package:common/service/machine_service.dart';
import 'package:common/service/moonraker/file_service.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/selected_machine_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class _Store extends OidcCredentialStore {
  _Store() : super(const FlutterSecureStorage());
  OidcTokens? tokens;
  Object? readError;

  @override
  Future<OidcTokens?> readTokens(String uuid, {required String fingerprint}) async {
    if (readError != null) throw readError!;
    return tokens;
  }

  @override
  Future<String?> readClientSecret(String uuid) async => null;
}

class _Client extends OidcClient {
  _Client() : super(dio: Dio());
}

void main() {
  const uuid = 'uuid-1';
  final oidcCfg = OidcConfig.create(
    issuer: Uri.parse('https://auth.example.com/'),
    clientId: 'c',
  );

  Machine machine({OidcConfig? oidc, bool remote = true}) => Machine(
    name: 'p',
    httpUri: Uri.parse('http://printer.local'),
    uuid: uuid,
    apiKey: 'key123',
    httpHeaders: const {'X-Static': 'a'},
    remoteInterface: remote
        ? RemoteInterface(
            remoteUri: Uri.parse('https://remote.example.com'),
            httpHeaders: const {'X-Remote': 'b'},
            oidcJson: oidc?.toJson(),
          )
        : null,
  );

  final validTokens = OidcTokens(
    accessToken: 'AT-1',
    refreshToken: 'RT',
    expiresAt: DateTime.now().add(const Duration(hours: 1)),
  );

  ProviderContainer containerFor(Machine m, ClientType type, _Store store) {
    final c = ProviderContainer(
      retry: (_, _) => null, // an erroring provider must surface its error, not be retried with backoff
      overrides: [
        machineProvider(uuid).overrideWith((ref) async => m),
        jrpcClientTypeProvider(uuid).overrideWithValue(type),
        oidcCredentialStoreProvider.overrideWithValue(store),
        oidcClientProvider.overrideWithValue(_Client()),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  Future<Map<String, String>> media(ProviderContainer c) async {
    await c.read(machineProvider(uuid).future);
    return c.read(machineMediaHeadersProvider(uuid).future);
  }

  test('manual client with OIDC: static headers plus Bearer', () async {
    final c = containerFor(
      machine(oidc: oidcCfg),
      ClientType.manual,
      _Store()..tokens = validTokens,
    );
    final h = await media(c);
    expect(h['Authorization'], 'Bearer AT-1');
    expect(h['X-Api-Key'], 'key123');
    expect(h['X-Remote'], 'b');
  });

  test(
    'null token (signed out): static headers only, no empty Bearer',
    () async {
      final c = containerFor(
        machine(oidc: oidcCfg),
        ClientType.manual,
        _Store(),
      );
      final h = await media(c);
      expect(
        h.keys.map((k) => k.toLowerCase()),
        isNot(contains('authorization')),
      );
      expect(h['X-Remote'], 'b');
    },
  );

  test('a non-OidcException while resolving the token surfaces as a typed OidcException', () async {
    final c = containerFor(machine(oidc: oidcCfg), ClientType.manual, _Store()..readError = StateError('SECRET-detail'));
    await c.read(machineProvider(uuid).future);
    c.listen(machineMediaHeadersProvider(uuid), (_, _) {});
    await expectLater(
      c.read(machineMediaHeadersProvider(uuid).future),
      throwsA(isA<OidcUnexpectedException>().having((e) => e.toString(), 'toString', isNot(contains('SECRET')))),
    );
  });

  test(
    'manual client without OIDC: identical to the Dio base headers',
    () async {
      final c = containerFor(
        machine(),
        ClientType.manual,
        _Store()..tokens = validTokens,
      );
      final h = await media(c);
      expect(h, c.read(baseOptionsProvider(uuid, ClientType.manual)).headers);
      expect(
        h.keys.map((k) => k.toLowerCase()),
        isNot(contains('authorization')),
      );
    },
  );

  test(
    'local client never gets the Bearer even if the machine has OIDC configured',
    () async {
      final c = containerFor(
        machine(oidc: oidcCfg),
        ClientType.local,
        _Store()..tokens = validTokens,
      );
      final h = await media(c);
      expect(h, {'X-Static': 'a', 'X-Api-Key': 'key123'});
    },
  );

  group('file_service previewImageHttpHeader', () {
    ProviderContainer withSelected(Machine m, ClientType type, _Store store) {
      final c = ProviderContainer(
        overrides: [
          machineProvider(uuid).overrideWith((ref) async => m),
          selectedMachineProvider.overrideWith((ref) => Stream.value(m)),
          jrpcClientTypeProvider(uuid).overrideWithValue(type),
          oidcCredentialStoreProvider.overrideWithValue(store),
          oidcClientProvider.overrideWithValue(_Client()),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    test(
      'stays the synchronous static headers (no Bearer), even with OIDC on',
      () async {
        final c = withSelected(
          machine(oidc: oidcCfg),
          ClientType.manual,
          _Store()..tokens = validTokens,
        );
        await c.read(machineProvider(uuid).future);
        c.listen(selectedMachineProvider, (_, _) {});
        await c.read(selectedMachineProvider.future);
        final Map<String, String> h = c.read(previewImageHttpHeaderProvider);
        expect(
          h,
          c
              .read(dioClientProvider(uuid))
              .options
              .headers
              .cast<String, String>(),
        );
        expect(
          h.keys.map((k) => k.toLowerCase()),
          isNot(contains('authorization')),
        );
      },
    );
  });
}
