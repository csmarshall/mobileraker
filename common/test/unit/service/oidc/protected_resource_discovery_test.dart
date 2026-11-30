/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:convert';
import 'dart:typed_data';

import 'package:common/service/oidc/protected_resource_discovery.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.status, this.body, {this.throwType});
  final int status;
  final String body;
  final DioExceptionType? throwType;
  final List<Uri> requests = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options.uri);
    if (throwType != null) throw DioException(requestOptions: options, type: throwType!);
    return ResponseBody.fromString(body, status, headers: {Headers.contentTypeHeader: ['application/json']});
  }

  @override
  void close({bool force = false}) {}
}

const _issuer = 'https://auth.example.com/application/o/mobileraker/';

String _meta({
  String resource = 'https://printer.example.com',
  Object? servers = const [_issuer],
  Object? scopes = const ['openid', 'profile', 'offline_access'],
  Object? clientId = 'mobileraker',
  String? name = 'My printer',
}) => jsonEncode({
  'resource': resource,
  'authorization_servers': ?servers,
  'scopes_supported': ?scopes,
  'mobileraker_client_id': ?clientId,
  'resource_name': ?name,
});

final _typed = Uri.parse('https://printer.example.com');
const _wk = 'https://printer.example.com/.well-known/oauth-protected-resource';

Map<String, List<String>> _challenge(String v) => {'www-authenticate': [v]};

void main() {
  group('bearerResourceMetadata', () {
    String? parse(Iterable<String> v) => ProtectedResourceDiscovery.bearerResourceMetadata(v);

    test('quoted', () => expect(parse(['Bearer resource_metadata="https://a/b"']), 'https://a/b'));
    test('unquoted', () => expect(parse(['Bearer resource_metadata=https://a/b']), 'https://a/b'));
    test('case-insensitive scheme and param', () {
      expect(parse(['BEARER Resource_Metadata="https://a/b"']), 'https://a/b');
    });
    test('with realm and error params around it', () {
      expect(parse(['Bearer realm="x", error="invalid_token", resource_metadata="https://a/b"']), 'https://a/b');
    });
    test('Basic first then Bearer in one header', () {
      expect(parse(['Basic realm="x", Bearer resource_metadata="https://a/b"']), 'https://a/b');
    });
    test('Basic and Bearer on separate header lines', () {
      expect(parse(['Basic realm="x"', 'Bearer resource_metadata="https://a/b"']), 'https://a/b');
    });
    test('Basic does not leak its params into Bearer and vice versa', () {
      expect(parse(['Bearer realm="x", Basic resource_metadata="https://a/b"']), isNull);
    });
    test('token68 credentials are skipped', () {
      expect(parse(['Negotiate YIIB==, Bearer resource_metadata="https://a/b"']), 'https://a/b');
    });
    test('escaped quote and comma inside quotes', () {
      expect(parse([r'Bearer realm="a, \"b\"", resource_metadata="https://a/b"']), 'https://a/b');
    });
    test('no Bearer / no param / empty', () {
      expect(parse(['Basic realm="x"']), isNull);
      expect(parse(['Bearer realm="x"']), isNull);
      expect(parse(['']), isNull);
      expect(parse([]), isNull);
    });
    test('unterminated quote does not hang', () {
      expect(parse(['Bearer resource_metadata="https://a/b']), 'https://a/b');
    });
  });

  group('discover', () {
    ProtectedResourceDiscovery make(_Adapter a) => ProtectedResourceDiscovery(dio: Dio()..httpClientAdapter = a);

    test('200 is not protected, no request made', () async {
      final a = _Adapter(200, '');
      expect(await make(a).discover(_typed, statusCode: 200, headers: {}), isA<ProtectedResourceNotProtected>());
      expect(a.requests, isEmpty);
    });

    test('found via challenge, with all fields', () async {
      final a = _Adapter(200, _meta());
      final r = await make(a).discover(
        _typed,
        statusCode: 401,
        headers: _challenge('Bearer resource_metadata="$_wk"'),
      );
      expect(r, isA<ProtectedResourceFound>());
      final f = r as ProtectedResourceFound;
      expect(f.issuer.toString(), _issuer);
      expect(f.clientId, 'mobileraker');
      expect(f.resourceName, 'My printer');
      expect(f.scopes, ['openid', 'profile', 'offline_access']);
      expect(f.toConfig().clientId, 'mobileraker');
      expect(a.requests.single.toString(), _wk);
    });

    test('falls back to well-known without a challenge (also for a typed URL with a path)', () async {
      final a = _Adapter(200, _meta());
      final r = await make(a).discover(Uri.parse('https://printer.example.com/printer/'), statusCode: 401, headers: {});
      expect(r, isA<ProtectedResourceFound>());
      expect(a.requests.single.toString(), _wk);
    });

    test('3xx triggers discovery too', () async {
      final a = _Adapter(200, _meta());
      expect(await make(a).discover(_typed, statusCode: 302, headers: {}), isA<ProtectedResourceFound>());
    });

    test('well-known 404 is protectedButNoMetadata', () async {
      expect(await make(_Adapter(404, '')).discover(_typed, statusCode: 401, headers: {}), isA<ProtectedResourceNoMetadata>());
    });

    test('hinted URL that answers 404 is an error, not silently ignored', () async {
      final r = await make(_Adapter(404, '')).discover(_typed, statusCode: 401, headers: _challenge('Bearer resource_metadata="$_wk"'));
      expect((r as ProtectedResourceError).type, ProtectedResourceErrorType.invalidMetadata);
    });

    test('plain http typed URL without hint: no request, no metadata', () async {
      final a = _Adapter(200, _meta());
      final r = await make(a).discover(Uri.parse('http://192.168.1.5'), statusCode: 401, headers: {});
      expect(r, isA<ProtectedResourceNoMetadata>());
      expect(a.requests, isEmpty);
    });

    group('metadata URL enforcement', () {
      Future<ProtectedResourceResult> withHint(String url, {Uri? typed}) async {
        final a = _Adapter(200, _meta());
        final r = await make(a).discover(typed ?? _typed, statusCode: 401, headers: _challenge('Bearer resource_metadata="$url"'));
        expect(a.requests, isEmpty, reason: 'must not fetch a rejected URL');
        return r;
      }

      test('cross-origin host rejected', () async {
        final r = await withHint('https://evil.example.net/.well-known/oauth-protected-resource');
        expect((r as ProtectedResourceError).type, ProtectedResourceErrorType.insecureMetadataUrl);
      });
      test('different port rejected', () async {
        expect(await withHint('https://printer.example.com:8443/x'), isA<ProtectedResourceError>());
      });
      test('http rejected', () async {
        expect(await withHint('http://printer.example.com/x'), isA<ProtectedResourceError>());
      });
      test('http downgrade on an http typed host rejected (not loopback)', () async {
        expect(await withHint('http://printer.example.com/x', typed: Uri.parse('http://printer.example.com')), isA<ProtectedResourceError>());
      });
      test('relative URL rejected', () async {
        expect(await withHint('/.well-known/oauth-protected-resource'), isA<ProtectedResourceError>());
      });
    });

    group('metadata validation', () {
      Future<ProtectedResourceResult> run(String body) =>
          make(_Adapter(200, body)).discover(_typed, statusCode: 401, headers: {});
      ProtectedResourceErrorType? errType(ProtectedResourceResult r) => r is ProtectedResourceError ? r.type : null;

      test('resource mismatch rejected', () async {
        expect(errType(await run(_meta(resource: 'https://other.example.com'))), ProtectedResourceErrorType.resourceMismatch);
      });
      test('resource with a path rejected', () async {
        expect(errType(await run(_meta(resource: 'https://printer.example.com/x'))), ProtectedResourceErrorType.resourceMismatch);
      });
      test('trailing slash and default port normalised', () async {
        expect(await run(_meta(resource: 'https://printer.example.com/')), isA<ProtectedResourceFound>());
        expect(await run(_meta(resource: 'https://printer.example.com:443')), isA<ProtectedResourceFound>());
      });
      test('http issuer rejected', () async {
        expect(errType(await run(_meta(servers: ['http://auth.example.com/']))), ProtectedResourceErrorType.insecureIssuer);
      });
      test('http issuer allowed on localhost', () async {
        final r = await run(_meta(servers: ['http://localhost:9000/o/']));
        expect(r, isA<ProtectedResourceFound>());
      });
      test('first authorization server wins', () async {
        final r = await run(_meta(servers: [_issuer, 'https://second.example.com/'])) as ProtectedResourceFound;
        expect(r.issuer.toString(), _issuer);
      });
      test('issuer gets a trailing slash', () async {
        final r = await run(_meta(servers: ['https://auth.example.com/o/m'])) as ProtectedResourceFound;
        expect(r.issuer.toString(), 'https://auth.example.com/o/m/');
      });
      test('missing / empty authorization_servers', () async {
        expect(errType(await run(_meta(servers: null))), ProtectedResourceErrorType.invalidMetadata);
        expect(errType(await run(_meta(servers: <String>[]))), ProtectedResourceErrorType.invalidMetadata);
      });
      test('missing client hint -> null', () async {
        final r = await run(_meta(clientId: null)) as ProtectedResourceFound;
        expect(r.clientId, isNull);
        expect(() => r.toConfig(), throwsFormatException);
        expect(r.toConfig(clientIdOverride: 'typed').clientId, 'typed');
      });
      test('blank client hint -> null', () async {
        expect(((await run(_meta(clientId: '  '))) as ProtectedResourceFound).clientId, isNull);
      });
      test('scopes default when absent', () async {
        final r = await run(_meta(scopes: null)) as ProtectedResourceFound;
        expect(r.scopes, ['openid', 'profile', 'offline_access']);
      });
      test('scopes: openid always included, offline_access only if listed', () async {
        final r = await run(_meta(scopes: ['profile'])) as ProtectedResourceFound;
        expect(r.scopes, ['openid', 'profile']);
        expect(r.toConfig(clientIdOverride: 'c').scopes, ['openid', 'profile']);
      });
      test('malformed JSON', () async {
        expect(errType(await run('{not json')), ProtectedResourceErrorType.invalidMetadata);
        expect(errType(await run('[1,2]')), ProtectedResourceErrorType.invalidMetadata);
      });
    });

    test('network error maps to error(network) without leaking details', () async {
      final r = await make(_Adapter(0, '', throwType: DioExceptionType.connectionTimeout)).discover(_typed, statusCode: 401, headers: {});
      expect(r, isA<ProtectedResourceError>());
      expect((r as ProtectedResourceError).type, ProtectedResourceErrorType.network);
      expect(r.toString(), isNot(contains('example.com')));
    });
  });
}
