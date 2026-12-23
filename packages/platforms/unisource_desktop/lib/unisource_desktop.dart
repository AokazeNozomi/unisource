/// Desktop (Windows, macOS, Linux) federated implementation of
/// `unisource_flutter`.
library;

import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_desktop/src/unisource_desktop_host.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';

/// Registers the desktop implementation of [UnisourcePlatform].
final class UnisourceDesktop extends UnisourcePlatform {
  /// Registers [UnisourceDesktop] as the default [UnisourcePlatform.instance].
  static void registerWith() {
    UnisourcePlatform.instance = UnisourceDesktop();
  }

  @override
  SourceRuntimePlatform get platform => SourceRuntimePlatform.desktop;

  @override
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config) =>
      startDesktopSourceRuntimeHost(config);
}
