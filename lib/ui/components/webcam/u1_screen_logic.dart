/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:common/data/enums/webcam_service_type.dart';
import 'package:common/data/model/moonraker_db/webcam_info.dart';
import 'package:common/util/logger.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// Whether [info] is the Snapmaker U1 front-panel screen (`iframe` on `/screen/` with a snapshot endpoint).
bool isU1ScreenWebcam(WebcamInfo info) => isU1ScreenWebcamUrls(info.service, info.streamUrl, info.snapshotUrl);

@visibleForTesting
bool isU1ScreenWebcamUrls(WebcamServiceType service, Uri streamUrl, Uri snapshotUrl) {
  if (service != WebcamServiceType.iframe) return false;
  if (snapshotUrl.path.isEmpty && snapshotUrl.host.isEmpty) return false;
  final path = streamUrl.path;
  return path.endsWith('/screen/') || path.endsWith('/screen');
}

int _effectivePort(Uri u) => u.hasPort ? u.port : (u.scheme.toLowerCase() == 'https' ? 443 : 80);

/// True when [a] and [b] share scheme, host and port.
bool isSameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    _effectivePort(a) == _effectivePort(b);

/// The native U1 viewer sends its requests through the machine's authenticated Dio, so it may only talk to the
/// machine's own connection origin. Webcam URLs come from the printer's database; an absolute URL on another
/// host must never receive the app's credentials (it falls back to the WebView, which carries none).
bool u1ViewerTargetsAllowed(Uri? connectionBase, Uri snapshotUri, Uri streamUri) {
  if (connectionBase == null || connectionBase.host.isEmpty) return false;
  return isSameOrigin(connectionBase, snapshotUri) && isSameOrigin(connectionBase, streamUri);
}

/// Maps a local position inside a box showing an image with BoxFit.contain to image pixels.
/// Returns null for points in the letterbox bars or outside the box.
Offset? mapToImagePixel(Offset local, Size box, Size image) {
  if (box.isEmpty || image.isEmpty) return null;
  final scale = math.min(box.width / image.width, box.height / image.height);
  final w = image.width * scale;
  final h = image.height * scale;
  final dx = (box.width - w) / 2;
  final dy = (box.height - h) / 2;
  final x = (local.dx - dx) / scale;
  final y = (local.dy - dy) / scale;
  if (x < 0 || y < 0 || x >= image.width || y >= image.height) return null;
  return Offset(x.floorToDouble(), y.floorToDouble());
}

/// Reads the pixel size from a PNG's IHDR chunk. Null if [bytes] is not a PNG.
Size? pngSize(Uint8List bytes) {
  if (bytes.length < 24) return null;
  const sig = [0x89, 0x50, 0x4E, 0x47];
  for (var i = 0; i < sig.length; i++) {
    if (bytes[i] != sig[i]) return null;
  }
  final d = ByteData.sublistView(bytes);
  final w = d.getUint32(16);
  final h = d.getUint32(20);
  if (w == 0 || h == 0) return null;
  return Size(w.toDouble(), h.toDouble());
}

class U1Frame {
  const U1Frame(this.bytes, this.size);
  final Uint8List bytes;
  final Size? size;
}

/// Polls a snapshot URL sequentially (never two requests in flight) with ETag support.
class U1SnapshotPoller {
  U1SnapshotPoller({
    required this.dio,
    required this.uri,
    required this.onFrame,
    required this.onError,
    this.onOk,
    this.interval = const Duration(milliseconds: 100),
    this.timeout = const Duration(seconds: 1),
  });

  final Dio dio;
  final Uri uri;
  final Duration interval;
  final Duration timeout;
  final void Function(U1Frame frame) onFrame;

  /// Called after each successful request (200 or 304).
  final void Function()? onOk;

  /// Called after each failed request with the running count of consecutive failures.
  final void Function(Object error, int consecutiveFailures) onError;

  String? _etag;
  bool _running = false;
  int _generation = 0;
  int _failures = 0;
  CancelToken? _cancel;

  bool get isRunning => _running;

  void start() {
    if (_running) return;
    _running = true;
    final gen = ++_generation;
    unawaited(_loop(gen));
  }

  void stop() {
    _running = false;
    _generation++;
    _cancel?.cancel('stopped');
    _cancel = null;
  }

  Future<void> _loop(int gen) async {
    while (_running && gen == _generation) {
      final started = DateTime.now();
      final cancel = _cancel = CancelToken();
      try {
        final res = await dio.getUri<List<int>>(
          uri,
          cancelToken: cancel,
          options: Options(
            responseType: ResponseType.bytes,
            headers: {if (_etag != null) 'If-None-Match': _etag},
            sendTimeout: timeout,
            receiveTimeout: timeout,
            validateStatus: (s) => s == 200 || s == 304,
            extra: {'ro_disable_retry': true},
          ),
        );
        if (gen != _generation) return;
        _failures = 0;
        if (res.statusCode == 200 && res.data != null) {
          _etag = res.headers.value('etag');
          final bytes = Uint8List.fromList(res.data!);
          onFrame(U1Frame(bytes, pngSize(bytes)));
        }
        onOk?.call();
      } catch (e) {
        if (gen != _generation) return;
        _failures++;
        onError(e, _failures);
      }
      if (gen != _generation) return;
      final remaining = interval - DateTime.now().difference(started);
      if (remaining > Duration.zero) await Future.delayed(remaining);
    }
  }
}

enum U1TouchAction { down, move, up }

/// Sends touches in order, one request at a time. Moves are throttled and coalesced
/// (only the latest pending move survives); down/up are never dropped.
class U1TouchSender {
  U1TouchSender({
    required this.dio,
    required this.uri,
    this.moveInterval = const Duration(milliseconds: 50),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Dio dio;

  /// The `/screen/touch` endpoint without query.
  final Uri uri;
  final Duration moveInterval;
  final DateTime Function() _now;

  final _queue = <(U1TouchAction, int, int)>[];
  bool _pumping = false;
  DateTime? _lastSend;

  void send(U1TouchAction action, int x, int y) {
    if (action == U1TouchAction.move && _queue.isNotEmpty && _queue.last.$1 == U1TouchAction.move) {
      _queue[_queue.length - 1] = (action, x, y);
    } else {
      _queue.add((action, x, y));
    }
    if (!_pumping) unawaited(_pump());
  }

  Future<void> _pump() async {
    _pumping = true;
    try {
      while (_queue.isNotEmpty) {
        final (action, x, y) = _queue.first;
        if (action == U1TouchAction.move && _lastSend != null) {
          final wait = moveInterval - _now().difference(_lastSend!);
          if (wait > Duration.zero) {
            await Future.delayed(wait);
            continue; // re-evaluate: a newer move or an up may have been queued meanwhile
          }
        }
        _queue.removeAt(0);
        _lastSend = _now();
        try {
          await dio.postUri<void>(
            uri.replace(queryParameters: {'a': action.name, 'x': '$x', 'y': '$y'}),
            options: Options(
              sendTimeout: const Duration(seconds: 1),
              receiveTimeout: const Duration(seconds: 1),
              validateStatus: (s) => s != null && s < 500,
              extra: {'ro_disable_retry': true},
            ),
          );
        } catch (e) {
          // Never log the URL/query: it carries touch coordinates.
          talker.debug('[U1Screen] touch ${action.name} failed: ${e.runtimeType}');
        }
      }
    } finally {
      _pumping = false;
    }
  }
}
