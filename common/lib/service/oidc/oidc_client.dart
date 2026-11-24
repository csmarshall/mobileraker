/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:convert';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:dio/dio.dart';

/// Lifetime assumed when the token endpoint sends no (or an unparsable) `expires_in`.
const Duration oidcDefaultExpiresIn = Duration(seconds: 3600);

class OidcProviderMetadata {
  const OidcProviderMetadata({
    required this.issuer,
    required this.authorizationEndpoint,
    required this.tokenEndpoint,
    this.endSessionEndpoint,
  });

  final Uri issuer;
  final Uri authorizationEndpoint;
  final Uri tokenEndpoint;
  final Uri? endSessionEndpoint;
}

class OidcTokens {
  const OidcTokens({required this.accessToken, required this.expiresAt, this.refreshToken, this.issuedAt});

  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;

  /// When the token was issued. Null for records stored before this field existed.
  final DateTime? issuedAt;

  /// Throws [FormatException] if the map is not a valid token record.
  factory OidcTokens.fromJson(Map<String, dynamic> json) {
    final access = json['access_token'];
    final refresh = json['refresh_token'];
    final expires = json['expires_at'];
    if (access is! String || access.isEmpty) throw const FormatException('invalid token record');
    if (refresh != null && refresh is! String) throw const FormatException('invalid token record');
    final issued = json['issued_at'];
    if (expires is! String) throw const FormatException('invalid token record');
    if (issued != null && issued is! String) throw const FormatException('invalid token record');
    return OidcTokens(
      accessToken: access,
      refreshToken: refresh as String?,
      expiresAt: DateTime.parse(expires).toUtc(),
      issuedAt: issued == null ? null : DateTime.parse(issued as String).toUtc(),
    );
  }

  /// Contains the secrets in clear text; only for secure storage.
  Map<String, dynamic> toJson() => {
    'access_token': accessToken,
    'refresh_token': ?refreshToken,
    'expires_at': expiresAt.toUtc().toIso8601String(),
    'issued_at': ?issuedAt?.toUtc().toIso8601String(),
  };

  @override
  String toString() => 'OidcTokens(expiresAt: $expiresAt, hasRefreshToken: ${refreshToken != null})';
}

/// Protocol-only OIDC client (authorization code + PKCE). No UI, browser or storage.
///
/// [dio] must be a dedicated instance WITHOUT logging interceptors; this class never adds any.
class OidcClient {
  OidcClient({required Dio dio, DateTime Function()? clock}) : _dio = dio, _clock = clock ?? DateTime.now;

  final Dio _dio;
  final DateTime Function() _clock;

  Future<OidcProviderMetadata> discover(OidcConfig config) async {
    final Response<dynamic> res;
    try {
      res = await _dio.getUri<dynamic>(
        config.discoveryUri,
        options: Options(validateStatus: (_) => true, responseType: ResponseType.plain),
      );
    } on DioException catch (e) {
      throw OidcNetworkException(_describe(e));
    }
    if (res.statusCode != 200) throw OidcDiscoveryException('discovery returned HTTP ${res.statusCode}');
    final doc = _decode(res.data);
    if (doc == null) throw const OidcDiscoveryException('discovery document is not valid JSON');

    final issuerRaw = doc['issuer'];
    if (issuerRaw is! String) throw const OidcDiscoveryException('discovery document has no issuer');
    final issuer = _withSlash(Uri.tryParse(issuerRaw));
    if (issuer == null || issuer != config.issuer) {
      throw const OidcDiscoveryException('issuer in discovery document does not match configured issuer');
    }
    Uri endpoint(String key, {bool required = true}) {
      final v = doc[key];
      if (v == null && !required) return Uri();
      if (v is! String) throw OidcDiscoveryException('discovery document has no $key');
      final u = Uri.tryParse(v);
      if (u == null || !_isSecure(u)) throw OidcDiscoveryException('$key must be https');
      return u;
    }

    final end = doc['end_session_endpoint'] == null ? null : endpoint('end_session_endpoint');
    return OidcProviderMetadata(
      issuer: issuer,
      authorizationEndpoint: endpoint('authorization_endpoint'),
      tokenEndpoint: endpoint('token_endpoint'),
      endSessionEndpoint: end,
    );
  }

  Uri buildAuthorizationUrl({
    required OidcProviderMetadata metadata,
    required OidcConfig config,
    required Uri redirectUri,
    required String state,
    required String codeChallenge,
  }) {
    return metadata.authorizationEndpoint.replace(
      queryParameters: {
        ...metadata.authorizationEndpoint.queryParameters,
        'response_type': 'code',
        'client_id': config.clientId,
        'redirect_uri': redirectUri.toString(),
        'scope': config.scopes.join(' '),
        'state': state,
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
      },
    );
  }

  /// Returns the authorization code. Throws [OidcAuthorizationException] / [OidcStateMismatchException].
  String parseCallback(Uri callback, {required String expectedState}) {
    final q = callback.queryParameters;
    if (q['state'] != expectedState) throw OidcStateMismatchException();
    final error = q['error'];
    if (error != null) throw OidcAuthorizationException(error: error, errorDescription: q['error_description']);
    final code = q['code'];
    if (code == null || code.isEmpty) throw const OidcAuthorizationException(error: 'missing_code');
    return code;
  }

  Future<OidcTokens> exchangeCode({
    required OidcProviderMetadata metadata,
    required OidcConfig config,
    required String code,
    required Uri redirectUri,
    required String codeVerifier,
    String? clientSecret,
  }) {
    return _token(metadata, config, clientSecret, {
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': redirectUri.toString(),
      'code_verifier': codeVerifier,
    });
  }

  Future<OidcTokens> refresh({
    required OidcProviderMetadata metadata,
    required OidcConfig config,
    required String refreshToken,
    String? clientSecret,
  }) {
    return _token(metadata, config, clientSecret, {'grant_type': 'refresh_token', 'refresh_token': refreshToken}, fallbackRefreshToken: refreshToken);
  }

  Future<OidcTokens> _token(
    OidcProviderMetadata metadata,
    OidcConfig config,
    String? clientSecret,
    Map<String, String> form, {
    String? fallbackRefreshToken,
  }) async {
    final headers = <String, String>{};
    final body = {...form};
    if (clientSecret != null && clientSecret.isNotEmpty) {
      // RFC 6749 2.3.1: form-urlencode id and secret before base64.
      final cred = '${Uri.encodeQueryComponent(config.clientId)}:${Uri.encodeQueryComponent(clientSecret)}';
      headers['authorization'] = 'Basic ${base64.encode(utf8.encode(cred))}';
    } else {
      body['client_id'] = config.clientId;
    }

    final Response<dynamic> res;
    try {
      res = await _dio.postUri<dynamic>(
        metadata.tokenEndpoint,
        data: body,
        options: Options(
          contentType: Headers.formUrlEncodedContentType,
          headers: headers,
          validateStatus: (_) => true,
          responseType: ResponseType.plain,
        ),
      );
    } on DioException catch (e) {
      throw OidcNetworkException(_describe(e));
    }

    final json = _decode(res.data);
    final status = res.statusCode ?? 0;
    if (status < 200 || status >= 300) {
      final error = json?['error'];
      if (error == 'invalid_grant') {
        throw OidcInvalidGrantException(errorDescription: json?['error_description'] as String?);
      }
      throw OidcTokenException(error: error is String ? error : 'http_error', statusCode: status);
    }
    if (json == null) throw OidcTokenException(error: 'invalid_response', statusCode: status);

    final access = json['access_token'];
    final type = json['token_type'];
    if (access is! String || access.isEmpty) throw OidcTokenException(error: 'missing_access_token', statusCode: status);
    if (type is! String || type.toLowerCase() != 'bearer') {
      throw OidcTokenException(error: 'unsupported_token_type', statusCode: status);
    }
    final expiresIn = json['expires_in'];
    final seconds = expiresIn is num ? expiresIn.toInt() : int.tryParse('$expiresIn') ?? oidcDefaultExpiresIn.inSeconds;
    final issuedAt = _clock();
    final rt = json['refresh_token'];
    return OidcTokens(
      accessToken: access,
      refreshToken: rt is String && rt.isNotEmpty ? rt : fallbackRefreshToken,
      expiresAt: issuedAt.add(Duration(seconds: seconds)),
      issuedAt: issuedAt,
    );
  }

  static Map<String, dynamic>? _decode(Object? raw) {
    try {
      final v = raw is String ? jsonDecode(raw) : raw;
      return v is Map<String, dynamic> ? v : null;
    } on FormatException {
      return null;
    }
  }

  static Uri? _withSlash(Uri? u) => u == null ? null : (u.path.endsWith('/') ? u : u.replace(path: '${u.path}/'));

  static bool _isSecure(Uri u) =>
      u.host.isNotEmpty && (u.scheme == 'https' || (u.scheme == 'http' && (u.host == 'localhost' || u.host == '127.0.0.1')));

  // Deliberately not DioException.toString/message: those can embed request data.
  static String _describe(DioException e) => e.type.name;
}
