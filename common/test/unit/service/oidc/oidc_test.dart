/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/pkce.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);

  final ({int status, Object body}) Function(RequestOptions) handler;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    final r = handler(options);
    final body = r.body is String ? r.body as String : jsonEncode(r.body);
    return ResponseBody.fromString(body, r.status, headers: {
      Headers.contentTypeHeader: ['application/json'],
    });
  }

  @override
  void close({bool force = false}) {}
}

const _secretToken = 'AT-super-secret-access';
const _secretRefresh = 'RT-super-secret-refresh';
const _secretClient = 'CS-super-secret-client';
const _secretCode = 'CODE-secret-123';
const _secretVerifier = 'VERIFIER-secret-xyz';

void main() {
  final config = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/realm'), clientId: 'mobileraker');
  final redirect = Uri.parse('mobileraker://oidc-callback');
  final now = DateTime.utc(2026, 1, 1, 12);

  Map<String, dynamic> discoveryDoc({String? issuer, String? auth, String? token, String? endSession}) => {
    'issuer': issuer ?? 'https://auth.example.com/realm',
    'authorization_endpoint': auth ?? 'https://auth.example.com/realm/auth',
    'token_endpoint': token ?? 'https://auth.example.com/realm/token',
    'end_session_endpoint': ?endSession,
  };

  OidcClient clientFor(_FakeAdapter a) {
    final dio = Dio()..httpClientAdapter = a;
    return OidcClient(dio: dio, clock: () => now);
  }

  final metadata = OidcProviderMetadata(
    issuer: Uri.parse('https://auth.example.com/realm/'),
    authorizationEndpoint: Uri.parse('https://auth.example.com/realm/auth'),
    tokenEndpoint: Uri.parse('https://auth.example.com/realm/token'),
  );

  group('Pkce', () {
    test('RFC 7636 appendix B vector', () {
      expect(Pkce.challengeFor('dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk'), 'E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM');
    });

    test('verifier length and charset, uniqueness', () {
      final re = RegExp(r'^[A-Za-z0-9\-._~]{43,128}$');
      final a = Pkce.generate();
      final b = Pkce.generate();
      expect(re.hasMatch(a.verifier), isTrue);
      expect(a.verifier, isNot(b.verifier));
      expect(a.challenge, Pkce.challengeFor(a.verifier));
      expect(a.challenge.contains('='), isFalse);
    });

    test('state is random and url safe', () {
      final s = Pkce.generateState();
      expect(s.length, greaterThanOrEqualTo(16));
      expect(RegExp(r'^[A-Za-z0-9\-_]+$').hasMatch(s), isTrue);
      expect(Pkce.generateState(), isNot(s));
    });
  });

  group('discovery', () {
    test('parses document and requests the discovery uri', () async {
      final a = _FakeAdapter((_) => (status: 200, body: discoveryDoc(endSession: 'https://auth.example.com/realm/logout')));
      final m = await clientFor(a).discover(config);
      expect(a.requests.single.uri, config.discoveryUri);
      expect(m.issuer.toString(), 'https://auth.example.com/realm/');
      expect(m.authorizationEndpoint.path, '/realm/auth');
      expect(m.tokenEndpoint.path, '/realm/token');
      expect(m.endSessionEndpoint?.path, '/realm/logout');
    });

    test('issuer in document with trailing slash is accepted', () async {
      final a = _FakeAdapter((_) => (status: 200, body: discoveryDoc(issuer: 'https://auth.example.com/realm/')));
      await clientFor(a).discover(config);
    });

    test('issuer mismatch rejected', () async {
      final a = _FakeAdapter((_) => (status: 200, body: discoveryDoc(issuer: 'https://evil.example.com/realm')));
      expect(clientFor(a).discover(config), throwsA(isA<OidcDiscoveryException>()));
    });

    test('non-https endpoints rejected, localhost http allowed', () async {
      for (final doc in [
        discoveryDoc(auth: 'http://auth.example.com/auth'),
        discoveryDoc(token: 'http://auth.example.com/token'),
        discoveryDoc(endSession: 'http://auth.example.com/logout'),
      ]) {
        expect(clientFor(_FakeAdapter((_) => (status: 200, body: doc))).discover(config), throwsA(isA<OidcDiscoveryException>()));
      }
      final local = OidcConfig.create(issuer: Uri.parse('http://localhost:8080/r'), clientId: 'c');
      final a = _FakeAdapter((_) => (
        status: 200,
        body: discoveryDoc(issuer: 'http://localhost:8080/r', auth: 'http://localhost:8080/a', token: 'http://127.0.0.1:8080/t'),
      ));
      await clientFor(a).discover(local);
    });

    test('missing endpoints, bad json and http errors are discovery/network errors', () async {
      expect(clientFor(_FakeAdapter((_) => (status: 200, body: {'issuer': 'https://auth.example.com/realm'}))).discover(config),
          throwsA(isA<OidcDiscoveryException>()));
      expect(clientFor(_FakeAdapter((_) => (status: 200, body: 'not json'))).discover(config), throwsA(isA<OidcDiscoveryException>()));
      expect(clientFor(_FakeAdapter((_) => (status: 404, body: ''))).discover(config), throwsA(isA<OidcDiscoveryException>()));
    });
  });

  group('authorization url', () {
    test('contains all parameters', () {
      final uri = clientFor(_FakeAdapter((_) => (status: 200, body: {}))).buildAuthorizationUrl(
        metadata: metadata,
        config: config,
        redirectUri: redirect,
        state: 'st',
        codeChallenge: 'ch',
      );
      expect(uri.origin, 'https://auth.example.com');
      expect(uri.path, '/realm/auth');
      expect(uri.queryParameters, {
        'response_type': 'code',
        'client_id': 'mobileraker',
        'redirect_uri': 'mobileraker://oidc-callback',
        'scope': 'openid profile offline_access',
        'state': 'st',
        'code_challenge': 'ch',
        'code_challenge_method': 'S256',
      });
    });
  });

  group('callback', () {
    final c = clientFor(_FakeAdapter((_) => (status: 200, body: {})));
    test('returns code when state matches', () {
      expect(c.parseCallback(Uri.parse('mobileraker://oidc-callback?code=$_secretCode&state=abc'), expectedState: 'abc'), _secretCode);
    });
    test('state mismatch or missing', () {
      expect(() => c.parseCallback(Uri.parse('mobileraker://oidc-callback?code=x&state=zzz'), expectedState: 'abc'),
          throwsA(isA<OidcStateMismatchException>()));
      expect(() => c.parseCallback(Uri.parse('mobileraker://oidc-callback?code=x'), expectedState: 'abc'),
          throwsA(isA<OidcStateMismatchException>()));
    });
    test('provider error surfaces typed exception', () {
      expect(
        () => c.parseCallback(Uri.parse('mobileraker://oidc-callback?error=access_denied&error_description=nope&state=abc'), expectedState: 'abc'),
        throwsA(isA<OidcAuthorizationException>()
            .having((e) => e.error, 'error', 'access_denied')
            .having((e) => e.errorDescription, 'desc', 'nope')),
      );
    });
    test('missing code', () {
      expect(() => c.parseCallback(Uri.parse('mobileraker://oidc-callback?state=abc'), expectedState: 'abc'),
          throwsA(isA<OidcAuthorizationException>()));
    });
  });

  group('token endpoint', () {
    Map<String, dynamic> tokenBody({Object? rt = _secretRefresh, String type = 'Bearer'}) => {
      'access_token': _secretToken,
      'refresh_token': ?rt,
      'token_type': type,
      'expires_in': 300,
      'id_token': 'ignored.jwt.value',
    };

    test('code exchange, public client', () async {
      final a = _FakeAdapter((_) => (status: 200, body: tokenBody()));
      final t = await clientFor(a).exchangeCode(
        metadata: metadata, config: config, code: _secretCode, redirectUri: redirect, codeVerifier: _secretVerifier);
      final r = a.requests.single;
      expect(r.method, 'POST');
      expect(r.uri, metadata.tokenEndpoint);
      expect(r.contentType, startsWith('application/x-www-form-urlencoded'));
      expect(r.headers.containsKey('authorization'), isFalse);
      expect(r.data, {
        'grant_type': 'authorization_code',
        'code': _secretCode,
        'redirect_uri': 'mobileraker://oidc-callback',
        'code_verifier': _secretVerifier,
        'client_id': 'mobileraker',
      });
      expect(t.accessToken, _secretToken);
      expect(t.refreshToken, _secretRefresh);
      expect(t.expiresAt, now.add(const Duration(seconds: 300)));
    });

    test('missing or unparsable expires_in falls back to the default lifetime and records issuedAt', () async {
      for (final bad in <Object?>[null, 'soon', <String>[]]) {
        final a = _FakeAdapter((_) => (status: 200, body: {...tokenBody(), 'expires_in': bad}));
        final t = await clientFor(a).exchangeCode(
          metadata: metadata, config: config, code: _secretCode, redirectUri: redirect, codeVerifier: _secretVerifier);
        expect(t.expiresAt, now.add(oidcDefaultExpiresIn), reason: '$bad');
        expect(t.issuedAt, now);
      }
      expect(oidcDefaultExpiresIn, const Duration(seconds: 3600));
    });

    test('client_secret_basic form-urlencodes id and secret', () async {
      final a = _FakeAdapter((_) => (status: 200, body: tokenBody()));
      final cfg = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/realm'), clientId: 'my id:1', hasClientSecret: true);
      await clientFor(a).exchangeCode(
        metadata: metadata, config: cfg, code: 'c', redirectUri: redirect, codeVerifier: 'v', clientSecret: 's e+c/ret');
      final expected = base64.encode(utf8.encode('${Uri.encodeQueryComponent('my id:1')}:${Uri.encodeQueryComponent('s e+c/ret')}'));
      expect(a.requests.single.headers['authorization'], 'Basic $expected');
      expect((a.requests.single.data as Map).containsKey('client_id'), isFalse);
    });

    test('refresh keeps old refresh token when none returned', () async {
      final a = _FakeAdapter((_) => (status: 200, body: tokenBody(rt: null, type: 'bearer')));
      final t = await clientFor(a).refresh(metadata: metadata, config: config, refreshToken: 'old-rt');
      expect(a.requests.single.data, {'grant_type': 'refresh_token', 'refresh_token': 'old-rt', 'client_id': 'mobileraker'});
      expect(t.refreshToken, 'old-rt');
    });

    test('refresh uses rotated refresh token', () async {
      final a = _FakeAdapter((_) => (status: 200, body: tokenBody()));
      final t = await clientFor(a).refresh(metadata: metadata, config: config, refreshToken: 'old-rt');
      expect(t.refreshToken, _secretRefresh);
    });

    test('non-bearer token type rejected', () async {
      final a = _FakeAdapter((_) => (status: 200, body: tokenBody(type: 'DPoP')));
      expect(clientFor(a).refresh(metadata: metadata, config: config, refreshToken: 'r'), throwsA(isA<OidcTokenException>()));
    });

    test('invalid_grant is distinct', () async {
      final a = _FakeAdapter((_) => (status: 400, body: {'error': 'invalid_grant', 'error_description': 'expired'}));
      expect(clientFor(a).refresh(metadata: metadata, config: config, refreshToken: 'r'), throwsA(isA<OidcInvalidGrantException>()));
    });

    test('other server errors are token exceptions, transport errors are network exceptions', () async {
      final a = _FakeAdapter((_) => (status: 500, body: {'error': 'server_error'}));
      expect(clientFor(a).refresh(metadata: metadata, config: config, refreshToken: 'r'),
          throwsA(isA<OidcTokenException>().having((e) => e.error, 'error', 'server_error')));
      final b = _FakeAdapter((o) => throw DioException.connectionError(requestOptions: o, reason: 'down'));
      expect(clientFor(b).refresh(metadata: metadata, config: config, refreshToken: 'r'), throwsA(isA<OidcNetworkException>()));
    });

    test('Dio has no logging interceptor requirement: client does not add interceptors', () {
      final dio = Dio()..httpClientAdapter = _FakeAdapter((_) => (status: 200, body: {}));
      final before = dio.interceptors.length;
      OidcClient(dio: dio);
      expect(dio.interceptors.length, before);
    });
  });

  group('secrets hygiene', () {
    test('toString never contains secrets', () async {
      final a = _FakeAdapter((_) => (status: 200, body: {
        'access_token': _secretToken, 'refresh_token': _secretRefresh, 'token_type': 'Bearer', 'expires_in': 60}));
      final t = await clientFor(a).exchangeCode(
        metadata: metadata, config: config, code: _secretCode, redirectUri: redirect, codeVerifier: _secretVerifier, clientSecret: _secretClient);
      const secrets = [_secretToken, _secretRefresh, _secretClient, _secretCode, _secretVerifier];
      final callback = Uri.parse('mobileraker://oidc-callback?code=$_secretCode&state=abc');
      final strings = <String>[
        t.toString(),
        OidcStateMismatchException().toString(),
        OidcAuthorizationException(error: 'access_denied', errorDescription: 'nope').toString(),
        const OidcDiscoveryException('bad').toString(),
        const OidcInvalidGrantException().toString(),
        const OidcTokenException(error: 'server_error', statusCode: 500).toString(),
        const OidcNetworkException('down').toString(),
      ];
      try {
        clientFor(a).parseCallback(callback, expectedState: 'other');
      } on OidcException catch (e) {
        strings.add(e.toString());
      }
      await expectLater(
        clientFor(_FakeAdapter((_) => (status: 400, body: {'error': 'invalid_grant'})))
            .refresh(metadata: metadata, config: config, refreshToken: _secretRefresh, clientSecret: _secretClient),
        throwsA(predicate((e) {
          strings.add(e.toString());
          return true;
        })),
      );
      for (final s in strings) {
        for (final secret in secrets) {
          expect(s, isNot(contains(secret)));
        }
        expect(s, isNot(contains('oidc-callback')));
      }
    });
  });
}
