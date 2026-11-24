/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/data/repository/machine_hive_repository.dart';
import 'package:common/service/octoeverywhere/app_connection_service.dart';
import 'package:common/service/firebase/analytics.dart';
import 'package:common/service/machine_service.dart';
import 'package:common/service/oidc/oidc_cleanup.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/selected_machine_service.dart';
import 'package:common/service/setting_service.dart';
import 'package:common/util/logger.dart';
import 'package:dio/dio.dart';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:talker_flutter/talker_flutter.dart';

class _Store extends OidcCredentialStore {
  _Store({this.fail = false}) : super(const FlutterSecureStorage());
  final bool fail;
  final cleared = <String>[];
  OidcTokens? tokens;

  @override
  Future<void> clearAll(String uuid) async {
    if (fail) throw StateError('keychain locked: SECRET-DETAIL');
    cleared.add(uuid);
    tokens = null;
  }

  @override
  Future<OidcTokens?> readTokens(String uuid, {required String fingerprint}) async => tokens;

  @override
  Future<String?> readClientSecret(String uuid) async => null;
}

class _Client extends OidcClient {
  _Client() : super(dio: Dio());
}

class _Repo extends Fake implements MachineHiveRepository {
  _Repo(this.stored);
  Machine? stored;
  final removed = <String>[];

  @override
  Future<Machine?> get({String? uuid, int index = -1}) async => stored;

  @override
  Future<Machine> remove(String uuid) async {
    removed.add(uuid);
    return stored!;
  }

  @override
  Future<void> update(Machine machine) async => stored = machine;

  @override
  Future<int> count() async => 0;

  @override
  Future<List<Machine>> fetchAll() async => [];
}

class _Selected extends Fake implements SelectedMachineService {
  @override
  bool isSelectedMachine(Machine? machine) => false;
}

class _Analytics extends Fake implements FirebaseAnalytics {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _Settings extends Fake implements SettingService {}

class _Conn extends Fake implements AppConnectionService {}

void main() {
  const uuid = 'u1';
  final cfg = OidcConfig.create(
    issuer: Uri.parse('https://auth.example.com/'),
    clientId: 'c',
  );

  setUpAll(() {
    talker = Talker(
      logger: TalkerLogger(settings: TalkerLoggerSettings(enableColors: false)),
    );
  });

  Machine machine({OidcConfig? oidc}) => Machine(
    name: 'p',
    httpUri: Uri.parse('http://printer.local'),
    uuid: uuid,
    remoteInterface: RemoteInterface(
      remoteUri: Uri.parse('https://r.example.com'),
      oidcJson: oidc?.toJson(),
    ),
  );

  ProviderContainer containerFor(_Store store, _Repo repo) {
    final c = ProviderContainer(
      overrides: [
        oidcCredentialStoreProvider.overrideWithValue(store),
        oidcClientProvider.overrideWithValue(_Client()),
        machineRepositoryProvider.overrideWithValue(repo),
        selectedMachineServiceProvider.overrideWithValue(_Selected()),
        settingServiceProvider.overrideWithValue(_Settings()),
        appConnectionServiceProvider.overrideWithValue(_Conn()),
        analyticsProvider.overrideWithValue(_Analytics()),
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  test(
    'removeMachine clears the credentials of that machine and invalidates its session',
    () async {
      final store = _Store();
      final repo = _Repo(machine(oidc: cfg));
      final c = containerFor(store, repo);
      store.tokens = OidcTokens(
        accessToken: 'AT',
        refreshToken: 'RT',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
      final session = c.listen(oidcSessionProvider(uuid, cfg), (_, _) {});
      await Future<void>.delayed(Duration.zero);
      expect(session.read(), isA<OidcAuthenticated>());

      await c.read(machineServiceProvider).removeMachine(machine(oidc: cfg));

      expect(repo.removed, [uuid]);
      expect(store.cleared, [uuid]);
      await Future<void>.delayed(Duration.zero);
      expect(session.read(), isA<OidcSignedOut>());
    },
  );

  test(
    'a throwing store does not block the delete and its message is not logged',
    () async {
      final store = _Store(fail: true);
      final repo = _Repo(machine(oidc: cfg));
      final c = containerFor(store, repo);

      await c.read(machineServiceProvider).removeMachine(machine(oidc: cfg));

      expect(repo.removed, [uuid]);
      final log = talker.history.map((e) => e.message ?? '').join('\n');
      expect(log, isNot(contains('SECRET-DETAIL')));
      expect(log, contains('Could not clear stored OIDC credentials'));
    },
  );

  test(
    'machines without OIDC are still cleaned (orphan-safe), without a session to invalidate',
    () async {
      final store = _Store();
      final repo = _Repo(machine());
      final c = containerFor(store, repo);
      await c.read(machineServiceProvider).removeMachine(machine());
      expect(store.cleared, [uuid]);
    },
  );

  test('updateMachine clears when the OIDC config is removed', () async {
    final store = _Store();
    final repo = _Repo(machine(oidc: cfg));
    final c = containerFor(store, repo);
    await c.read(machineServiceProvider).updateMachine(machine());
    expect(store.cleared, [uuid]);
  });

  test(
    'updateMachine clears credentials and the OLD session when issuer or clientId change, not when scopes change or a secret is added',
    () async {
      OidcConfig variant({String issuer = 'https://auth.example.com/', String clientId = 'c', List<String>? scopes, bool secret = false}) =>
          OidcConfig.create(issuer: Uri.parse(issuer), clientId: clientId, scopes: scopes, hasClientSecret: secret);

      final cases = <String, (OidcConfig, bool)>{
        'clientId': (variant(clientId: 'other'), true),
        'issuer': (variant(issuer: 'https://other.example.com/'), true),
        'issuer path': (variant(issuer: 'https://auth.example.com/realm2'), true),
        'scopes only': (variant(scopes: ['openid']), false),
        'secret added': (variant(secret: true), false),
        'identical': (variant(), false),
      };
      for (final entry in cases.entries) {
        final store = _Store();
        final repo = _Repo(machine(oidc: cfg));
        final c = containerFor(store, repo);
        store.tokens = OidcTokens(accessToken: 'AT', refreshToken: 'RT', expiresAt: DateTime.now().add(const Duration(hours: 1)));
        final session = c.listen(oidcSessionProvider(uuid, cfg), (_, _) {});
        await Future<void>.delayed(Duration.zero);
        expect(session.read(), isA<OidcAuthenticated>(), reason: entry.key);

        await c.read(machineServiceProvider).updateMachine(machine(oidc: entry.value.$1));

        expect(store.cleared, entry.value.$2 ? [uuid] : isEmpty, reason: entry.key);
        if (entry.value.$2) {
          await Future<void>.delayed(Duration.zero);
          expect(session.read(), isA<OidcSignedOut>(), reason: '${entry.key}: old session invalidated');
        }
      }
    },
  );

  test('updateMachine clears the secret when hasClientSecret goes true -> false', () async {
    final withSecret = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/'), clientId: 'c', hasClientSecret: true);
    final store = _Store();
    final repo = _Repo(machine(oidc: withSecret));
    final c = containerFor(store, repo);
    await c.read(machineServiceProvider).updateMachine(machine(oidc: cfg));
    expect(store.cleared, [uuid]);
  });

  test('clearOidcCredentials without config clears storage only', () async {
    final store = _Store();
    final c = containerFor(store, _Repo(null));
    final probe = Provider<Ref>((ref) => ref);
    await clearOidcCredentials(c.read(probe), uuid, null);
    expect(store.cleared, [uuid]);
  });
}
