import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_ios/src/runtime_licenses.dart';
import 'package:unisource_ios/src/unisource_ios_host.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';

/// Registers the iOS implementation of [UnisourcePlatform].
final class UnisourceIos extends UnisourcePlatform {
  /// Registers [UnisourceIos] as the default [UnisourcePlatform.instance].
  static void registerWith() {
    UnisourcePlatform.instance = UnisourceIos();
  }

  @override
  SourceRuntimePlatform get platform => SourceRuntimePlatform.ios;

  @override
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config) =>
      startIosSourceRuntimeHost(config);

  @override
  void registerLicenses() => registerSourceRuntimeLicenses();
}
