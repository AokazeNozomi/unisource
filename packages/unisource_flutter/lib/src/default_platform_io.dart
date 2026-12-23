import 'dart:io';

import 'package:unisource_android/unisource_android.dart';
import 'package:unisource_desktop/unisource_desktop.dart';
import 'package:unisource_ios/unisource_ios.dart';

/// Registers the default native implementation when running outside a Flutter
/// app's generated plugin registrant (for example in `flutter test`).
void registerDefaultUnisourcePlatform() {
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
    UnisourceDesktop.registerWith();
  } else if (Platform.isAndroid) {
    UnisourceAndroid.registerWith();
  } else if (Platform.isIOS) {
    UnisourceIos.registerWith();
  }
}
