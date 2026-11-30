/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:convert';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:dio/dio.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'protected_resource_discovery.g.dart';

@Riverpod(keepAlive: true)
ProtectedResourceDiscovery protectedResourceDiscovery(Ref ref) => ProtectedResourceDiscovery(dio: Dio());

/// Scopes used when the resource metadata lists none.
const List<String> protectedResourceDefaultScopes = ['openid', 'profile', 'offline_access'];

enum ProtectedResourceErrorType {
  /// The metadata document could not be fetched (connection, TLS, timeout).
  network,

  /// The metadata document is not valid JSON or lacks required members.
  invalidMetadata,

  /// `resource` in the metadata does not match the URL the user typed (RFC 9728 3.3).
  resourceMismatch,

  /// The metadata URL (from the challenge) is not https or not on the typed URL's origin.
  insecureMetadataUrl,

  /// The advertised issuer is not https (http only for loopback) or otherwise unusable.
  insecureIssuer,
}

sealed class ProtectedResourceResult {
  const ProtectedResourceResult();
}

/// The server is protected and advertised an authorization server.
class ProtectedResourceFound extends ProtectedResourceResult {
  const ProtectedResourceFound({required this.issuer, required this.scopes, this.clientId, this.resourceName});

  final Uri issuer;
  final List<String> scopes;

  /// From the non-standard `mobileraker_client_id` hint. Null means the user has to type it.
  final String? clientId;

  /// Human readable `resource_name`, if any. Untrusted text: show it, never act on it.
  final String? resourceName;

  /// Builds the config once a client ID is known. Throws [FormatException] like [OidcConfig.create].
  OidcConfig toConfig({String? clientIdOverride}) =>
      OidcConfig.create(issuer: issuer, clientId: clientIdOverride ?? clientId ?? '', scopes: scopes);
}

/// The server did not demand authentication (or answered with something unrelated).
class ProtectedResourceNotProtected extends ProtectedResourceResult {
  const ProtectedResourceNotProtected();
}

/// The server demands authentication but publishes no usable metadata: the user has to enter the OIDC settings.
class ProtectedResourceNoMetadata extends ProtectedResourceResult {
  const ProtectedResourceNoMetadata();
}

class ProtectedResourceError extends ProtectedResourceResult {
  const ProtectedResourceError(this.type);

  final ProtectedResourceErrorType type;

  @override
  String toString() => 'ProtectedResourceError(${type.name})';
}

/// OAuth 2.0 Protected Resource Metadata discovery (RFC 9728) for the add-printer wizard.
///
/// [dio] must be a dedicated instance WITHOUT logging interceptors; this class never adds any and never logs. URLs
/// with queries and response bodies are never put into results or exceptions.
class ProtectedResourceDiscovery {
  ProtectedResourceDiscovery({required Dio dio}) : _dio = dio;

  final Dio _dio;

  static const String wellKnownPath = '/.well-known/oauth-protected-resource';

  /// [typedUrl] is what the user entered; [statusCode] and [headers] are from the probe request against it.
  Future<ProtectedResourceResult> discover(
    Uri typedUrl, {
    required int statusCode,
    required Map<String, List<String>> headers,
  }) async {
    final is3xx = statusCode >= 300 && statusCode < 400;
    if (statusCode != 401 && !is3xx) return const ProtectedResourceNotProtected();

    final challengeValues = <String>[
      for (final e in headers.entries)
        if (e.key.toLowerCase() == 'www-authenticate') ...e.value,
    ];
    final hinted = bearerResourceMetadata(challengeValues);

    final Uri metadataUri;
    if (hinted != null) {
      final parsed = Uri.tryParse(hinted);
      if (parsed == null || !_isSecure(parsed) || !_sameOrigin(parsed, typedUrl)) {
        return const ProtectedResourceError(ProtectedResourceErrorType.insecureMetadataUrl);
      }
      metadataUri = parsed.removeFragment();
    } else {
      if (!_isSecure(typedUrl)) return const ProtectedResourceNoMetadata();
      metadataUri = Uri(scheme: typedUrl.scheme, host: typedUrl.host, port: typedUrl.port, path: wellKnownPath);
    }

    final Response<dynamic> res;
    try {
      res = await _dio.getUri<dynamic>(
        metadataUri,
        options: Options(
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
          followRedirects: false,
          sendTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 10),
        ),
      );
    } on DioException {
      // Only the type: the exception message may embed the URL or request data.
      return const ProtectedResourceError(ProtectedResourceErrorType.network);
    }

    if (res.statusCode != 200) {
      // A hinted URL that does not answer is a broken server; an absent well-known just means "no metadata".
      return hinted == null
          ? const ProtectedResourceNoMetadata()
          : const ProtectedResourceError(ProtectedResourceErrorType.invalidMetadata);
    }
    return parseMetadata(typedUrl, res.data);
  }

  /// Validates the metadata document [raw] (String or decoded map) against [typedUrl].
  ProtectedResourceResult parseMetadata(Uri typedUrl, Object? raw) {
    final Map<String, dynamic> doc;
    try {
      final v = raw is String ? jsonDecode(raw) : raw;
      if (v is! Map<String, dynamic>) return const ProtectedResourceError(ProtectedResourceErrorType.invalidMetadata);
      doc = v;
    } on FormatException {
      return const ProtectedResourceError(ProtectedResourceErrorType.invalidMetadata);
    }

    final resource = doc['resource'];
    if (resource is! String) return const ProtectedResourceError(ProtectedResourceErrorType.invalidMetadata);
    if (_normalizedOrigin(Uri.tryParse(resource)) != _normalizedOrigin(typedUrl.replace(path: '', query: null, fragment: null))) {
      return const ProtectedResourceError(ProtectedResourceErrorType.resourceMismatch);
    }

    final servers = doc['authorization_servers'];
    if (servers is! List || servers.isEmpty || servers.first is! String) {
      return const ProtectedResourceError(ProtectedResourceErrorType.invalidMetadata);
    }
    final issuer = Uri.tryParse(servers.first as String);
    if (issuer == null || !_isSecure(issuer) || issuer.hasQuery || issuer.hasFragment) {
      return const ProtectedResourceError(ProtectedResourceErrorType.insecureIssuer);
    }

    final listed = doc['scopes_supported'];
    final scopes = listed is List
        ? {'openid', ...listed.whereType<String>().map((e) => e.trim()).where((e) => e.isNotEmpty)}.toList()
        : protectedResourceDefaultScopes;

    final clientHint = doc['mobileraker_client_id'];
    final name = doc['resource_name'];
    return ProtectedResourceFound(
      issuer: issuer.path.endsWith('/') ? issuer : issuer.replace(path: '${issuer.path}/'),
      scopes: scopes,
      clientId: clientHint is String && clientHint.trim().isNotEmpty ? clientHint.trim() : null,
      resourceName: name is String && name.trim().isNotEmpty ? name.trim() : null,
    );
  }

  /// The `resource_metadata` parameter of the first Bearer challenge that has one (RFC 9728 5.1), or null.
  /// [headerValues] are the values of all `WWW-Authenticate` header lines.
  static String? bearerResourceMetadata(Iterable<String> headerValues) {
    for (final value in headerValues) {
      for (final c in _parseChallenges(value)) {
        if (c.scheme != 'bearer') continue;
        final url = c.params['resource_metadata'];
        if (url != null && url.isNotEmpty) return url;
      }
    }
    return null;
  }

  static bool _isSecure(Uri u) =>
      u.host.isNotEmpty && (u.scheme == 'https' || (u.scheme == 'http' && (u.host == 'localhost' || u.host == '127.0.0.1')));

  static bool _sameOrigin(Uri a, Uri b) => a.scheme == b.scheme && a.host == b.host && a.port == b.port;

  /// `scheme://host[:port]` without any path, or null if [u] has a path other than `/` (or is not absolute).
  static String? _normalizedOrigin(Uri? u) {
    if (u == null || u.host.isEmpty || (u.path.isNotEmpty && u.path != '/') || u.hasQuery || u.hasFragment) return null;
    return '${u.scheme}://${u.host}:${u.port}';
  }
}

class _Challenge {
  _Challenge(this.scheme);
  final String scheme;
  final Map<String, String> params = {};
}

bool _isWs(String c) => c == ' ' || c == '\t';

/// Tolerant RFC 9110 11.6.1 parser: any number of challenges in one header value, quoted or unquoted parameter
/// values, token68 credentials are skipped.
List<_Challenge> _parseChallenges(String s) {
  final result = <_Challenge>[];
  var i = 0;
  final n = s.length;

  void skipWs() {
    while (i < n && _isWs(s[i])) {
      i++;
    }
  }

  String readToken() {
    final start = i;
    while (i < n && !_isWs(s[i]) && s[i] != ',' && s[i] != '=' && s[i] != '"') {
      i++;
    }
    return s.substring(start, i);
  }

  String readValue() {
    if (i < n && s[i] == '"') {
      i++;
      final b = StringBuffer();
      while (i < n && s[i] != '"') {
        if (s[i] == r'\' && i + 1 < n) i++;
        b.write(s[i]);
        i++;
      }
      if (i < n) i++; // closing quote
      return b.toString();
    }
    final start = i;
    while (i < n && !_isWs(s[i]) && s[i] != ',') {
      i++;
    }
    return s.substring(start, i);
  }

  _Challenge? current;
  while (i < n) {
    while (i < n && (_isWs(s[i]) || s[i] == ',')) {
      i++;
    }
    if (i >= n) break;
    final name = readToken();
    if (name.isEmpty) {
      i++; // stray '=' or '"'
      continue;
    }
    skipWs();
    if (i < n && s[i] == '=') {
      i++;
      skipWs();
      if (i < n && s[i] == '=') {
        // token68 padding ("abc=="): not a parameter
        while (i < n && s[i] == '=') {
          i++;
        }
        continue;
      }
      final value = readValue();
      if (value.isEmpty && (i >= n || s[i] == ',')) {
        // "abc=" token68 padding
        continue;
      }
      current?.params[name.toLowerCase()] = value;
    } else {
      current = _Challenge(name.toLowerCase());
      result.add(current);
      // token68 right after the scheme ("Negotiate YII="): skip it. A parameter ("realm=...") is left for the loop.
      final save = i;
      if (i < n && s[i] != ',') {
        readToken();
        skipWs();
        final isParam = i < n && s[i] == '=' && !(i + 1 < n && s[i + 1] == '=') && (i + 1 < n && s[i + 1] != ',');
        i = save;
        if (!isParam) {
          readToken();
          while (i < n && s[i] == '=') {
            i++;
          }
        }
      }
    }
  }
  return result;
}
