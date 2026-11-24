/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/exceptions/mobileraker_exception.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:dio/dio.dart';

typedef OidcAccessTokenFn = Future<String?> Function({bool forceRefresh, String? staleToken});

/// Runs the token function and maps anything that is not an [OidcException] (a PlatformException from storage, a
/// StateError from a disposed ref...) to one, so a request can never fail with an untyped or secret-bearing error.
Future<String?> _token(OidcAccessTokenFn fn, {bool forceRefresh = false, String? staleToken}) =>
    guardOidc(() => fn(forceRefresh: forceRefresh, staleToken: staleToken));

const _kTokenUsed = 'mrOidcTokenUsed';
const _kRetried = 'mrOidcRetried';

/// Attaches the OIDC access token as `Authorization: Bearer` and recovers once from an auth rejection.
///
/// This is a plain [Interceptor], not a [QueuedInterceptor]: a queued interceptor serialises all requests, so every
/// request would wait behind a slow token refresh (and the retry via `dio.fetch` inside `onError` would queue behind
/// itself). Request coalescing is already done by the session (single-flight refresh + `staleToken` dedupe).
class OidcAuthInterceptor extends Interceptor {
  OidcAuthInterceptor({required Dio dio, required OidcAccessTokenFn accessToken})
    : _dio = dio,
      _accessToken = accessToken;

  final Dio _dio;
  final OidcAccessTokenFn _accessToken;

  @override
  Future<void> onRequest(RequestOptions options, RequestInterceptorHandler handler) async {
    // An auth proxy answers with a redirect to the IdP; we must see that instead of following it.
    options.followRedirects = false;

    if (options.extra[_kRetried] == true) {
      // Retry: the header was already set to the fresh token.
      return handler.next(options);
    }

    try {
      final token = await _token(_accessToken);
      if (token == null) return handler.reject(_failure(options, const OidcSignInRequiredException()));
      options.extra[_kTokenUsed] = token;
      options.headers['Authorization'] = 'Bearer $token';
      handler.next(options);
    } on OidcException catch (e) {
      handler.reject(_failure(options, e));
    }
  }

  @override
  Future<void> onError(DioException err, ErrorInterceptorHandler handler) async {
    final options = err.requestOptions;
    final usedToken = options.extra[_kTokenUsed] as String?;
    if (usedToken == null || options.extra[_kRetried] == true || !_isAuthRejection(err)) {
      return handler.next(err);
    }
    // Multipart bodies are single-use streams and cannot be replayed.
    if (options.data is FormData) return handler.next(err);

    final String? fresh;
    try {
      fresh = await _token(_accessToken, forceRefresh: true, staleToken: usedToken);
    } on OidcException catch (e) {
      return handler.reject(_failure(options, e));
    }
    if (fresh == null) return handler.reject(_failure(options, const OidcSignInRequiredException()));
    if (fresh == usedToken) return handler.next(err); // nothing new to try

    // Retrying non-idempotent requests (Moonraker POSTs are commands such as gcode) is safe here: a 401/redirect to
    // the IdP means the proxy rejected the request before it reached Moonraker, so nothing was executed.
    options.extra[_kRetried] = true;
    options.headers['Authorization'] = 'Bearer $fresh';
    try {
      handler.resolve(await _dio.fetch<dynamic>(options));
    } on DioException catch (e) {
      handler.reject(e);
    }
  }

  /// 401, or a redirect that leaves the request's host (an IdP login page).
  ///
  /// Known limitation: an IdP that lives on the SAME host as the printer (e.g. an auth proxy that redirects to
  /// `/oauth2/start` on its own host) cannot be told apart from an ordinary redirect of the application itself, so such
  /// a redirect is surfaced as-is and NOT treated as an auth failure (no forced refresh). Treating every same-host
  /// redirect as one would turn normal Moonraker redirects into refresh loops.
  static bool _isAuthRejection(DioException err) {
    final response = err.response;
    final status = response?.statusCode;
    if (status == 401) return true;
    if (status == null || status < 300 || status >= 400) return false;
    final location = response!.headers.value('location');
    if (location == null) return false;
    final target = Uri.tryParse(location);
    if (target == null || !target.hasAuthority) return false; // relative: same host
    return target.host != err.requestOptions.uri.host;
  }

  static DioException _failure(RequestOptions options, OidcException cause) => MobilerakerDioException(
    requestOptions: options,
    type: DioExceptionType.unknown,
    error: cause,
    message: cause.toString(),
  );
}
