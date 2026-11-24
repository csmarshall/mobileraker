/*
 * Copyright (c) 2023-2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/oidc_config.dart';
import 'package:common/util/logger.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:hive_ce/hive.dart';

part 'remote_interface.freezed.dart';
part 'remote_interface.g.dart';

@freezed
sealed class RemoteInterface with _$RemoteInterface {
  @HiveType(typeId: 2)
  const factory RemoteInterface({
    @HiveField(0) required Uri remoteUri,
    @HiveField(1) @Default({}) Map<String, String> httpHeaders,
    @HiveField(2) @Default(10) int timeout,
    @HiveField(3) DateTime? lastModified,
    // OIDC config as a JSON map (Hive stores maps natively). Deliberately no dedicated Hive typeId for OidcConfig:
    // the pro package registers adapters with typeIds not visible here. Use the typed [oidc] accessor.
    @HiveField(4) Map<String, dynamic>? oidcJson,
  }) = _RemoteInterface;

  const RemoteInterface._();

  factory RemoteInterface.fromJson(Map<String, dynamic> json) => _$RemoteInterfaceFromJson(json);

  /// Typed view of [oidcJson]. Null if no OIDC login is configured, or if the stored JSON is corrupt (degrades to "no
  /// OIDC" instead of throwing from a getter that providers watch; nothing but the error type is logged).
  OidcConfig? get oidc {
    final json = oidcJson;
    if (json == null) return null;
    try {
      return OidcConfig.fromJson(json);
    } catch (e) {
      try {
        talker.warning('Ignoring unreadable stored OIDC config (${e.runtimeType})');
      } catch (_) {} // the global talker is `late` and may be unset
      return null;
    }
  }

  // Computed property from original RemoteInterface class
  Duration get timeoutDuration => Duration(seconds: timeout);
}
