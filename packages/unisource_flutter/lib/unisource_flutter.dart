/// App-facing Flutter federated plugin for `unisource`.
///
/// Re-exports `package:unisource/unisource.dart` and
/// `package:unisource_platform_interface/unisource_platform_interface.dart`,
/// and delegates host startup and license registration to
/// [UnisourcePlatform.instance].
library;

import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_flutter/src/default_platform_stub.dart'
    if (dart.library.io) 'package:unisource_flutter/src/default_platform_io.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';

export 'package:unisource/unisource.dart';
export 'package:unisource_platform_interface/unisource_platform_interface.dart';

/// Ensures a default platform plugin is registered when running outside a
/// Flutter app's generated plugin registrant (for example in unit tests),
/// without overwriting any custom [UnisourcePlatform.instance] override.
void ensureDefaultUnisourcePlatformRegistered() {
  if (!UnisourcePlatform.isRegistered) {
    registerDefaultUnisourcePlatform();
  }
}

/// Starts local source runtimes via [UnisourcePlatform.instance].
Future<SourceOutcome<SourceRuntimeHost>> startUnisourceHost(
  SourceRuntimeHostConfig config, {
  SourceRuntimePlatform? requiredPlatform,
}) {
  ensureDefaultUnisourcePlatformRegistered();
  return SourceRuntimeHost.start(config, requiredPlatform: requiredPlatform);
}

/// Registers the active platform's bundled third-party runtime notices with
/// Flutter's `LicenseRegistry`. Call once at app startup (e.g. in `main()`).
void registerPlatformSourceRuntimeLicenses() {
  ensureDefaultUnisourcePlatformRegistered();
  UnisourcePlatform.instance.registerLicenses();
}
