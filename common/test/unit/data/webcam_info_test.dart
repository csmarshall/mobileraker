/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/enums/webcam_service_type.dart';
import 'package:common/data/model/moonraker_db/webcam_info.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('WebcamInfo service parsing', () {
    Map<String, dynamic> json(String service) => {
      'name': 'gui',
      'service': service,
      'stream_url': '/screen/',
      'snapshot_url': '/screen/snapshot',
    };

    test('iframe is parsed as WebcamServiceType.iframe', () {
      final cam = WebcamInfo.fromJson(json('iframe'));
      expect(cam.service, WebcamServiceType.iframe);
      expect(cam.streamUrl, Uri.parse('/screen/'));
      expect(cam.service.supported, isTrue);
      expect(cam.service.forSupporters, isFalse);
      expect(cam.service.companionSupported, isFalse);
    });

    test('unknown services still map to unknown', () {
      expect(WebcamInfo.fromJson(json('something-else')).service, WebcamServiceType.unknown);
    });

    test('iframe is offered in the service selection', () {
      expect(WebcamServiceType.renderedValues(), contains(WebcamServiceType.iframe));
    });
  });
}
