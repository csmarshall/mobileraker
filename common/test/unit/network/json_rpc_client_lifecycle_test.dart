/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'dart:async';
import 'dart:io';

import 'package:common/network/json_rpc_client.dart';
import 'package:common/util/logger.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:talker_flutter/talker_flutter.dart';

/// Plain loopback websocket server (no auth). Can be stopped and restarted on the same port.
class _Srv {
  late HttpServer _server;
  int port = 0;
  Duration upgradeDelay = Duration.zero;
  int upgrades = 0;
  final List<WebSocket> sockets = [];

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    port = _server.port;
    _server.listen((req) async {
      if (WebSocketTransformer.isUpgradeRequest(req)) {
        upgrades++;
        if (upgradeDelay > Duration.zero) await Future<void>.delayed(upgradeDelay);
        final ws = await WebSocketTransformer.upgrade(req);
        sockets.add(ws);
        ws.listen((_) {}, onDone: () {});
      } else {
        req.response.statusCode = 200;
        await req.response.close();
      }
    });
  }

  Future<void> stop() async {
    await _server.close(force: true);
    for (final s in sockets) {
      s.close(1001).ignore();
    }
  }

  int get live => sockets.where((s) => s.readyState == WebSocket.open).length;
  Uri get wsUri => Uri.parse('ws://127.0.0.1:$port/websocket');
}

/// Polls instead of sleeping a fixed time.
Future<bool> _until(bool Function() cond, {Duration timeout = const Duration(seconds: 8)}) async {
  final end = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(end)) {
    if (cond()) return true;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return cond();
}

/// Lets late events (a spurious reconnect, say) show up before asserting that nothing happened.
Future<void> _quiet([int ms = 500]) => Future<void>.delayed(Duration(milliseconds: ms));

/// Lifecycle of the websocket client WITHOUT an OIDC supplier. Guards the connect-attempt/generation logic against
/// regressions in the plain (non-OIDC) path.
void main() {
  late _Srv srv;
  late JsonRpcClient client;

  setUpAll(() {
    talker = Talker(logger: TalkerLogger(settings: TalkerLoggerSettings(level: LogLevel.critical, enableColors: false)));
  });

  setUp(() => srv = _Srv());

  tearDown(() async {
    await client.dispose();
    await srv.stop();
  });

  JsonRpcClient mk() => client = JsonRpcClient(uri: srv.wsUri, timeout: const Duration(seconds: 2));

  test('A: server closes normally (1000) -> client reconnects', () async {
    await srv.start();
    mk();
    expect(await client.openChannel(), isTrue);
    expect(srv.upgrades, 1);
    await srv.sockets.first.close(1000);
    expect(await _until(() => srv.upgrades >= 2 && client.curState == ClientState.connected), isTrue);
    expect(srv.live, 1);
  });

  test('B: server killed then restarted -> error, ensureConnection reconnects once it is back', () async {
    await srv.start();
    mk();
    await client.openChannel();
    await srv.stop();
    expect(await _until(() => client.curState == ClientState.error || client.curState == ClientState.disconnected), isTrue);
    expect(client.curState, isNot(ClientState.connected));

    await srv.start();
    expect(await _until(() => client.curState != ClientState.connecting), isTrue);
    await client.ensureConnection();
    expect(await _until(() => client.curState == ClientState.connected), isTrue);
    expect(srv.live, 1);
  });

  test('C: two openChannel calls during a pending connect -> exactly one live channel, connected', () async {
    srv.upgradeDelay = const Duration(milliseconds: 300);
    await srv.start();
    mk();
    final a = client.openChannel();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final b = client.openChannel();
    await Future.wait([a, b]);
    expect(await _until(() => client.curState == ClientState.connected && srv.live == 1), isTrue);
    await _quiet();
    expect(client.curState, ClientState.connected);
    expect(srv.live, 1);
  });

  test('D: openChannel while connected -> one live channel and no reconnect storm', () async {
    await srv.start();
    mk();
    await client.openChannel();
    expect(await client.openChannel(), isTrue);
    await _quiet(800);
    expect(client.curState, ClientState.connected);
    expect(srv.live, 1);
    expect(srv.upgrades, lessThanOrEqualTo(2)); // one per explicit call, nothing from the replaced channel closing
  });

  test('E: dead port first, then the server appears -> ensureConnection connects', () async {
    await srv.start();
    final dead = srv.port;
    await srv.stop();
    mk();
    await client.openChannel();
    expect(await _until(() => client.curState == ClientState.error), isTrue);

    srv.port = dead;
    await srv.start();
    await client.ensureConnection();
    expect(await _until(() => client.curState == ClientState.connected), isTrue);
    expect(srv.live, 1);
  });
}
