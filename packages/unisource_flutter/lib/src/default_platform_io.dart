import 'dart:io';

import 'package:unisource_desktop/unisource_desktop.dart';

/// Registers the default desktop implementation when running outside a Flutter
/// app's generated plugin registrant (for example in host `flutter test`).
///
/// Android and iOS apps register `UnisourceAndroid` / `UnisourceIos` via
/// Flutter's generated plugin registrant (`dartPluginClass` in `pubspec.yaml`),
/// avoiding eager cross-platform native imports in `unisource_flutter`.
void registerDefaultUnisourcePlatform() {
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    UnisourceDesktop.registerWith();
  }
}
