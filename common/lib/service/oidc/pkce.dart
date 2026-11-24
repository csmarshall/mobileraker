/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:convert';
import 'dart:math';

import 'package:hashlib/hashlib.dart';

/// PKCE (RFC 7636) helpers. All randomness comes from [Random.secure] unless a generator is injected.
class Pkce {
  const Pkce._(this.verifier, this.challenge);

  /// Secret; never log or persist beyond the sign-in attempt.
  final String verifier;
  final String challenge;

  static const _unreserved = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

  static Pkce generate({Random? random, int length = 64}) {
    assert(length >= 43 && length <= 128);
    final r = random ?? Random.secure();
    final verifier = String.fromCharCodes(List.generate(length, (_) => _unreserved.codeUnitAt(r.nextInt(_unreserved.length))));
    return Pkce._(verifier, challengeFor(verifier));
  }

  /// S256: BASE64URL(SHA256(ASCII(verifier))) without padding.
  static String challengeFor(String verifier) =>
      base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');

  /// Random, URL-safe `state` value (256 bits).
  static String generateState({Random? random}) {
    final r = random ?? Random.secure();
    return base64Url.encode(List.generate(32, (_) => r.nextInt(256))).replaceAll('=', '');
  }

  @override
  String toString() => 'Pkce(<redacted>)';
}
