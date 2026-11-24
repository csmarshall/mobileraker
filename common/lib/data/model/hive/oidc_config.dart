/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:freezed_annotation/freezed_annotation.dart';

part 'oidc_config.freezed.dart';
part 'oidc_config.g.dart';

/// OpenID Connect settings (authorization code + PKCE) for a remote connection.
///
/// SECURITY: The client secret is NEVER part of this model and is never written to Hive.
/// [hasClientSecret] only records that a secret exists; the secret itself lives in
/// flutter_secure_storage.
///
/// Instances should be built via [OidcConfig.create] (or [OidcConfig.fromJson]), which normalise and
/// validate the input. The raw freezed constructor does neither.
@freezed
sealed class OidcConfig with _$OidcConfig {
  const factory OidcConfig({
    required Uri issuer,
    required String clientId,
    @Default(['openid', 'profile', 'offline_access']) List<String> scopes,
    @Default(false) bool hasClientSecret,
  }) = _OidcConfig;

  const OidcConfig._();

  /// Builds a normalised and validated config. Throws a [FormatException] if the input is invalid.
  factory OidcConfig.create({
    required Uri issuer,
    required String clientId,
    List<String>? scopes,
    bool hasClientSecret = false,
  }) {
    final trimmedClientId = clientId.trim();
    _validate(issuer, trimmedClientId);

    final path = issuer.path;
    final normalizedIssuer = path.endsWith('/') ? issuer : issuer.replace(path: '$path/');

    return OidcConfig(
      issuer: normalizedIssuer,
      clientId: trimmedClientId,
      scopes: _normalizeScopes(scopes ?? const ['openid', 'profile', 'offline_access']),
      hasClientSecret: hasClientSecret,
    );
  }

  /// Parses and re-validates, so stored data cannot bypass the rules of [OidcConfig.create].
  factory OidcConfig.fromJson(Map<String, dynamic> json) => _$OidcConfigFromJson(json)._revalidated();

  OidcConfig _revalidated() =>
      OidcConfig.create(issuer: issuer, clientId: clientId, scopes: scopes, hasClientSecret: hasClientSecret);

  Uri get discoveryUri => issuer.replace(path: '${issuer.path}.well-known/openid-configuration');

  @override
  String toString() => 'OidcConfig(issuer: $issuer, clientId: $clientId, scopes: $scopes)';

  static void _validate(Uri issuer, String clientId) {
    if (clientId.isEmpty) throw const FormatException('OIDC clientId must not be empty');
    if (issuer.host.isEmpty) throw FormatException('OIDC issuer must have a host', issuer.toString());
    if (issuer.hasQuery || issuer.hasFragment) {
      throw FormatException('OIDC issuer must not contain a query or fragment', issuer.toString());
    }
    final isLoopback = issuer.host == 'localhost' || issuer.host == '127.0.0.1';
    final schemeOk = issuer.scheme == 'https' || (issuer.scheme == 'http' && isLoopback);
    if (!schemeOk) {
      throw FormatException('OIDC issuer must use https (http only for localhost/127.0.0.1)', issuer.toString());
    }
  }

  static List<String> _normalizeScopes(List<String> scopes) {
    final result = <String>[];
    for (final s in scopes) {
      final t = s.trim();
      if (t.isNotEmpty && !result.contains(t)) result.add(t);
    }
    if (!result.contains('openid')) result.insert(0, 'openid');
    return result;
  }
}
