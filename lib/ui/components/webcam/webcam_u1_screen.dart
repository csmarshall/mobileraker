/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/moonraker_db/webcam_info.dart';
import 'package:common/network/dio_provider.dart';
import 'package:common/network/jrpc_client_provider.dart';
import 'package:common/service/misc_providers.dart';
import 'package:common/ui/components/webcam_status_view.dart';
import 'package:common/util/extensions/uri_extension.dart';
import 'package:dio/dio.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:mobileraker/ui/components/webcam/u1_screen_logic.dart';
import 'package:mobileraker/ui/components/webcam/webcam_iframe.dart';

const _kMaxFailuresBeforeError = 3;

/// Picks the native U1 viewer only when its snapshot and touch URLs stay on the machine's own connection origin;
/// otherwise renders the plain WebView, so printer-supplied URLs can never receive the app's credentials.
class WebcamU1ScreenGate extends ConsumerWidget {
  const WebcamU1ScreenGate({
    super.key,
    required this.webcamInfo,
    required this.machine,
    this.stackContent = const [],
    this.statusStyle = WebcamStatusStyle.compact,
  });

  final WebcamInfo webcamInfo;
  final Machine machine;
  final List<Widget> stackContent;
  final WebcamStatusStyle statusStyle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final clientType = ref.watch(jrpcClientTypeProvider(machine.uuid));
    final allowed = u1ViewerTargetsAllowed(
      connectionBaseUri(machine, clientType),
      buildIframeWebcamUri(machine, clientType, webcamInfo.snapshotUrl),
      buildIframeWebcamUri(machine, clientType, webcamInfo.streamUrl),
    );
    if (allowed) {
      return WebcamU1Screen(
          machine: machine, webcamInfo: webcamInfo, stackContent: stackContent, statusStyle: statusStyle);
    }
    return WebcamIframe(machine: machine, webcamInfo: webcamInfo, stackContent: stackContent, statusStyle: statusStyle);
  }
}

/// Native, interactive viewer for the Snapmaker U1 front-panel screen. Uses the machine's Dio so any
/// auth the connection carries applies (a WebView has its own cookie jar and would ask for a second login).
class WebcamU1Screen extends HookConsumerWidget {
  const WebcamU1Screen({
    super.key,
    required this.webcamInfo,
    required this.machine,
    this.stackContent = const [],
    this.statusStyle = WebcamStatusStyle.compact,
  });

  final WebcamInfo webcamInfo;
  final Machine machine;
  final List<Widget> stackContent;
  final WebcamStatusStyle statusStyle;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final clientType = ref.watch(jrpcClientTypeProvider(machine.uuid));
    final dio = ref.watch(dioClientProvider(machine.uuid));
    final snapshotUri = buildIframeWebcamUri(machine, clientType, webcamInfo.snapshotUrl);
    final streamUri = buildIframeWebcamUri(machine, clientType, webcamInfo.streamUrl);
    final touchUri = streamUri.resolve('touch');

    final frame = useState<U1Frame?>(null);
    final error = useState<Object?>(null);
    final retryNonce = useState(0);
    final visible = useState(true);
    final tickerEnabled = TickerMode.valuesOf(context).enabled;

    ref.listen(appLifecycleProvider, (_, s) => visible.value = s == AppLifecycleState.resumed);

    final poller = useMemoized(
      () => U1SnapshotPoller(
        dio: dio,
        uri: snapshotUri,
        onFrame: (f) {
          frame.value = f;
        },
        onOk: () => error.value = null,
        onError: (e, n) {
          if (n >= _kMaxFailuresBeforeError) error.value = e;
        },
      ),
      [dio, snapshotUri.toString(), retryNonce.value],
    );
    final touch = useMemoized(() => U1TouchSender(dio: dio, uri: touchUri), [dio, touchUri.toString()]);

    useEffect(() {
      if (visible.value && tickerEnabled) poller.start();
      return poller.stop;
    }, [poller, visible.value, tickerEnabled]);

    final lastPos = useRef(Offset.zero);
    final active = useRef(false);

    final f = frame.value;
    final Widget child;
    if (error.value != null && f == null) {
      child = WebcamErrorView(
        error: _describe(error.value!),
        details: 'Screen URI: ${snapshotUri.obfuscate()}',
        onRetry: () {
          error.value = null;
          retryNonce.value++;
        },
        style: statusStyle,
      );
    } else if (f == null) {
      child = WebcamLoadingView(style: statusStyle);
    } else {
      child = LayoutBuilder(
        builder: (context, c) {
          final box = c.biggest;
          Offset? mapped(Offset p) => f.size == null ? null : mapToImagePixel(p, box, f.size!);
          void sendAt(U1TouchAction a, Offset p) {
            final m = mapped(p);
            if (m != null) touch.send(a, m.dx.toInt(), m.dy.toInt());
          }

          return RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: {
              // Eager recognizer wins the arena against the dashboard scroll view so drags reach the screen.
              _EagerPointerRecognizer: GestureRecognizerFactoryWithHandlers<_EagerPointerRecognizer>(
                () => _EagerPointerRecognizer(),
                (r) {
                  r.onDown = (p) {
                    lastPos.value = p;
                    active.value = mapped(p) != null;
                    if (active.value) sendAt(U1TouchAction.down, p);
                  };
                  r.onMove = (p) {
                    lastPos.value = p;
                    if (active.value) sendAt(U1TouchAction.move, p);
                  };
                  r.onUp = () {
                    if (active.value) sendAt(U1TouchAction.up, lastPos.value);
                    active.value = false;
                  };
                },
              ),
            },
            child: Image.memory(f.bytes, fit: BoxFit.contain, gaplessPlayback: true, width: box.width, height: box.height),
          );
        },
      );
    }

    return AspectRatio(
      aspectRatio: f?.size == null ? 4 / 3 : f!.size!.width / f.size!.height,
      child: Stack(
        children: [
          Positioned.fill(child: child),
          ...stackContent,
        ],
      ),
    );
  }

  String _describe(Object e) {
    if (e is DioException) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) return 'Authentication failed ($code)';
      return e.message ?? e.type.name;
    }
    return e.toString();
  }
}

/// Claims the gesture immediately and reports raw pointer positions for a single pointer.
class _EagerPointerRecognizer extends OneSequenceGestureRecognizer {
  void Function(Offset)? onDown;
  void Function(Offset)? onMove;
  VoidCallback? onUp;
  int? _pointer;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null) return;
    _pointer = event.pointer;
    startTrackingPointer(event.pointer, event.transform);
    resolve(GestureDisposition.accepted);
    onDown?.call(event.localPosition);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      onMove?.call(event.localPosition);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      stopTrackingPointer(event.pointer);
      _pointer = null;
      onUp?.call();
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'u1 screen pointer';
}
