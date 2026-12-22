/// Native (Android, iOS, Desktop) Flutter entry point for `source_runtime_flutter`.
///
/// Exposes the full `dart:io` `SourceRuntimeHost` API including per-conversion
/// `TachiRuntimeScope`, platform backends, and desktop/mobile configuration
/// options. For web-safe imports, use `package:source_runtime_flutter/source_runtime_flutter.dart`.
library;

export 'package:source_runtime/source_runtime.dart';

export 'src/browser/in_app_webview_browser_port.dart';
export 'src/host/source_runtime_host_io.dart';
export 'src/licenses/source_runtime_licenses_stub.dart'
    if (dart.library.ffi) 'src/licenses/source_runtime_licenses_ffi.dart';
