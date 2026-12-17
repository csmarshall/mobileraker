import 'dart:async';
import 'dart:typed_data';
import 'dart:ui';

import 'package:common/data/enums/webcam_service_type.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobileraker/ui/components/webcam/u1_screen_logic.dart';

Uint8List fakePng(int w, int h) {
  final b = ByteData(32);
  final bytes = b.buffer.asUint8List();
  bytes.setAll(0, [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  b.setUint32(16, w);
  b.setUint32(20, h);
  return bytes;
}

class FakeAdapter implements HttpClientAdapter {
  FakeAdapter(this.handler);
  final Future<ResponseBody> Function(RequestOptions o) handler;
  final requests = <RequestOptions>[];
  int inFlight = 0;
  int maxInFlight = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? s, Future<void>? c) async {
    requests.add(o);
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      return await handler(o);
    } finally {
      inFlight--;
    }
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody png(String etag) => ResponseBody.fromBytes(fakePng(480, 320), 200, headers: {
      'etag': [etag],
    });

Future<void> until(bool Function() cond) async {
  for (var i = 0; i < 200 && !cond(); i++) {
    await Future.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  group('isU1ScreenWebcamUrls', () {
    final snap = Uri.parse('/screen/snapshot');
    test('matches /screen/ and /screen', () {
      expect(isU1ScreenWebcamUrls(WebcamServiceType.iframe, Uri.parse('/screen/'), snap), isTrue);
      expect(isU1ScreenWebcamUrls(WebcamServiceType.iframe, Uri.parse('/screen'), snap), isTrue);
      expect(isU1ScreenWebcamUrls(WebcamServiceType.iframe, Uri.parse('http://h:80/x/screen/'), snap), isTrue);
    });
    test('rejects others', () {
      expect(isU1ScreenWebcamUrls(WebcamServiceType.iframe, Uri.parse('/screen/'), Uri()), isFalse);
      expect(isU1ScreenWebcamUrls(WebcamServiceType.iframe, Uri.parse('/webcam/'), snap), isFalse);
      expect(isU1ScreenWebcamUrls(WebcamServiceType.iframe, Uri.parse('/screens/'), snap), isFalse);
      expect(isU1ScreenWebcamUrls(WebcamServiceType.mjpegStreamer, Uri.parse('/screen/'), snap), isFalse);
    });
  });

  group('mapToImagePixel', () {
    const image = Size(480, 320);
    test('exact fit scales', () {
      expect(mapToImagePixel(const Offset(240, 160), const Size(960, 640), image), const Offset(120, 80));
    });
    test('horizontal letterbox (box wider)', () {
      // box 800x320 -> image 480 wide centered, bars of 160
      expect(mapToImagePixel(const Offset(160, 0), const Size(800, 320), image), const Offset(0, 0));
      expect(mapToImagePixel(const Offset(159, 10), const Size(800, 320), image), isNull);
      expect(mapToImagePixel(const Offset(640, 10), const Size(800, 320), image), isNull);
      expect(mapToImagePixel(const Offset(400, 160), const Size(800, 320), image), const Offset(240, 160));
    });
    test('vertical letterbox (box taller)', () {
      // box 480x520 -> image 320 tall centered, bars of 100
      expect(mapToImagePixel(const Offset(10, 99), const Size(480, 520), image), isNull);
      expect(mapToImagePixel(const Offset(10, 100), const Size(480, 520), image), const Offset(10, 0));
      expect(mapToImagePixel(const Offset(10, 420), const Size(480, 520), image), isNull);
    });
    test('outside / degenerate', () {
      expect(mapToImagePixel(const Offset(-1, 5), const Size(480, 320), image), isNull);
      expect(mapToImagePixel(const Offset(5, 320), const Size(480, 320), image), isNull);
      expect(mapToImagePixel(const Offset(5, 5), Size.zero, image), isNull);
    });
  });

  test('pngSize', () {
    expect(pngSize(fakePng(480, 320)), const Size(480, 320));
    expect(pngSize(Uint8List(40)), isNull);
  });

  group('U1SnapshotPoller', () {
    final uri = Uri.parse('http://printer/screen/snapshot');
    const fast = Duration(milliseconds: 2);

    test('sequential, sends ETag, 304 keeps frame', () async {
      final adapter = FakeAdapter((o) async {
        await Future.delayed(const Duration(milliseconds: 5));
        if (o.headers['If-None-Match'] == '"a"') return ResponseBody.fromString('', 304);
        return png('"a"');
      });
      final dio = Dio()..httpClientAdapter = adapter;
      final frames = <U1Frame>[];
      final poller = U1SnapshotPoller(dio: dio, uri: uri, interval: fast, onFrame: frames.add, onError: (_, _) {});
      poller.start();
      await until(() => adapter.requests.length >= 4);
      poller.stop();
      expect(adapter.maxInFlight, 1);
      expect(adapter.requests.first.headers['If-None-Match'], isNull);
      expect(adapter.requests[1].headers['If-None-Match'], '"a"');
      expect(frames.length, 1);
      expect(frames.single.size, const Size(480, 320));
    });

    test('stop halts requests', () async {
      final adapter = FakeAdapter((o) async => png('"a"'));
      final poller = U1SnapshotPoller(
          dio: Dio()..httpClientAdapter = adapter, uri: uri, interval: fast, onFrame: (_) {}, onError: (_, _) {});
      poller.start();
      await until(() => adapter.requests.length >= 2);
      poller.stop();
      await Future.delayed(const Duration(milliseconds: 20));
      final n = adapter.requests.length;
      await Future.delayed(const Duration(milliseconds: 50));
      expect(adapter.requests.length, n);
    });

    test('reports consecutive failures and recovers', () async {
      var fail = true;
      final adapter = FakeAdapter((o) async => fail ? ResponseBody.fromString('', 401) : png('"b"'));
      final counts = <int>[];
      var ok = 0;
      final poller = U1SnapshotPoller(
        dio: Dio()..httpClientAdapter = adapter,
        uri: uri,
        interval: fast,
        onFrame: (_) {},
        onOk: () => ok++,
        onError: (_, n) => counts.add(n),
      );
      poller.start();
      await until(() => counts.length >= 3);
      expect(counts.take(3), [1, 2, 3]);
      fail = false;
      await until(() => ok > 0);
      poller.stop();
      expect(ok, greaterThan(0));
    });
  });

  group('U1TouchSender', () {
    final uri = Uri.parse('http://printer/screen/touch');

    test('down/up always sent, moves coalesced, order preserved', () async {
      final gate = Completer<void>();
      final adapter = FakeAdapter((o) async {
        if (o.uri.queryParameters['a'] == 'down') await gate.future;
        return ResponseBody.fromString('', 200);
      });
      final s = U1TouchSender(dio: Dio()..httpClientAdapter = adapter, uri: uri, moveInterval: const Duration(milliseconds: 5));
      s.send(U1TouchAction.down, 1, 1);
      for (var i = 2; i <= 10; i++) {
        s.send(U1TouchAction.move, i, i);
      }
      s.send(U1TouchAction.up, 10, 10);
      gate.complete();
      await until(() => adapter.requests.length >= 3);
      await Future.delayed(const Duration(milliseconds: 30));
      final seq = adapter.requests.map((r) => '${r.uri.queryParameters['a']}:${r.uri.queryParameters['x']}').toList();
      expect(seq, ['down:1', 'move:10', 'up:10']);
      expect(adapter.maxInFlight, 1);
    });

    test('moves are spaced by the interval', () async {
      final times = <DateTime>[];
      final adapter = FakeAdapter((o) async {
        if (o.uri.queryParameters['a'] == 'move') times.add(DateTime.now());
        return ResponseBody.fromString('', 200);
      });
      final s = U1TouchSender(dio: Dio()..httpClientAdapter = adapter, uri: uri, moveInterval: const Duration(milliseconds: 40));
      s.send(U1TouchAction.move, 1, 1);
      await Future.delayed(const Duration(milliseconds: 5));
      s.send(U1TouchAction.move, 2, 2);
      await until(() => times.length >= 2);
      expect(times[1].difference(times[0]).inMilliseconds, greaterThanOrEqualTo(30));
    });
  });
}
