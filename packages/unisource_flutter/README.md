# `unisource_flutter`

App-facing Flutter federated plugin for running **Aidoku** (`.aix` / WASM), **Paperback** (QuickJS + WebView), **Mangayomi** (JS / Dart), and **Tachiyomi / Mihon / Aniyomi** (`.apk` / `.jar`) extensions across Android, iOS, Windows, macOS, Linux, and Web.

## Consuming from a Flutter app

Add `unisource_flutter` as a git package dependency in your Flutter app's `pubspec.yaml` (`quickjs` and `wasm3` C sources are vendored directly in `unisource`, so no git submodules are needed):

```yaml
dependencies:
  unisource_flutter:
    git:
      url: https://github.com/AokazeNozomi/unisource.git
      path: packages/unisource_flutter
      ref: main
```

If targeting Linux desktop, also include the `flutter_inappwebview_linux` no-op override (desktop uses `unisource_webview` rather than WPE WebKit):

```yaml
dependency_overrides:
  flutter_inappwebview_linux:
    git:
      url: https://github.com/AokazeNozomi/unisource.git
      path: third_party/flutter_inappwebview_linux_stub
      ref: main
```

To override any platform implementation, extend `UnisourcePlatform` from `unisource_platform_interface` and assign `UnisourcePlatform.instance`.

## Quick start

```dart
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:unisource_flutter/unisource_flutter.dart';

final navigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerPlatformSourceRuntimeLicenses();

  final supportDir = await getApplicationSupportDirectory();
  final started = await startUnisourceHost(
    SourceRuntimeHostConfig(
      storageDirectoryPath: p.join(supportDir.path, 'source_runtimes'),
      navigatorKey: navigatorKey,
    ),
  );
  // Pass `navigatorKey` to your MaterialApp / GoRouter so Cloudflare WebView
  // challenges can present cleanly inside the app overlay.
}
```

## Platform prerequisites

- **Android (`unisource_android`):** `minSdk = 28`, Java 17. If using Tachiyomi/Mihon APK extensions, include `:tachi_source_host` in `android/settings.gradle.kts` pointing to `tools/tachi-source-runner/android`.
- **iOS (`unisource_ios`):** `platform :ios, '15.0'`. Aidoku, Paperback, and Mangayomi work out of the box via native build hooks; for Tachi on iOS, set `SOURCE_RUNTIME_IOS_JVM_DIR` to a prebuilt `libsourcejvm.a` output directory.
- **Desktop (`unisource_desktop`):** Aidoku, Paperback, and Mangayomi run out of the box; for Cloudflare WebView support and Tachi JVM extensions, bundle or point `webviewManifestPath` / `tachiManifestPath` at the packaged helper and JVM worker.
