/// Web federated implementation of `unisource_flutter`.
library;

import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';

/// Registers the Web implementation of [UnisourcePlatform].
final class UnisourceWeb extends UnisourcePlatform {
  /// Registers [UnisourceWeb] as the default [UnisourcePlatform.instance].
  static void registerWith([Registrar? registrar]) {
    UnisourcePlatform.instance = UnisourceWeb();
  }

  @override
  SourceRuntimePlatform get platform => SourceRuntimePlatform.web;

  @override
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config) async =>
      const SourceFailed<SourceRuntimeHost>(
        RuntimeUnavailableFailure('Local source runtimes are not supported on Web'),
      );
}
