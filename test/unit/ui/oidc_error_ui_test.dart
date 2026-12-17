/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:io';

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_session.dart';
// ignore: depend_on_referenced_packages
import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mobileraker/ui/components/connection/machine_connection_guard.dart';
import 'package:mobileraker/ui/components/oidc/oidc_ui.dart';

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

Widget _host(OidcSessionState s, List<String> calls) => EasyLocalization(
  supportedLocales: const [Locale('en')],
  path: 'unused',
  assetLoader: const _EmptyLoader(),
  child: Builder(
    builder: (context) => MaterialApp(
      locale: context.locale,
      localizationsDelegates: context.localizationDelegates,
      supportedLocales: context.supportedLocales,
      home: Scaffold(
        body: OidcSessionStatusView(session: s, onSignIn: () => calls.add('in'), onSignOut: () => calls.add('out')),
      ),
    ),
  ),
);

class _EmptyLoader extends AssetLoader {
  const _EmptyLoader();

  @override
  Future<Map<String, dynamic>> load(String path, Locale locale) async => {};
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
  });

  group('oidcSignInConfigFor (decides the dashboard sign-in state)', () {
    test('sign-in required with OIDC config -> config', () {
      expect(oidcSignInConfigFor(_machine(), const OidcSignInRequiredException()), isNotNull);
    });
    test('wrapped in DioException -> config', () {
      final e = DioException(requestOptions: RequestOptions(), error: const OidcSignInRequiredException());
      expect(oidcSignInConfigFor(_machine(), e), isNotNull);
    });
    test('sign-in required without OIDC config -> null (old behaviour)', () {
      expect(oidcSignInConfigFor(_machine(oidc: false), const OidcSignInRequiredException()), isNull);
    });
    test('SocketException / null -> null (old behaviour)', () {
      expect(oidcSignInConfigFor(_machine(), const SocketException('x')), isNull);
      expect(oidcSignInConfigFor(_machine(), null), isNull);
    });
  });

  group('OidcSessionStatusView buttons', () {
    for (final (name, state, shown, hidden) in <(String, OidcSessionState, String, String)>[
      ('signed out', const OidcSignedOut(), 'oidc.sign_in', 'oidc.sign_out'),
      ('sign-in required', const OidcSignInRequired(OidcSignInReason.noRefreshToken), 'oidc.sign_in', 'oidc.sign_out'),
      ('authenticated', OidcAuthenticated(DateTime(2030)), 'oidc.sign_out', 'oidc.sign_in'),
    ]) {
      testWidgets('$name shows only $shown', (tester) async {
        final calls = <String>[];
        await tester.pumpWidget(_host(state, calls));
        await tester.pumpAndSettle();
        expect(find.text(shown), findsOneWidget);
        expect(find.text(hidden), findsNothing);
        await tester.tap(find.byType(TextButton));
        expect(calls, [shown == 'oidc.sign_in' ? 'in' : 'out']);
      });
    }
  });
}
