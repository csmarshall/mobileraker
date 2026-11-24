/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:io';

import 'package:common/data/adapters/uri_adapter.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

/// Writes RemoteInterface exactly like the adapter did before HiveField 4 existed.
class _LegacyRemoteInterfaceAdapter extends TypeAdapter<RemoteInterface> {
  @override
  final typeId = 2;

  @override
  RemoteInterface read(BinaryReader reader) => throw UnimplementedError();

  @override
  void write(BinaryWriter writer, RemoteInterface obj) {
    writer
      ..writeByte(4)
      ..writeByte(0)
      ..write(obj.remoteUri)
      ..writeByte(1)
      ..write(obj.httpHeaders)
      ..writeByte(2)
      ..write(obj.timeout)
      ..writeByte(3)
      ..write(obj.lastModified);
  }
}

void main() {
  OidcConfig make({
    String issuer = 'https://auth.example.com/realm',
    String clientId = 'mobileraker',
    List<String>? scopes,
    bool hasClientSecret = false,
  }) => OidcConfig.create(
    issuer: Uri.parse(issuer),
    clientId: clientId,
    scopes: scopes,
    hasClientSecret: hasClientSecret,
  );

  group('OidcConfig', () {
    test('issuer is normalised to end with a slash', () {
      expect(make(issuer: 'https://auth.example.com/realm').issuer.toString(), 'https://auth.example.com/realm/');
      expect(make(issuer: 'https://auth.example.com/realm/').issuer.toString(), 'https://auth.example.com/realm/');
      expect(make(issuer: 'https://auth.example.com').issuer.toString(), 'https://auth.example.com/');
    });

    test('default scopes', () {
      expect(make().scopes, ['openid', 'profile', 'offline_access']);
      expect(make().hasClientSecret, isFalse);
    });

    test('openid is always present and scopes are de-duplicated in order', () {
      expect(make(scopes: ['email']).scopes, ['openid', 'email']);
      expect(make(scopes: ['email', 'openid', 'email', 'profile']).scopes, ['email', 'openid', 'profile']);
      expect(make(scopes: []).scopes, ['openid']);
    });

    test('discoveryUri', () {
      expect(
        make(issuer: 'https://auth.example.com/realm').discoveryUri.toString(),
        'https://auth.example.com/realm/.well-known/openid-configuration',
      );
    });

    test('allows http only for loopback hosts', () {
      expect(() => make(issuer: 'http://localhost:8080/'), returnsNormally);
      expect(() => make(issuer: 'http://127.0.0.1:8080/'), returnsNormally);
      expect(() => make(issuer: 'http://auth.example.com/'), throwsFormatException);
      expect(() => make(issuer: 'ftp://auth.example.com/'), throwsFormatException);
    });

    test('rejects issuer with query or fragment', () {
      expect(() => make(issuer: 'https://auth.example.com/?a=b'), throwsFormatException);
      expect(() => make(issuer: 'https://auth.example.com/#frag'), throwsFormatException);
    });

    test('rejects issuer without host', () {
      expect(() => make(issuer: 'https:///path'), throwsFormatException);
    });

    test('rejects empty clientId', () {
      expect(() => make(clientId: ''), throwsFormatException);
      expect(() => make(clientId: '   '), throwsFormatException);
    });

    test('JSON round trip', () {
      final c = make(scopes: ['email'], hasClientSecret: true);
      final json = c.toJson();
      expect(json.containsKey('clientSecret'), isFalse);
      expect(OidcConfig.fromJson(json), c);
    });

    test('fromJson normalises and validates', () {
      final c = OidcConfig.fromJson({'issuer': 'https://a.example.com', 'clientId': 'x', 'scopes': <dynamic>['email']});
      expect(c.issuer.toString(), 'https://a.example.com/');
      expect(c.scopes, ['openid', 'email']);
      expect(() => OidcConfig.fromJson({'issuer': 'http://a.example.com', 'clientId': 'x'}), throwsFormatException);
    });

    test('toString is short and has no secret', () {
      expect(make().toString(), isNot(contains('\n')));
    });
  });

  group('RemoteInterface oidc Hive persistence', () {
    late Directory dir;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('oidc_hive_test');
      Hive.init(dir.path);
      Hive.registerAdapter(UriAdapter());
    });

    tearDown(() async {
      await Hive.close();
      Hive.resetAdapters();
      await dir.delete(recursive: true);
    });

    final base = RemoteInterface(remoteUri: Uri.parse('https://remote.example.com'));

    test('defaults to null oidc', () {
      expect(base.oidc, isNull);
    });

    test('round trips with oidc', () async {
      Hive.registerAdapter(RemoteInterfaceAdapter());
      final withOidc = base.copyWith(oidcJson: make(hasClientSecret: true).toJson());
      var box = await Hive.openBox<RemoteInterface>('b');
      await box.put('k', withOidc);
      await box.close();
      box = await Hive.openBox<RemoteInterface>('b');
      final read = box.get('k')!;
      expect(read.oidc, make(hasClientSecret: true));
      expect(read, withOidc);
    });

    test('round trips without oidc', () async {
      Hive.registerAdapter(RemoteInterfaceAdapter());
      var box = await Hive.openBox<RemoteInterface>('b');
      await box.put('k', base);
      await box.close();
      box = await Hive.openBox<RemoteInterface>('b');
      expect(box.get('k')!.oidc, isNull);
    });

    test('record written without field 4 reads back with oidc null', () async {
      Hive.registerAdapter(_LegacyRemoteInterfaceAdapter());
      var box = await Hive.openBox<RemoteInterface>('b');
      await box.put('k', base);
      await box.close();
      Hive.resetAdapters();
      Hive.registerAdapter(UriAdapter());
      Hive.registerAdapter(RemoteInterfaceAdapter());
      box = await Hive.openBox<RemoteInterface>('b');
      final read = box.get('k')!;
      expect(read.remoteUri, base.remoteUri);
      expect(read.oidc, isNull);
    });

    test('corrupt stored oidc JSON degrades to null instead of throwing', () {
      for (final bad in <Map<String, dynamic>>[
        {},
        {'issuer': 'not a uri', 'clientId': 'c'},
        {'issuer': 'http://insecure.example.com/', 'clientId': 'c'},
        {'issuer': 5, 'clientId': 'c'},
        {'issuer': 'https://auth.example.com/', 'clientId': ''},
      ]) {
        final ri = RemoteInterface(remoteUri: Uri.parse('https://r.example.com'), oidcJson: bad);
        expect(() => ri.oidc, returnsNormally, reason: '$bad');
        expect(ri.oidc, isNull, reason: '$bad');
      }
    });
  });
}
