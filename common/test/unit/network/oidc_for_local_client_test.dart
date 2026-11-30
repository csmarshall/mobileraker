/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/data/model/hive/remote_interface.dart';
import 'package:common/network/dio_provider.dart';
import 'package:flutter_test/flutter_test.dart';

Machine _m(String http, String? remote) => Machine(
  uuid: 'u',
  name: 'n',
  httpUri: Uri.parse(http),
  remoteInterface: remote == null
      ? null
      : RemoteInterface(
          remoteUri: Uri.parse(remote),
          oidcJson: OidcConfig.create(issuer: Uri.parse('https://auth.example.com/'), clientId: 'c').toJson(),
        ),
);

void main() {
  test('same origin -> local client uses the OIDC config', () {
    expect(oidcForLocalClient(_m('https://p.example.com/', 'https://p.example.com/')), isNotNull);
    expect(oidcForLocalClient(_m('https://p.example.com:443/x', 'https://p.example.com/')), isNotNull);
  });

  test('different host, port or scheme -> no token for the local address', () {
    expect(oidcForLocalClient(_m('http://192.168.1.5/', 'https://p.example.com/')), isNull);
    expect(oidcForLocalClient(_m('https://p.example.com:8443/', 'https://p.example.com/')), isNull);
    expect(oidcForLocalClient(_m('http://p.example.com/', 'https://p.example.com/')), isNull);
  });

  test('no remote interface or no OIDC -> null', () {
    expect(oidcForLocalClient(_m('https://p.example.com/', null)), isNull);
    expect(oidcForLocalClient(null), isNull);
  });
}
