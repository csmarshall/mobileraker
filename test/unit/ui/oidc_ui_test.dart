/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/service/machine_service.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_login_service.dart';
// ignore: depend_on_referenced_packages
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:mobileraker/ui/components/oidc/oidc_ui.dart';

class _FakeMachineService extends Fake implements MachineService {
  _FakeMachineService(this.calls);
  final List<String> calls;

  @override
  Future<void> updateMachine(Machine machine) async => calls.add('updateMachine');
}

class _FakeLoginService extends Fake implements OidcLoginService {
  _FakeLoginService(this.calls);
  final List<String> calls;
  String? lastSecret;

  @override
  Future<void> setClientSecret(String machineUuid, String? secret) async {
    lastSecret = secret;
    calls.add('setClientSecret');
  }
}

Machine _machine({bool oidc = true}) => Machine(
  name: 'm',
  httpUri: Uri.parse('http://printer.local'),
  uuid: 'uuid-1',
  remoteInterface: RemoteInterface(
    remoteUri: Uri.parse('https://remote.example.com'),
    oidcJson: oidc
        ? OidcConfig.create(issuer: Uri.parse('https://auth.example.com'), clientId: 'c', hasClientSecret: true).toJson()
        : null,
  ),
);

class _ResetHost extends HookConsumerWidget {
  const _ResetHost();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    usePendingOidcSecretReset(ref, 'uuid-1');
    return const SizedBox();
  }
}

void main() {
  testWidgets('pending secret is dropped when the page is left without saving', (tester) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final sub = container.listen(pendingOidcSecretProvider('uuid-1'), (_, __) {});
    addTearDown(sub.close);

    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: _ResetHost())));
    await tester.pump();
    // the sheet stores a secret while the page is open
    container.read(pendingOidcSecretProvider('uuid-1').notifier).set(const PendingOidcSecret('abc'));
    expect(container.read(pendingOidcSecretProvider('uuid-1')), isNotNull);

    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const MaterialApp(home: SizedBox())));
    await tester.pump();
    expect(container.read(pendingOidcSecretProvider('uuid-1')), isNull);
  });

  group('parseOidcForm', () {
    OidcFormResult parse({
      String? issuer = 'https://auth.example.com',
      String? clientId = 'cid',
      String? scopes = '',
      String? secret,
      bool clear = false,
      bool had = false,
    }) => parseOidcForm(
      issuer: issuer,
      clientId: clientId,
      scopes: scopes,
      secretInput: secret,
      clearSecret: clear,
      hadSecret: had,
    );

    test('empty section means no OIDC', () {
      final r = parse(issuer: '', clientId: ' ');
      expect(r.config, isNull);
      expect(r.pendingSecret, isNull);
    });

    test('defaults scopes and normalises the issuer', () {
      final r = parse();
      expect(r.config!.issuer.toString(), 'https://auth.example.com/');
      expect(r.config!.scopes, ['openid', 'profile', 'offline_access']);
      expect(r.config!.hasClientSecret, isFalse);
    });

    test('invalid issuer throws the FormatException of OidcConfig.create', () {
      expect(() => parse(issuer: 'http://auth.example.com'), throwsFormatException);
      expect(validateOidcFields(issuer: 'http://auth.example.com', clientId: 'c', scopes: ''), contains('https'));
      expect(validateOidcFields(issuer: 'https://auth.example.com', clientId: 'c', scopes: ''), isNull);
    });

    test('new secret sets the flag and a pending secret', () {
      final r = parse(secret: ' s3cret ');
      expect(r.config!.hasClientSecret, isTrue);
      expect(r.pendingSecret!.secret, 's3cret');
    });

    test('stored secret is kept when the field stays empty, and removed on request', () {
      final keep = parse(had: true);
      expect(keep.config!.hasClientSecret, isTrue);
      expect(keep.pendingSecret, isNull);

      final clear = parse(had: true, clear: true);
      expect(clear.config!.hasClientSecret, isFalse);
      expect(clear.pendingSecret, isNotNull);
      expect(clear.pendingSecret!.secret, isNull);
    });

    test('the serialised config never contains the secret', () {
      final r = parse(secret: 'topsecret');
      expect(r.config!.toJson().toString(), isNot(contains('topsecret')));
    });
  });

  group('saveMachineAndOidcSecret', () {
    test('stores the secret after updateMachine', () async {
      final calls = <String>[];
      final login = _FakeLoginService(calls);
      await saveMachineAndOidcSecret(
        machineService: _FakeMachineService(calls),
        loginService: login,
        machine: _machine(),
        pendingSecret: const PendingOidcSecret('abc'),
      );
      expect(calls, ['updateMachine', 'setClientSecret']);
      expect(login.lastSecret, 'abc');
    });

    test('a pending removal is applied (null secret)', () async {
      final calls = <String>[];
      final login = _FakeLoginService(calls);
      await saveMachineAndOidcSecret(
        machineService: _FakeMachineService(calls),
        loginService: login,
        machine: _machine(),
        pendingSecret: const PendingOidcSecret(null),
      );
      expect(calls, ['updateMachine', 'setClientSecret']);
      expect(login.lastSecret, isNull);
    });

    test('nothing pending or no OIDC config: no secret write', () async {
      final calls = <String>[];
      await saveMachineAndOidcSecret(
        machineService: _FakeMachineService(calls),
        loginService: _FakeLoginService(calls),
        machine: _machine(),
        pendingSecret: null,
      );
      await saveMachineAndOidcSecret(
        machineService: _FakeMachineService(calls),
        loginService: _FakeLoginService(calls),
        machine: _machine(oidc: false),
        pendingSecret: const PendingOidcSecret('x'),
      );
      expect(calls, ['updateMachine', 'updateMachine']);
    });
  });

  group('error mapping', () {
    test('sign-in required is detected directly and when wrapped by Dio', () {
      const e = OidcSignInRequiredException();
      expect(isOidcSignInRequired(e), isTrue);
      expect(
        isOidcSignInRequired(DioException(requestOptions: RequestOptions(path: '/'), error: e)),
        isTrue,
      );
      expect(isOidcSignInRequired(const OidcNetworkException('offline')), isFalse);
      expect(isOidcSignInRequired(null), isFalse);
    });

    test('messages come from the exception type, never its text', () {
      final key = oidcErrorKey(const OidcDiscoveryException('https://secret.example.com/?code=1'));
      expect(key, 'oidc.error.discovery');
      expect(key, isNot(contains('secret')));
      expect(oidcErrorKey(const OidcInvalidGrantException()), 'oidc.error.invalid_grant');
    });
  });
}
