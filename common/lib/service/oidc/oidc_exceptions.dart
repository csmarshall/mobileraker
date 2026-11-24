/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

/// Errors of the OIDC flow. None of these (nor their toString) may contain tokens, codes, verifiers,
/// client secrets or callback URLs.
sealed class OidcException implements Exception {
  const OidcException();
}

/// Discovery failed or returned an untrustworthy document.
class OidcDiscoveryException extends OidcException {
  const OidcDiscoveryException(this.message);
  final String message;

  @override
  String toString() => 'OidcDiscoveryException: $message';
}

/// Callback `state` missing or different from the one we sent.
class OidcStateMismatchException extends OidcException {
  OidcStateMismatchException();

  @override
  String toString() => 'OidcStateMismatchException: state does not match';
}

/// The provider answered the authorization request with an error (or no code).
class OidcAuthorizationException extends OidcException {
  const OidcAuthorizationException({required this.error, this.errorDescription});
  final String error;
  final String? errorDescription;

  @override
  String toString() => 'OidcAuthorizationException: $error${errorDescription != null ? ' ($errorDescription)' : ''}';
}

/// `invalid_grant`: the code or refresh token is dead; the user has to sign in again.
class OidcInvalidGrantException extends OidcException {
  const OidcInvalidGrantException({this.errorDescription});
  final String? errorDescription;

  @override
  String toString() => 'OidcInvalidGrantException: invalid_grant, sign-in required';
}

/// Any other token endpoint failure (HTTP error, unusable response).
class OidcTokenException extends OidcException {
  const OidcTokenException({required this.error, this.statusCode});
  final String error;
  final int? statusCode;

  @override
  String toString() => 'OidcTokenException: $error${statusCode != null ? ' (HTTP $statusCode)' : ''}';
}

/// Transport problem (offline, timeout, TLS...). Retrying later may work.
class OidcNetworkException extends OidcException {
  const OidcNetworkException(this.message);
  final String message;

  @override
  String toString() => 'OidcNetworkException: $message';
}

/// The session has no usable credentials; the user has to sign in (again).
class OidcSignInRequiredException extends OidcException {
  const OidcSignInRequiredException();

  @override
  String toString() => 'OidcSignInRequiredException: sign-in required';
}

/// The config says a client secret is required, but none is stored for this machine.
class OidcClientSecretMissingException extends OidcException {
  const OidcClientSecretMissingException();

  @override
  String toString() => 'OidcClientSecretMissingException: client secret is configured but not stored';
}

/// The system browser could not be opened or failed for a reason other than the user cancelling.
/// Only the platform error code is kept; the message may contain the callback URL.
class OidcBrowserException extends OidcException {
  const OidcBrowserException(this.code);
  final String code;

  @override
  String toString() => 'OidcBrowserException: $code';
}

/// Secure storage could not be read or written. Retrying later may work; this is NOT "no credentials".
/// Only the runtime type of the underlying error is kept (platform messages can contain key names or values).
class OidcStorageException extends OidcException {
  const OidcStorageException(this.errorType);
  final String errorType;

  @override
  String toString() => 'OidcStorageException: $errorType';
}

/// Any other error escaping the OIDC machinery (e.g. a disposed ref). Carries only the runtime type.
class OidcUnexpectedException extends OidcException {
  const OidcUnexpectedException(this.errorType);
  final String errorType;

  @override
  String toString() => 'OidcUnexpectedException: $errorType';
}

/// Runs [body] and maps every error that is not an [OidcException] to an [OidcUnexpectedException], so callers only
/// ever have to deal with typed OIDC errors.
Future<T> guardOidc<T>(Future<T> Function() body) async {
  try {
    return await body();
  } on OidcException {
    rethrow;
  } catch (e) {
    throw OidcUnexpectedException(e.runtimeType.toString());
  }
}
