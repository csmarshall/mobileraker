/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:convert';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_login_service.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/oidc/pkce.dart';
import 'package:common/util/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:talker_flutter/talker_flutter.dart';

class _Req {
  _Req(this.uri, this.headers, this.body);
  final Uri uri;
  final Map<String, dynamic> headers;
  final String body;
}

class _Adapter implements HttpClientAdapter {
  final requests = <_Req>[];
  int discoveryStatus = 200;
  int tokenStatus = 200;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    String body = '';
    if (requestStream != null) {
      final bytes = <int>[];
      await for (final c in requestStream) {
        bytes.addAll(c);
      }
      body = utf8.decode(bytes);
    }
    requests.add(_Req(options.uri, Map.of(options.headers), body));
    const json = {
      Headers.contentTypeHeader: ['application/json'],
    };
    if (options.uri.path.endsWith('openid-configuration')) {
      return ResponseBody.fromString(
        jsonEncode({
          'issuer': 'https://auth.example.com/',
          'authorization_endpoint': 'https://auth.example.com/authorize',
          'token_endpoint': 'https://auth.example.com/token',
        }),
        discoveryStatus,
        headers: json,
      );
    }
    return ResponseBody.fromString(
      jsonEncode({
        'access_token': 'AT-secret',
        'refresh_token': 'RT-secret',
        'token_type': 'Bearer',
        'expires_in': 300,
      }),
      tokenStatus,
      headers: json,
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  const uuid = 'm1';
  final now = DateTime.utc(2026, 1, 1, 12);
  final plain = OidcConfig.create(
    issuer: Uri.parse('https://auth.example.com/'),
    clientId: 'my-client',
  );
  final withSecret = OidcConfig.create(
    issuer: Uri.parse('https://auth.example.com/'),
    clientId: 'my-client',
    hasClientSecret: true,
  );

  late _Adapter adapter;
  late ProviderContainer container;
  late List<Map<String, String>>
  launched; // captured query parameters of every authenticate call
  late Future<String> Function(Uri authUrl) browser;

  setUpAll(() {
    talker = Talker(
      logger: TalkerLogger(settings: TalkerLoggerSettings(enableColors: false)),
    );
  });

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    adapter = _Adapter();
    launched = [];
    browser = (u) async =>
        '${u.queryParameters['redirect_uri']}?code=CODE-secret&state=${u.queryParameters['state']}';
    final dio = Dio()..httpClientAdapter = adapter;
    container = ProviderContainer(
      overrides: [
        oidcClientProvider.overrideWithValue(
          OidcClient(dio: dio, clock: () => now),
        ),
        oidcClockProvider.overrideWithValue(() => now),
        oidcAuthenticateProvider.overrideWithValue(({
          required String url,
          required String callbackUrlScheme,
        }) {
          expect(callbackUrlScheme, 'mobileraker');
          final u = Uri.parse(url);
          launched.add(u.queryParameters);
          return browser(u);
        }),
      ],
    );
    addTearDown(container.dispose);
  });

  OidcLoginService service() => container.read(oidcLoginServiceProvider);
  OidcCredentialStore store() => container.read(oidcCredentialStoreProvider);
  OidcSessionState session(OidcConfig c) =>
      container.read(oidcSessionProvider(uuid, c));
  Iterable<_Req> tokenCalls() =>
      adapter.requests.where((r) => r.uri.path == '/token');
  String log() => talker.history.map((e) => e.message ?? '').join('\n');

  test('any other error (not just OidcException/PlatformException) becomes an OidcLoginFailure, without its message', () async {
    browser = (_) async => throw StateError('SECRET-detail');
    final result = await service().signIn(uuid, plain);
    expect(
      result,
      isA<OidcLoginFailure>().having((f) => f.error, 'error', isA<OidcUnexpectedException>()),
    );
    expect(result.toString(), isNot(contains('SECRET')));
    expect(log(), isNot(contains('SECRET')));
    expect(log(), contains('StateError'));
  });

  test(
    'happy path stores tokens and the session becomes authenticated',
    () async {
      final result = await service().signIn(uuid, plain);
      expect(result, isA<OidcLoginSuccess>());
      final stored = await store().readTokens(uuid, fingerprint: oidcConfigFingerprint(plain));
      expect(stored?.accessToken, 'AT-secret');
      expect(stored?.refreshToken, 'RT-secret');
      expect(
        session(plain),
        OidcAuthenticated(now.add(const Duration(seconds: 300))),
      );
      final body = Uri.splitQueryString(tokenCalls().single.body);
      expect(body['grant_type'], 'authorization_code');
      expect(body['code'], 'CODE-secret');
      expect(body['redirect_uri'], oidcRedirectUri);
      expect(body['client_id'], 'my-client');
      expect(
        Pkce.challengeFor(body['code_verifier']!),
        launched.single['code_challenge'],
      );
    },
  );

  test(
    'authorization URL carries S256 challenge, state, scope, redirect and client_id',
    () async {
      await service().signIn(uuid, plain);
      final q = launched.single;
      expect(q['response_type'], 'code');
      expect(q['code_challenge_method'], 'S256');
      expect(q['code_challenge'], matches(RegExp(r'^[A-Za-z0-9_-]{43}$')));
      expect(q['state'], isNotEmpty);
      expect(q['scope'], 'openid profile offline_access');
      expect(q['redirect_uri'], 'mobileraker://oidc-callback');
      expect(q['client_id'], 'my-client');
    },
  );

  test('state mismatch fails and stores nothing', () async {
    browser = (u) async => '$oidcRedirectUri?code=CODE-secret&state=other';
    final result = await service().signIn(uuid, plain);
    expect(
      result,
      isA<OidcLoginFailure>().having(
        (f) => f.error,
        'error',
        isA<OidcStateMismatchException>(),
      ),
    );
    expect(await store().readTokens(uuid, fingerprint: oidcConfigFingerprint(plain)), isNull);
    expect(tokenCalls(), isEmpty);
    expect(session(plain), isA<OidcSignedOut>());
  });

  test('user cancel yields cancelled', () async {
    browser = (u) async => throw PlatformException(
      code: 'CANCELED',
      message: 'User canceled login',
    );
    expect(await service().signIn(uuid, plain), isA<OidcLoginCancelled>());
    expect(await store().readTokens(uuid, fingerprint: oidcConfigFingerprint(plain)), isNull);
  });

  test('other browser errors fail with only the code', () async {
    browser = (u) async => throw PlatformException(
      code: 'WEIRD',
      message: 'mobileraker://oidc-callback?code=CODE-secret',
    );
    final result = await service().signIn(uuid, plain);
    expect(
      result,
      isA<OidcLoginFailure>().having(
        (f) => f.error.toString(),
        'error',
        'OidcBrowserException: WEIRD',
      ),
    );
  });

  test('IdP error in callback fails with the error code', () async {
    browser = (u) async =>
        '$oidcRedirectUri?error=access_denied&state=${u.queryParameters['state']}';
    final result = await service().signIn(uuid, plain);
    expect(
      result,
      isA<OidcLoginFailure>().having(
        (f) => f.error,
        'error',
        isA<OidcAuthorizationException>().having(
          (e) => e.error,
          'error',
          'access_denied',
        ),
      ),
    );
    expect(await store().readTokens(uuid, fingerprint: oidcConfigFingerprint(plain)), isNull);
  });

  test('discovery failure fails and the browser is never launched', () async {
    adapter.discoveryStatus = 500;
    final result = await service().signIn(uuid, plain);
    expect(
      result,
      isA<OidcLoginFailure>().having(
        (f) => f.error,
        'error',
        isA<OidcDiscoveryException>(),
      ),
    );
    expect(launched, isEmpty);
  });

  test('token endpoint failure fails and stores nothing', () async {
    adapter.tokenStatus = 400;
    final result = await service().signIn(uuid, plain);
    expect(
      result,
      isA<OidcLoginFailure>().having(
        (f) => f.error,
        'error',
        isA<OidcTokenException>(),
      ),
    );
    expect(await store().readTokens(uuid, fingerprint: oidcConfigFingerprint(plain)), isNull);
  });

  test(
    'stored client secret is sent as Basic auth on the token call',
    () async {
      await service().setClientSecret(uuid, 's3cret');
      expect(await service().signIn(uuid, withSecret), isA<OidcLoginSuccess>());
      final call = tokenCalls().single;
      expect(
        call.headers['authorization'],
        'Basic ${base64.encode(utf8.encode('my-client:s3cret'))}',
      );
      expect(Uri.splitQueryString(call.body).containsKey('client_id'), isFalse);
    },
  );

  test(
    'hasClientSecret without a stored secret fails before any network or browser',
    () async {
      final result = await service().signIn(uuid, withSecret);
      expect(
        result,
        isA<OidcLoginFailure>().having(
          (f) => f.error,
          'error',
          isA<OidcClientSecretMissingException>(),
        ),
      );
      expect(launched, isEmpty);
      expect(adapter.requests, isEmpty);
    },
  );

  test('setClientSecret writes and null removes', () async {
    await service().setClientSecret(uuid, 'abc');
    expect(await store().readClientSecret(uuid), 'abc');
    await service().setClientSecret(uuid, null);
    expect(await store().readClientSecret(uuid), isNull);
  });

  test(
    'no secret, token, code, verifier or callback URL reaches the log or exceptions',
    () async {
      await service().setClientSecret(uuid, 's3cret');
      // success, state mismatch, IdP error, bad callback, token failure
      await service().signIn(uuid, withSecret);
      final results = <OidcLoginResult>[];
      browser = (u) async => '$oidcRedirectUri?code=CODE-secret&state=other';
      results.add(await service().signIn(uuid, withSecret));
      browser = (u) async =>
          '$oidcRedirectUri?error=access_denied&error_description=nope&state=${u.queryParameters['state']}';
      results.add(await service().signIn(uuid, withSecret));
      browser = (u) async => 'http://[bad CODE-secret';
      results.add(await service().signIn(uuid, withSecret));
      adapter.tokenStatus = 400;
      browser = (u) async =>
          '$oidcRedirectUri?code=CODE-secret&state=${u.queryParameters['state']}';
      results.add(await service().signIn(uuid, withSecret));

      final verifiers = tokenCalls().map(
        (r) => Uri.splitQueryString(r.body)['code_verifier']!,
      );
      final haystack = [log(), ...results.map((r) => r.toString())].join('\n');
      expect(log(), isNotEmpty);
      for (final needle in [
        'CODE-secret',
        'AT-secret',
        'RT-secret',
        's3cret',
        'oidc-callback',
        'code_challenge',
        ...verifiers,
        ...launched.map((q) => q['state']!),
      ]) {
        expect(haystack.contains(needle), isFalse, reason: 'leaked $needle');
      }
    },
  );
}
