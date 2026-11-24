/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:typed_data';

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/network/dio_provider.dart';
import 'package:common/network/interceptor/oidc_auth_interceptor.dart';
import 'package:common/network/jrpc_client_provider.dart';
import 'package:common/network/json_rpc_client.dart';
import 'package:common/service/machine_service.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final ResponseBody Function(RequestOptions options, int callNo) respond;
  final List<({Map<String, dynamic> headers, bool followRedirects, Uri uri})> seen = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    seen.add((headers: Map.of(options.headers), followRedirects: options.followRedirects, uri: options.uri));
    await Future<void>.delayed(Duration.zero);
    return respond(options, seen.length);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _status(int code, {Map<String, List<String>>? headers}) =>
    ResponseBody.fromString('{}', code, headers: {Headers.contentTypeHeader: ['application/json'], ...?headers});

typedef _TokenFn = Future<String?> Function({bool forceRefresh, String? staleToken});

void main() {
  final base = BaseOptions(baseUrl: 'https://remote.example.com');

  Dio dioWith(_Adapter adapter, _TokenFn tokenFn) {
    final dio = Dio(base)..httpClientAdapter = adapter;
    dio.interceptors.add(OidcAuthInterceptor(dio: dio, accessToken: tokenFn));
    return dio;
  }

  test('attaches Bearer token and disables redirects', () async {
    final a = _Adapter((_, _) => _status(200));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => 'AT1');
    await dio.get('/printer/info');
    expect(a.seen.single.headers['Authorization'], 'Bearer AT1');
    expect(a.seen.single.followRedirects, isFalse);
  });

  test('null token -> typed error, no request sent', () async {
    final a = _Adapter((_, _) => _status(200));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => null);
    await expectLater(
      dio.get('/x'),
      throwsA(isA<DioException>().having((e) => e.error, 'error', isA<OidcSignInRequiredException>())),
    );
    expect(a.seen, isEmpty);
  });

  test('network OidcException -> typed error, no unauthenticated request', () async {
    final a = _Adapter((_, _) => _status(200));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => throw const OidcNetworkException('down'));
    await expectLater(
      dio.get('/x'),
      throwsA(isA<DioException>().having((e) => e.error, 'error', isA<OidcNetworkException>())),
    );
    expect(a.seen, isEmpty);
  });

  test('a non-OidcException from the token function (e.g. StateError of a disposed ref) becomes a typed error', () async {
    final a = _Adapter((_, _) => _status(200));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => throw StateError('SECRET-detail'));
    await expectLater(
      dio.get('/x'),
      throwsA(
        isA<DioException>().having((e) => e.error, 'error', isA<OidcUnexpectedException>()).having((e) => e.toString(), 'toString', isNot(contains('SECRET'))),
      ),
    );
    expect(a.seen, isEmpty);
  });

  test('a non-OidcException from the forced refresh after a 401 becomes a typed error', () async {
    final a = _Adapter((_, _) => _status(401));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => forceRefresh ? throw StateError('x') : 'AT1');
    await expectLater(
      dio.get('/x'),
      throwsA(isA<DioException>().having((e) => e.error, 'error', isA<OidcUnexpectedException>())),
    );
  });

  test('401 -> one forced refresh with stale token, one retry with new token', () async {
    final calls = <({bool force, String? stale})>[];
    final a = _Adapter((o, n) => n == 1 ? _status(401) : _status(200));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async {
      calls.add((force: forceRefresh, stale: staleToken));
      return forceRefresh ? 'AT2' : 'AT1';
    });
    final res = await dio.post('/printer/gcode/script', data: {'script': 'G28'});
    expect(res.statusCode, 200);
    expect(a.seen.map((s) => s.headers['Authorization']), ['Bearer AT1', 'Bearer AT2']);
    expect(calls.where((c) => c.force), [(force: true, stale: 'AT1')]);
  });

  test('second 401 does not loop', () async {
    final a = _Adapter((_, _) => _status(401));
    var n = 0;
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => forceRefresh ? 'AT${++n + 1}' : 'AT1');
    await expectLater(dio.get('/x'), throwsA(isA<DioException>().having((e) => e.response?.statusCode, 'status', 401)));
    expect(a.seen, hasLength(2));
    expect(n, 1);
  });

  test('401 and refresh yields null (sign-in required) -> typed error', () async {
    final a = _Adapter((_, _) => _status(401));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => forceRefresh ? null : 'AT1');
    await expectLater(
      dio.get('/x'),
      throwsA(isA<DioException>().having((e) => e.error, 'error', isA<OidcSignInRequiredException>())),
    );
    expect(a.seen, hasLength(1));
  });

  test('refresh returns the same token -> no retry, original 401 surfaces', () async {
    final a = _Adapter((_, _) => _status(401));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => 'AT1');
    await expectLater(dio.get('/x'), throwsA(isA<DioException>()));
    expect(a.seen, hasLength(1));
  });

  test('302 to another host is treated as 401', () async {
    final a = _Adapter(
      (o, n) => n == 1 ? _status(302, headers: {'location': ['https://idp.example.org/login']}) : _status(200),
    );
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => forceRefresh ? 'AT2' : 'AT1');
    final res = await dio.get('/x');
    expect(res.statusCode, 200);
    expect(a.seen.last.headers['Authorization'], 'Bearer AT2');
  });

  test('302 to the same host (absolute or relative) is not an auth failure', () async {
    for (final loc in ['https://remote.example.com/other', '/other']) {
      final a = _Adapter((_, _) => _status(302, headers: {'location': [loc]}));
      var forced = false;
      final dio = dioWith(a, ({forceRefresh = false, staleToken}) async {
        forced |= forceRefresh;
        return 'AT1';
      });
      await expectLater(dio.get('/x'), throwsA(isA<DioException>()));
      expect(forced, isFalse, reason: loc);
      expect(a.seen, hasLength(1));
    }
  });

  test('FormData bodies are not retried', () async {
    final a = _Adapter((_, _) => _status(401));
    final dio = dioWith(a, ({forceRefresh = false, staleToken}) async => forceRefresh ? 'AT2' : 'AT1');
    await expectLater(
      dio.post('/server/files/upload', data: FormData.fromMap({'a': 'b'})),
      throwsA(isA<DioException>()),
    );
    expect(a.seen, hasLength(1));
  });

  test('two parallel 401s cause exactly one refresh (real session)', () async {
    final config = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/'), clientId: 'c');
    final now = DateTime.utc(2026, 1, 1, 12);
    final store = _MemStore()
      ..tokens = OidcTokens(accessToken: 'AT-old', refreshToken: 'RT0', expiresAt: now.add(const Duration(hours: 1)));
    final client = _CountingClient();
    final container = ProviderContainer(
      overrides: [
        oidcCredentialStoreProvider.overrideWithValue(store),
        oidcClientProvider.overrideWithValue(client),
        oidcClockProvider.overrideWithValue(() => now),
      ],
    );
    addTearDown(container.dispose);
    final session = container.read(oidcSessionProvider('m', config).notifier);

    final a = _Adapter((o, n) => o.headers['Authorization'] == 'Bearer AT-new' ? _status(200) : _status(401));
    final dio = dioWith(a, session.accessToken);
    final results = await Future.wait([dio.get('/a'), dio.get('/b')]);
    expect(results.map((r) => r.statusCode), [200, 200]);
    expect(client.refreshCalls, 1);
  });

  test('log-safe headers fully redact Authorization', () {
    final s = headersLogSafeOf({
      'authorization': 'Bearer SECRETTOKEN',
      'Authorization': 'Basic abcdefgh',
      'X-Api-Key': 'keykeykey1234',
    });
    expect(s, isNot(contains('SECRETTOKEN')));
    expect(s, isNot(contains('Bear')));
    expect(s, isNot(contains('abcdefgh')));
    expect(s, isNot(contains('Basic')));
    expect(s, contains('X-Api-Key'));
  });

  group('dioClient wiring', () {
    const uuid = 'uuid-1';
    final oidcCfg = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/'), clientId: 'c');

    Machine machine({OidcConfig? oidc}) => Machine(
      name: 'p',
      httpUri: Uri.parse('http://printer.local'),
      uuid: uuid,
      remoteInterface: RemoteInterface(remoteUri: Uri.parse('https://remote.example.com'), oidcJson: oidc?.toJson()),
    );

    ProviderContainer containerFor(Machine m, ClientType type, _MemStore store) {
      final c = ProviderContainer(
        overrides: [
          machineProvider(uuid).overrideWith((ref) async => m),
          jrpcClientTypeProvider(uuid).overrideWithValue(type),
          oidcCredentialStoreProvider.overrideWithValue(store),
          oidcClientProvider.overrideWithValue(_CountingClient()),
        ],
      );
      addTearDown(c.dispose);
      return c;
    }

    test('interceptor first, only for manual client with oidc; no Authorization in base headers', () async {
      final store = _MemStore();
      var c = containerFor(machine(oidc: oidcCfg), ClientType.manual, store);
      await c.read(machineProvider(uuid).future);
      final dio = c.read(dioClientProvider(uuid));
      // Dio itself installs ImplyContentTypeInterceptor at index 0; ours must precede every app interceptor.
      final oidcIdx = dio.interceptors.indexWhere((i) => i is OidcAuthInterceptor);
      expect(oidcIdx, 1);
      expect(dio.interceptors.length, greaterThan(2));
      expect(dio.options.headers.keys.map((k) => k.toLowerCase()), isNot(contains('authorization')));

      c = containerFor(machine(), ClientType.manual, store);
      await c.read(machineProvider(uuid).future);
      expect(c.read(dioClientProvider(uuid)).interceptors.whereType<OidcAuthInterceptor>(), isEmpty);

      c = containerFor(machine(oidc: oidcCfg), ClientType.local, store);
      await c.read(machineProvider(uuid).future);
      expect(c.read(dioClientProvider(uuid)).interceptors.whereType<OidcAuthInterceptor>(), isEmpty);
    });

    test('a token refresh does not rebuild the Dio instance', () async {
      final store = _MemStore()
        ..tokens = OidcTokens(
          accessToken: 'AT-old',
          refreshToken: 'RT0',
          expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
        );
      final c = containerFor(machine(oidc: oidcCfg), ClientType.manual, store);
      await c.read(machineProvider(uuid).future);
      final sub = c.listen(dioClientProvider(uuid), (_, _) {});
      final before = sub.read();
      await c.read(oidcSessionProvider(uuid, oidcCfg).notifier).accessToken();
      expect(store.tokens!.accessToken, 'AT-new');
      expect(identical(c.read(dioClientProvider(uuid)), before), isTrue);
    });
  });
}

class _MemStore extends OidcCredentialStore {
  _MemStore() : super(const FlutterSecureStorage());
  OidcTokens? tokens;

  @override
  Future<OidcTokens?> readTokens(String uuid, {required String fingerprint}) async => tokens;

  @override
  Future<void> writeTokens(String uuid, OidcTokens t, {required String fingerprint}) async {
    await Future<void>.delayed(Duration.zero);
    tokens = t;
  }

  @override
  Future<void> clearTokens(String uuid) async => tokens = null;

  @override
  Future<String?> readClientSecret(String uuid) async => null;
}

class _CountingClient extends OidcClient {
  _CountingClient() : super(dio: Dio());
  int refreshCalls = 0;

  @override
  Future<OidcProviderMetadata> discover(OidcConfig config) async => OidcProviderMetadata(
    issuer: config.issuer,
    authorizationEndpoint: Uri.parse('https://auth.example.com/a'),
    tokenEndpoint: Uri.parse('https://auth.example.com/t'),
  );

  @override
  Future<OidcTokens> refresh({
    required OidcProviderMetadata metadata,
    required OidcConfig config,
    required String refreshToken,
    String? clientSecret,
  }) async {
    refreshCalls++;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return OidcTokens(
      accessToken: 'AT-new',
      refreshToken: 'RT1',
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
    );
  }
}
