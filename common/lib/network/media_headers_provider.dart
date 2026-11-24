/*
 * Copyright (c) 2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/network/dio_provider.dart';
import 'package:common/network/jrpc_client_provider.dart';
import 'package:common/service/oidc/oidc_exceptions.dart';
import 'package:common/service/oidc/oidc_session.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'media_headers_provider.g.dart';

/// Headers for widgets that fetch images/video themselves (CachedNetworkImage, the video player) and therefore bypass
/// Dio and its interceptors: the static headers of the active connection (what Dio would use), plus
/// `Authorization: Bearer <token>` when that connection is the OIDC-protected remote client.
///
/// The token is resolved per evaluation and is a snapshot: do NOT keep the result alive across token expiry. A null
/// token (sign-in required) yields the static headers only. The result contains a credential and must not be logged.
@riverpod
Future<Map<String, String>> machineMediaHeaders(Ref ref, String machineUUID) async {
  final clientType = ref.watch(jrpcClientTypeProvider(machineUUID));
  final staticHeaders = ref.watch(baseOptionsProvider(machineUUID, clientType)).headers.cast<String, String>();

  final oidc = watchOidcConfig(ref, machineUUID, clientType);
  if (oidc == null) return staticHeaders;

  final token = await guardOidc(() => ref.read(oidcSessionProvider(machineUUID, oidc).notifier).accessToken());
  if (token == null) return staticHeaders;
  return {...staticHeaders, 'Authorization': 'Bearer $token'};
}
