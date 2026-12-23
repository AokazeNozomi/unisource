import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/src/host_config.dart';
import 'package:unisource_platform_interface/src/source_runtime_host.dart';

/// Federated platform interface for `unisource_flutter`.
///
/// Platform plugins (`unisource_android`, `unisource_ios`, `unisource_desktop`,
/// `unisource_web`) or custom app overrides extend this class and assign
/// [UnisourcePlatform.instance].
abstract class UnisourcePlatform extends PlatformInterface {
  UnisourcePlatform() : super(token: _token);

  static final Object _token = Object();

  static UnisourcePlatform _instance = _UnregisteredUnisourcePlatform();

  /// Whether a concrete platform implementation has been registered.
  static bool get isRegistered => _instance is! _UnregisteredUnisourcePlatform;

  /// The active platform implementation.
  static UnisourcePlatform get instance => _instance;

  /// Replaces the active platform implementation after verifying the
  /// [PlatformInterface] token.
  static set instance(UnisourcePlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  /// Platform family handled by this implementation.
  SourceRuntimePlatform get platform;

  /// Starts the platform's local source runtimes.
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config);

  /// Registers any platform-bundled third-party runtime notices with Flutter's
  /// `LicenseRegistry`.
  void registerLicenses() {}
}

final class _UnregisteredUnisourcePlatform extends UnisourcePlatform {
  @override
  SourceRuntimePlatform get platform => SourceRuntimePlatform.web;

  @override
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config) async =>
      const SourceFailed<SourceRuntimeHost>(
        RuntimeUnavailableFailure('No UnisourcePlatform implementation has been registered'),
      );
}
