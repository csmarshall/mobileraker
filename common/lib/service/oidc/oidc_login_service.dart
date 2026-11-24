/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:common/service/oidc/pkce.dart';
import 'package:common/util/logger.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_auth_2/flutter_web_auth_2.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'oidc_login_service.g.dart';

/// Custom scheme registered on Android (CallbackActivity) and iOS (CFBundleURLTypes).
const String oidcCallbackScheme = 'mobileraker';

/// Redirect URI that must be registered at the identity provider.
const String oidcRedirectUri = '$oidcCallbackScheme://oidc-callback';

/// Opens [url] in the system browser and returns the callback URL it ends up at.
/// Throws [PlatformException] (code `CANCELED` when the user closes the browser).
typedef OidcAuthenticateFn =
    Future<String> Function({
      required String url,
      required String callbackUrlScheme,
    });

/// Platform error code of flutter_web_auth_2 when the user dismisses the browser.
const String _cancelCode = 'CANCELED';

@Riverpod(keepAlive: true)
OidcAuthenticateFn oidcAuthenticate(Ref ref) =>
    ({required String url, required String callbackUrlScheme}) =>
        // preferEphemeral stays false (the package default, also used by the Obico/OctoEverywhere flows): a shared
        // browser session lets the IdP reuse its existing login / "remember this device" 2FA instead of asking again.
        FlutterWebAuth2.authenticate(
          url: url,
          callbackUrlScheme: callbackUrlScheme,
          options: const FlutterWebAuth2Options(preferEphemeral: false),
        );

@Riverpod(keepAlive: true)
OidcLoginService oidcLoginService(Ref ref) => OidcLoginService(ref);

sealed class OidcLoginResult {
  const OidcLoginResult();
}

class OidcLoginSuccess extends OidcLoginResult {
  const OidcLoginSuccess();

  @override
  String toString() => 'OidcLoginSuccess';
}

/// The user closed the browser without finishing.
class OidcLoginCancelled extends OidcLoginResult {
  const OidcLoginCancelled();

  @override
  String toString() => 'OidcLoginCancelled';
}

class OidcLoginFailure extends OidcLoginResult {
  const OidcLoginFailure(this.error);
  final OidcException error;

  @override
  String toString() => 'OidcLoginFailure($error)';
}

/// Interactive sign-in (authorization code + PKCE). Single entry point for the UI.
///
/// Secrets hygiene: the authorization URL, callback URL, code, verifier, tokens and client secret are never logged
/// and never put into exceptions. Only the failing step and the exception type are logged.
class OidcLoginService {
  OidcLoginService(this._ref);

  final Ref _ref;

  Future<OidcLoginResult> signIn(String machineUuid, OidcConfig config) async {
    var step = 'secret';
    try {
      final store = _ref.read(oidcCredentialStoreProvider);
      final client = _ref.read(oidcClientProvider);

      String? secret;
      if (config.hasClientSecret) {
        secret = await store.readClientSecret(machineUuid);
        if (secret == null || secret.isEmpty) {
          throw const OidcClientSecretMissingException();
        }
      }

      step = 'discovery';
      final metadata = await client.discover(config);

      final pkce = Pkce.generate();
      final state = Pkce.generateState();
      final redirect = Uri.parse(oidcRedirectUri);
      final url = client.buildAuthorizationUrl(
        metadata: metadata,
        config: config,
        redirectUri: redirect,
        state: state,
        codeChallenge: pkce.challenge,
      );

      step = 'browser';
      final String callback;
      try {
        callback = await _ref.read(oidcAuthenticateProvider)(
          url: url.toString(),
          callbackUrlScheme: oidcCallbackScheme,
        );
      } on PlatformException catch (e) {
        if (e.code == _cancelCode) return const OidcLoginCancelled();
        throw OidcBrowserException(e.code);
      }

      step = 'callback';
      final code = client.parseCallback(
        Uri.parse(callback),
        expectedState: state,
      );

      step = 'token';
      final tokens = await client.exchangeCode(
        metadata: metadata,
        config: config,
        code: code,
        redirectUri: redirect,
        codeVerifier: pkce.verifier,
        clientSecret: secret,
      );

      step = 'store';
      await _ref
          .read(oidcSessionProvider(machineUuid, config).notifier)
          .setTokens(tokens);
      return const OidcLoginSuccess();
    } on OidcException catch (e) {
      _warn('OIDC sign-in failed at step "$step": ${e.runtimeType}');
      return OidcLoginFailure(e);
    } on FormatException {
      // e.g. an unparsable callback URL; the message may echo it, so it is dropped.
      _warn('OIDC sign-in failed at step "$step": FormatException');
      return const OidcLoginFailure(OidcBrowserException('invalid_callback'));
    } catch (e) {
      // Anything else (StateError of a disposed ref, ...): only the type is kept, messages may carry secrets.
      _warn('OIDC sign-in failed at step "$step": ${e.runtimeType}');
      return OidcLoginFailure(OidcUnexpectedException(e.runtimeType.toString()));
    }
  }

  /// Null or empty removes the stored secret.
  Future<void> setClientSecret(String machineUuid, String? secret) => _ref
      .read(oidcCredentialStoreProvider)
      .writeClientSecret(machineUuid, secret);

  static void _warn(String message) {
    try {
      talker.warning(message);
    } catch (_) {}
  }
}
