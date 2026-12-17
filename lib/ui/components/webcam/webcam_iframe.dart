/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/machine.dart';
import 'package:common/data/model/moonraker_db/webcam_info.dart';
import 'package:common/network/jrpc_client_provider.dart';
import 'package:common/network/json_rpc_client.dart';
import 'package:common/ui/components/webcam_status_view.dart';
import 'package:common/util/extensions/uri_extension.dart';
import 'package:common/util/misc.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Resolves the `stream_url` of an `iframe` webcam for the active connection [clientType]
/// the same way the mjpeg/webrtc webcams do. Absolute urls on a foreign host are used as-is.
Uri buildIframeWebcamUri(Machine machine, ClientType clientType, Uri streamUrl) {
  final machineUri = machine.httpUri;
  switch (clientType) {
    case ClientType.octo:
      // OctoEverywhere's tunnel only listens on its own port, so a camera's local port can't be carried over.
      return buildRemoteWebCamUri(machine.octoEverywhere!.uri, machineUri, streamUrl, allowCamPort: false);
    case ClientType.manual:
      return buildRemoteWebCamUri(machine.remoteInterface!.remoteUri, machineUri, streamUrl);
    case ClientType.local:
    default:
      return buildWebCamUri(machineUri, streamUrl);
  }
}

/// The base URI of the machine's active connection, or null when it isn't one the webcam URLs resolve against.
Uri? connectionBaseUri(Machine machine, ClientType clientType) => switch (clientType) {
      ClientType.local => machine.httpUri,
      ClientType.manual => machine.remoteInterface?.remoteUri,
      ClientType.octo => machine.octoEverywhere?.uri,
      _ => null,
    };

/// Parses a Moonraker aspect ratio like `4:3`. Falls back to 4:3 for anything unusable.
@visibleForTesting
double parseIframeAspectRatio(String raw) {
  const fallback = 4 / 3;
  final parts = raw.split(RegExp(r'[:/]'));
  if (parts.length != 2) return fallback;
  final w = double.tryParse(parts[0].trim());
  final h = double.tryParse(parts[1].trim());
  if (w == null || h == null || w <= 0 || h <= 0) return fallback;
  return w / h;
}

/// Renders a Moonraker `iframe` webcam by showing its `stream_url` page in a WebView (like Fluidd/Mainsail).
///
/// Honoured: the configured aspect ratio. Ignored: rotation and flip, since they can't be applied to a
/// native platform view reliably and would break touch coordinates of interactive pages.
class WebcamIframe extends HookConsumerWidget {
  const WebcamIframe({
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
    final uri = buildIframeWebcamUri(machine, clientType, webcamInfo.streamUrl);

    final loading = useState(true);
    final error = useState<WebResourceError?>(null);

    final controller = useMemoized(() {
      return WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (_) {
              loading.value = true;
              error.value = null;
            },
            onPageFinished: (_) => loading.value = false,
            onWebResourceError: (e) {
              // Sub-resource failures must not blank an otherwise working page.
              if (e.isForMainFrame ?? true) error.value = e;
            },
          ),
        )
        // No auth headers on purpose: behind an auth proxy the WebView establishes its own browser session (cookies).
        ..loadRequest(uri);
    }, [uri.toString()]);

    final child = error.value != null
        ? WebcamErrorView(
            error: error.value!.description,
            details: 'Iframe URI: ${uri.obfuscate()}',
            onRetry: () {
              error.value = null;
              loading.value = true;
              controller.loadRequest(uri);
            },
            style: statusStyle,
          )
        : WebViewWidget(
            controller: controller,
            // Win the gesture arena against scrollable parents so taps/drags reach the (interactive) page.
            gestureRecognizers: {Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer())},
          );

    return AspectRatio(
      aspectRatio: parseIframeAspectRatio(webcamInfo.aspectRatio),
      child: Stack(
        children: [
          Positioned.fill(child: child),
          if (loading.value && error.value == null) Positioned.fill(child: WebcamLoadingView(style: statusStyle)),
          ...stackContent,
        ],
      ),
    );
  }
}
