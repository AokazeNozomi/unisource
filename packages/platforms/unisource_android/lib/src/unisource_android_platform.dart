import 'package:unisource_android/src/runtime_licenses.dart';
import 'package:unisource_android/src/unisource_android_host.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';

/// Registers the Android implementation of [UnisourcePlatform].
final class UnisourceAndroid extends UnisourcePlatform {
  /// Registers [UnisourceAndroid] as the default [UnisourcePlatform.instance].
  static void registerWith() {
    UnisourcePlatform.instance = UnisourceAndroid();
  }

  @override
  SourceRuntimePlatform get platform => SourceRuntimePlatform.android;

  @override
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config) =>
      startAndroidSourceRuntimeHost(config);

  @override
  void registerLicenses() => registerSourceRuntimeLicenses();
}
