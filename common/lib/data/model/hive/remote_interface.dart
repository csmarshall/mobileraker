/*
 * Copyright (c) 2023-2026. Patrick Schmidt.
 * All rights reserved.
 */

import 'package:common/data/model/hive/oidc_config.dart';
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

  /// Typed view of [oidcJson]. Null if no OIDC login is configured.
  OidcConfig? get oidc => oidcJson == null ? null : OidcConfig.fromJson(oidcJson!);

  // Computed property from original RemoteInterface class
  Duration get timeoutDuration => Duration(seconds: timeout);
}
