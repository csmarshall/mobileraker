/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/network/json_rpc_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobileraker/ui/components/webcam/webcam_iframe.dart';
import 'package:test_support/test_support.dart';

// The WebView itself needs a platform implementation, so only the URL/aspect logic is tested here.
void main() {
  setUpWidgetTests();

  final machine = Fixtures.machine();

  group('buildIframeWebcamUri', () {
    test('relative url resolves against the machine uri for local connections', () {
      final uri = buildIframeWebcamUri(machine, ClientType.local, Uri.parse('/screen/'));
      expect(uri.path, '/screen/');
      expect(uri.host, machine.httpUri.host);
    });

    test('absolute url is used as-is for local connections', () {
      final abs = Uri.parse('http://other.local:8080/gui/');
      expect(buildIframeWebcamUri(machine, ClientType.local, abs), abs);
    });
  });

  group('parseIframeAspectRatio', () {
    test('parses w:h', () => expect(parseIframeAspectRatio('16:9'), closeTo(16 / 9, 1e-9)));
    test('falls back to 4:3', () {
      expect(parseIframeAspectRatio(''), closeTo(4 / 3, 1e-9));
      expect(parseIframeAspectRatio('a:b'), closeTo(4 / 3, 1e-9));
      expect(parseIframeAspectRatio('0:3'), closeTo(4 / 3, 1e-9));
    });
  });
}
