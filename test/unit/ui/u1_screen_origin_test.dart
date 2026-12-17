/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:flutter_test/flutter_test.dart';
import 'package:mobileraker/ui/components/webcam/u1_screen_logic.dart';

void main() {
  final base = Uri.parse('https://d.k.wozi.com');

  group('isSameOrigin', () {
    test('default ports are normalised', () {
      expect(isSameOrigin(Uri.parse('https://h.example'), Uri.parse('https://h.example:443/x')), isTrue);
      expect(isSameOrigin(Uri.parse('http://h.example'), Uri.parse('http://h.example:80/x')), isTrue);
    });
    test('host case is ignored', () => expect(isSameOrigin(Uri.parse('https://H.Example'), Uri.parse('https://h.example/x')), isTrue));
    test('scheme, host or port differences are different origins', () {
      expect(isSameOrigin(Uri.parse('https://h.example'), Uri.parse('http://h.example/x')), isFalse);
      expect(isSameOrigin(Uri.parse('https://h.example'), Uri.parse('https://evil.example/x')), isFalse);
      expect(isSameOrigin(Uri.parse('https://h.example'), Uri.parse('https://h.example:8443/x')), isFalse);
    });
  });

  group('u1ViewerTargetsAllowed', () {
    test('both URLs on the connection origin -> allowed', () {
      expect(
        u1ViewerTargetsAllowed(base, Uri.parse('https://d.k.wozi.com/screen/snapshot'), Uri.parse('https://d.k.wozi.com/screen/')),
        isTrue,
      );
    });
    test('snapshot on a foreign host -> refused (credentials must not leave the origin)', () {
      expect(
        u1ViewerTargetsAllowed(base, Uri.parse('https://evil.example/screen/snapshot'), Uri.parse('https://d.k.wozi.com/screen/')),
        isFalse,
      );
    });
    test('stream (touch target) on a foreign host -> refused', () {
      expect(
        u1ViewerTargetsAllowed(base, Uri.parse('https://d.k.wozi.com/screen/snapshot'), Uri.parse('https://evil.example/screen/')),
        isFalse,
      );
    });
    test('downgrade to http on the same host -> refused', () {
      expect(
        u1ViewerTargetsAllowed(base, Uri.parse('http://d.k.wozi.com/screen/snapshot'), Uri.parse('https://d.k.wozi.com/screen/')),
        isFalse,
      );
    });
    test('no connection base (e.g. obico) -> refused', () {
      expect(
        u1ViewerTargetsAllowed(null, Uri.parse('https://d.k.wozi.com/screen/snapshot'), Uri.parse('https://d.k.wozi.com/screen/')),
        isFalse,
      );
    });
  });
}
