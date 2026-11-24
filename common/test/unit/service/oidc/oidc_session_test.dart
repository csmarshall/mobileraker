/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/service/oidc/oidc_client.dart';
import 'package:common/service/oidc/oidc_credential_store.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeStore extends OidcCredentialStore {
  _FakeStore(this.events) : super(const FlutterSecureStorage());

  final List<String> events;
  OidcTokens? tokens;
  String? secret;
  int reads = 0;
  OidcException? readError;

  @override
  Future<OidcTokens?> readTokens(String uuid, {required String fingerprint}) async {
    reads++;
    if (readError != null) throw readError!;
    return tokens;
  }

  /// If set, the next write lands in the "storage" immediately (call order) but only completes when this does.
  Completer<void>? holdNextWrite;

  @override
  Future<void> writeTokens(String uuid, OidcTokens t, {required String fingerprint}) async {
    final hold = holdNextWrite;
    if (hold != null) {
      holdNextWrite = null;
      events.add('write');
      tokens = t;
      await hold.future;
      return;
    }
    // Like the platform channel, the write takes effect in call order and only its completion is asynchronous.
    events.add('write');
    tokens = t;
    await Future<void>.delayed(Duration.zero);
  }

  @override
  Future<void> clearTokens(String uuid) async {
    events.add('clear');
    tokens = null;
  }

  @override
  Future<String?> readClientSecret(String uuid) async => secret;

  @override
  Future<void> writeClientSecret(String uuid, String? s) async => secret = s;
}

class _RefreshCall {
  _RefreshCall(this.refreshToken, this.clientSecret);
  final String refreshToken;
  final String? clientSecret;
}

class _FakeClient extends OidcClient {
  _FakeClient(this.events) : super(dio: Dio());

  final List<String> events;
  final calls = <_RefreshCall>[];
  int discoverCalls = 0;
  Future<OidcTokens> Function(int n) handler = (n) async => throw StateError('no handler');

  @override
  Future<OidcProviderMetadata> discover(OidcConfig config) async {
    discoverCalls++;
    return OidcProviderMetadata(
      issuer: config.issuer,
      authorizationEndpoint: Uri.parse('https://auth.example.com/a'),
      tokenEndpoint: Uri.parse('https://auth.example.com/t'),
    );
  }

  @override
  Future<OidcTokens> refresh({
    required OidcProviderMetadata metadata,
    required OidcConfig config,
    required String refreshToken,
    String? clientSecret,
  }) {
    events.add('refresh');
    calls.add(_RefreshCall(refreshToken, clientSecret));
    return handler(calls.length);
  }
}

void main() {
  const uuid = 'm1';
  final config = OidcConfig.create(issuer: Uri.parse('https://auth.example.com/'), clientId: 'c');
  var now = DateTime.utc(2026, 1, 1, 12);

  late List<String> events;
  late _FakeStore store;
  late _FakeClient client;
  late ProviderContainer container;

  OidcTokens tok(String at, {String? rt = 'RT0', Duration valid = const Duration(minutes: 5)}) =>
      OidcTokens(accessToken: at, refreshToken: rt, expiresAt: now.add(valid));

  OidcSession session() => container.read(oidcSessionProvider(uuid, config).notifier);
  OidcSessionState state() => container.read(oidcSessionProvider(uuid, config));

  setUp(() {
    now = DateTime.utc(2026, 1, 1, 12);
    events = [];
    store = _FakeStore(events);
    client = _FakeClient(events);
    container = ProviderContainer(
      overrides: [
        oidcCredentialStoreProvider.overrideWithValue(store),
        oidcClientProvider.overrideWithValue(client),
        oidcClockProvider.overrideWithValue(() => now),
      ],
    );
    addTearDown(container.dispose);
  });

  test('valid token is returned without refresh', () async {
    store.tokens = tok('AT-valid');
    expect(await session().accessToken(), 'AT-valid');
    expect(client.calls, isEmpty);
  });

  test('no tokens -> null, signed out', () async {
    expect(await session().accessToken(), isNull);
    expect(state(), isA<OidcSignedOut>());
  });

  test('skew boundary: refresh exactly at skew, not just outside', () async {
    client.handler = (_) async => tok('AT-new', rt: 'RT1');
    store.tokens = tok('AT-old', valid: oidcRefreshSkew + const Duration(seconds: 1));
    expect(await session().accessToken(), 'AT-old');
    expect(client.calls, isEmpty);

    await session().setTokens(tok('AT-old', valid: oidcRefreshSkew));
    expect(await session().accessToken(), 'AT-new');
    expect(client.calls, hasLength(1));
  });

  test('expired token refreshes, persists rotated token, state authenticated', () async {
    store.tokens = tok('AT-old', valid: const Duration(seconds: -10));
    client.handler = (_) async => tok('AT-new', rt: 'RT1');
    expect(await session().accessToken(), 'AT-new');
    expect(client.calls.single.refreshToken, 'RT0');
    expect(store.tokens!.refreshToken, 'RT1');
    expect(state(), isA<OidcAuthenticated>());
    expect(client.discoverCalls, 1);
    await session().accessToken(forceRefresh: true);
    expect(client.discoverCalls, 1, reason: 'metadata cached');
  });

  test('10 concurrent callers share exactly one refresh; rotated token is persisted before callers resume', () {
    fakeAsync((async) {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;

      final results = <String?>[];
      for (var i = 0; i < 10; i++) {
        session().accessToken().then((v) {
          events.add('resume');
          results.add(v);
        });
      }
      async.flushMicrotasks();
      expect(client.calls, hasLength(1));

      gate.complete(tok('AT-new', rt: 'RT1'));
      async.flushMicrotasks();
      async.elapse(Duration.zero); // the fake store's write completes on a zero-delay timer
      async.flushMicrotasks();
      expect(results, List.filled(10, 'AT-new'));
      expect(client.calls, hasLength(1));
      expect(events.indexOf('write'), lessThan(events.indexOf('resume')));
      expect(events.where((e) => e == 'write'), hasLength(1));
    });
  });

  test('a late caller after a finished refresh does not refresh again with a revoked token', () async {
    store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
    client.handler = (_) async => tok('AT-new', rt: 'RT1');
    final a = session().accessToken();
    final b = session().accessToken();
    await Future.wait([a, b]);
    expect(await session().accessToken(), 'AT-new');
    expect(client.calls, hasLength(1));
  });

  test('forceRefresh with stale token that already differs returns current without refresh', () async {
    store.tokens = tok('AT-current');
    expect(await session().accessToken(forceRefresh: true, staleToken: 'AT-stale'), 'AT-current');
    expect(client.calls, isEmpty);
  });

  test('forceRefresh with matching stale token refreshes', () async {
    store.tokens = tok('AT-current');
    client.handler = (_) async => tok('AT-new', rt: 'RT1');
    expect(await session().accessToken(forceRefresh: true, staleToken: 'AT-current'), 'AT-new');
    expect(client.calls, hasLength(1));
  });

  test('invalid_grant clears tokens, signInRequired, returns null', () async {
    store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
    client.handler = (_) async => throw const OidcInvalidGrantException();
    expect(await session().accessToken(), isNull);
    expect(store.tokens, isNull);
    expect(state(), isA<OidcSignInRequired>());
    expect((state() as OidcSignInRequired).reason, OidcSignInReason.refreshTokenRejected);
  });

  test('network error keeps tokens, propagates, state unchanged', () async {
    store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
    await session().setTokens(store.tokens!);
    final before = state();
    client.handler = (_) async => throw const OidcNetworkException('down');
    await expectLater(session().accessToken(), throwsA(isA<OidcNetworkException>()));
    expect(store.tokens!.accessToken, 'AT-old');
    expect(state(), before);
    // a later call can try again
    client.handler = (_) async => tok('AT-new', rt: 'RT1');
    expect(await session().accessToken(), 'AT-new');
  });

  test('expired without refresh token -> signInRequired', () async {
    store.tokens = tok('AT-old', rt: null, valid: const Duration(seconds: -1));
    expect(await session().accessToken(), isNull);
    expect((state() as OidcSignInRequired).reason, OidcSignInReason.noRefreshToken);
    expect(client.calls, isEmpty);
  });

  test('client secret is passed through when present, absent otherwise', () async {
    client.handler = (_) async => tok('AT-new', rt: 'RT1');
    store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
    await session().accessToken();
    expect(client.calls.last.clientSecret, isNull);

    store.secret = 'CS-secret';
    await session().setTokens(tok('AT-old', valid: const Duration(seconds: -1)));
    await session().accessToken();
    expect(client.calls.last.clientSecret, 'CS-secret');
  });

  test('setTokens persists and authenticates; signOut clears tokens but keeps the secret', () async {
    store.secret = 'CS-secret';
    await session().setTokens(tok('AT-1'));
    expect(store.tokens!.accessToken, 'AT-1');
    expect((state() as OidcAuthenticated).expiresAt, now.add(const Duration(minutes: 5)));

    await session().signOut();
    expect(store.tokens, isNull);
    expect(store.secret, 'CS-secret');
    expect(state(), isA<OidcSignedOut>());
  });

  group('config identity / races / cache', () {
    test('refresh in flight + setTokens: the new tokens survive a successful stale refresh', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;
      final pending = session().accessToken();
      await Future<void>.delayed(Duration.zero);
      expect(client.calls, hasLength(1));

      await session().setTokens(tok('AT-user', rt: 'RT-user'));
      gate.complete(tok('AT-stale-refresh', rt: 'RT-stale'));

      expect(await pending, 'AT-user');
      expect(store.tokens!.accessToken, 'AT-user');
      expect(store.tokens!.refreshToken, 'RT-user');
      expect((state() as OidcAuthenticated).expiresAt, now.add(const Duration(minutes: 5)));
      expect(await session().accessToken(), 'AT-user');
    });

    test('refresh in flight + setTokens: a stale invalid_grant does not clear the new tokens', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;
      final pending = session().accessToken();
      await Future<void>.delayed(Duration.zero);

      await session().setTokens(tok('AT-user', rt: 'RT-user'));
      gate.completeError(const OidcInvalidGrantException());

      expect(await pending, 'AT-user');
      expect(store.tokens!.accessToken, 'AT-user');
      expect(state(), isA<OidcAuthenticated>());
      expect(events, isNot(contains('clear')));
    });

    test('refresh in flight + signOut: nothing is resurrected and the result is null', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;
      final pending = session().accessToken();
      await Future<void>.delayed(Duration.zero);

      await session().signOut();
      gate.complete(tok('AT-stale-refresh', rt: 'RT-stale'));

      expect(await pending, isNull);
      expect(store.tokens, isNull);
      expect(state(), isA<OidcSignedOut>());
    });

    test('refresh in flight + cleanup (provider invalidated): no resurrection in the store, no state write', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;
      final pending = session().accessToken();
      await Future<void>.delayed(Duration.zero);

      store.tokens = null; // what clearAll does
      events.clear();
      container.invalidate(oidcSessionProvider(uuid, config));
      gate.complete(tok('AT-stale-refresh', rt: 'RT-stale'));

      expect(await pending, isNull);
      expect(store.tokens, isNull);
      expect(events, isNot(contains('write')));
    });

    test('refresh in flight + cleanup: a stale invalid_grant does not touch the store either', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;
      final pending = session().accessToken();
      await Future<void>.delayed(Duration.zero);

      store.tokens = null; // what clearAll does
      events.clear();
      container.invalidate(oidcSessionProvider(uuid, config));
      gate.completeError(const OidcInvalidGrantException());

      expect(await pending, isNull);
      expect(events, isNot(contains('clear')));
    });

    test('refresh superseded WHILE its write is in flight: no state write, the newer tokens are returned', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      final gate = Completer<OidcTokens>();
      client.handler = (_) => gate.future;
      final pending = session().accessToken();
      await Future<void>.delayed(Duration.zero);

      final hold = Completer<void>();
      store.holdNextWrite = hold;
      gate.complete(tok('AT-stale-refresh', rt: 'RT-stale', valid: const Duration(minutes: 10)));
      await Future<void>.delayed(Duration.zero); // the refresh is now inside writeTokens
      expect(store.holdNextWrite, isNull);

      await session().setTokens(tok('AT-user', rt: 'RT-user', valid: const Duration(minutes: 20)));
      hold.complete();

      expect(await pending, 'AT-user');
      expect(store.tokens!.accessToken, 'AT-user');
      expect((state() as OidcAuthenticated).expiresAt, now.add(const Duration(minutes: 20)));
    });

    test('a signOut landing anywhere around the start of a refresh means the refresh endpoint is never called afterwards', () async {
      for (var hops = 0; hops < 12; hops++) {
        final c = ProviderContainer(
          overrides: [
            oidcCredentialStoreProvider.overrideWithValue(store),
            oidcClientProvider.overrideWithValue(client),
            oidcClockProvider.overrideWithValue(() => now),
          ],
        );
        addTearDown(c.dispose);
        final s = c.read(oidcSessionProvider(uuid, config).notifier);
        store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
        client.calls.clear();
        var signedOut = false;
        var violated = false;
        client.handler = (_) async {
          if (signedOut) violated = true;
          return tok('AT-new', rt: 'RT1');
        };
        // Prime the cache so the refresh's own re-read is a cache hit (a single microtask hop).
        await s.accessToken(forceRefresh: false); // refreshes once, fine
        store.tokens = null;
        await s.setTokens(tok('AT-old2', valid: const Duration(seconds: -1)));
        client.calls.clear();

        final f = s.accessToken();
        void fire(int n) {
          if (n == 0) {
            signedOut = true;
            unawaited(s.signOut());
          } else {
            scheduleMicrotask(() => fire(n - 1));
          }
        }

        fire(hops);
        await f;
        await Future<void>.delayed(const Duration(milliseconds: 5)); // let the unawaited write complete
        expect(violated, isFalse, reason: 'hops=$hops');
        expect(store.tokens, isNull, reason: 'hops=$hops');
      }
    });

    test('a setTokens landing anywhere around the start of a refresh of a refresh-token-less record never loses the new tokens', () async {
      for (var hops = 0; hops < 12; hops++) {
        final c = ProviderContainer(
          overrides: [
            oidcCredentialStoreProvider.overrideWithValue(store),
            oidcClientProvider.overrideWithValue(client),
            oidcClockProvider.overrideWithValue(() => now),
          ],
        );
        addTearDown(c.dispose);
        final s = c.read(oidcSessionProvider(uuid, config).notifier);
        await s.setTokens(tok('AT-expired', rt: null, valid: const Duration(seconds: -1)));

        final f = s.accessToken();
        void fire(int n) {
          if (n == 0) {
            unawaited(s.setTokens(tok('AT-user', rt: 'RT-user')));
          } else {
            scheduleMicrotask(() => fire(n - 1));
          }
        }

        fire(hops);
        await f;
        await Future<void>.delayed(const Duration(milliseconds: 5)); // let the unawaited write complete
        expect(store.tokens?.accessToken, 'AT-user', reason: 'hops=$hops');
        expect(c.read(oidcSessionProvider(uuid, config)), isA<OidcAuthenticated>(), reason: 'hops=$hops');
      }
    });

    test('accessToken reads secure storage once, not on every call; setTokens/signOut update the cache', () async {
      store.tokens = tok('AT-1');
      expect(await session().accessToken(), 'AT-1');
      final afterFirst = store.reads;
      for (var i = 0; i < 5; i++) {
        expect(await session().accessToken(), 'AT-1');
      }
      expect(store.reads, afterFirst);

      await session().setTokens(tok('AT-2'));
      expect(await session().accessToken(), 'AT-2');
      await session().signOut();
      expect(await session().accessToken(), isNull);
    });

    test('a refreshed token replaces the cached one', () async {
      store.tokens = tok('AT-old', valid: const Duration(seconds: -1));
      client.handler = (_) async => tok('AT-new', rt: 'RT1');
      expect(await session().accessToken(), 'AT-new');
      final reads = store.reads;
      expect(await session().accessToken(), 'AT-new');
      expect(store.reads, reads);
    });

    test('effective skew is min(60 s, lifetime / 2) using the lifetime at issue; legacy records keep 60 s', () async {
      client.handler = (_) async => tok('AT-new', rt: 'RT1');
      // 60 s lifetime -> 30 s skew; 40 s left is still fine.
      await session().setTokens(
        OidcTokens(accessToken: 'AT-short', refreshToken: 'RT0', issuedAt: now, expiresAt: now.add(const Duration(seconds: 60))),
      );
      now = now.add(const Duration(seconds: 20));
      expect(await session().accessToken(), 'AT-short');
      // 25 s left < 30 s skew -> refresh.
      now = now.add(const Duration(seconds: 15));
      expect(await session().accessToken(), 'AT-new');

      // Legacy record (no issuedAt), 40 s left -> 60 s skew applies -> refresh.
      client.calls.clear();
      await session().setTokens(OidcTokens(accessToken: 'AT-legacy', refreshToken: 'RT0', expiresAt: now.add(const Duration(seconds: 40))));
      expect(await session().accessToken(), 'AT-new');
      expect(client.calls, hasLength(1));
    });

    test('a storage READ error surfaces as OidcStorageException, never sign-in required', () async {
      store.readError = const OidcStorageException('PlatformException');
      await expectLater(session().accessToken(), throwsA(isA<OidcStorageException>()));
      expect(state(), isNot(isA<OidcSignInRequired>()));
      store.readError = null;
      store.tokens = tok('AT-1');
      expect(await session().accessToken(), 'AT-1');
    });
  });

  test('state and toString never contain token strings', () async {
    store.tokens = tok('AT-TOPSECRET', rt: 'RT-TOPSECRET', valid: const Duration(seconds: -1));
    client.handler = (_) async => tok('AT-NEW-TOPSECRET', rt: 'RT-NEW-TOPSECRET');
    await session().accessToken();
    final strings = [
      state().toString(),
      const OidcSignedOut().toString(),
      const OidcSignInRequired(OidcSignInReason.noRefreshToken).toString(),
      OidcAuthenticated(now).toString(),
    ];
    for (final s in strings) {
      expect(s, isNot(contains('TOPSECRET')));
    }
  });
}
