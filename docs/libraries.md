# Libraries & Workspace Layout

## Choosing a Consumer Package

- **Pure Dart (CLI / server / web):** depend on `unisource` (or `unisource_api` for models & interfaces only).
- **Flutter apps:** depend on `unisource_flutter` (app-facing federated plugin endorsing `unisource_android`, `unisource_ios`, `unisource_desktop`, and `unisource_web`; override any platform via `UnisourcePlatform.instance`).

## Public Library Entrypoints

| Import | Purpose |
| --- | --- |
| `package:unisource_api/unisource_api.dart` | Pure-Dart, web-safe API models & interfaces (`UnisourceSession`, `SourceIdentity`, `ItemRef`, `ContentUnit`, `BrowserPort`, `Outcome`, `CancellationToken`, `BackgroundGate`, `Redactor`) |
| `package:unisource/unisource.dart` | Pure-Dart unified API surface + conditional native ecosystem loaders |
| `package:unisource/io.dart` | Pure-Dart `dart:io` runtime backends (`unisource_runner`, `unisource_webview`, `FileArtifactByteCache`, `ArtifactCache`, worker supervision, desktop `DesktopBrowserPort`) |
| `package:unisource/aidoku.dart` | Aidoku WASM (`.aix`) catalog, package, and loader APIs |
| `package:unisource/paperback.dart` | Paperback 0.8 / 0.9 QuickJS catalog and loader APIs |
| `package:unisource/mangayomi.dart` | Mangayomi JS / Dart multi-content (`manga`, `anime`, `novel`, `game`) APIs |
| `package:unisource/tachi.dart` | Tachiyomi / Mihon / Aniyomi JVM & Android APK catalog and worker APIs |
| `package:unisource_flutter/unisource_flutter.dart` | App-facing Flutter federated plugin (`SourceRuntimeHost`, `UnisourcePlatform`, `registerPlatformSourceRuntimeLicenses`) |
| `package:unisource_flutter/io.dart` | Native (`dart:io`) Flutter entrypoint adding `IoTachiRuntimeScope`, `openTachi()`, and `package:unisource/io.dart` |

## Workspace Layout

- `packages/unisource_api/` — Pure-Dart, web-safe source & browser contracts, models, cancellation, and redaction.
- `packages/unisource_runner/` — Pure-Dart `dart:io` worker supervision, protocol, artifact cache, and reverse browser bridge.
- `packages/unisource_webview/` — Pure-Dart desktop WebView `BrowserPort` client and Rust `desktop_webview_helper`.
- `packages/unisource/` — Pure-Dart consumer facade re-exporting `unisource_api`, loaders, `unisource_runner`, and `unisource_webview`.
- `packages/unisource_platform_interface/` — Flutter federated platform interface (`UnisourcePlatform`, `SourceRuntimeHost`, shared mobile WebView helpers).
- `packages/unisource_flutter/` — App-facing Flutter federated plugin endorsing platform implementations.
- `packages/platforms/` — Federated platform plugins (`unisource_android`, `unisource_ios`, `unisource_desktop`, `unisource_web`).
- `packages/sources/` — Ecosystem plugin loaders (`aidoku_plugin_loader`, `paperback_plugin_loader`, `mangayomi_plugin_loader`, `tachi_plugin_loader`, `js_source_runtime`).
- `packages/engines/` — Native & web execution engines (`quickjs`, `wasm3`, `wasm_runner`, `web_wasm_runner`, `scraper`, `jsoup`, `swiftsoup`).
- `packages/dev/` — Shared lints and test fakes (`app_lints`, `unisource_test`).
- `tools/tachi-source-runner/` — Isolated JVM/Android/iOS extension runner (`unisource.tachi`).
- `proto/worker_rpc.proto` — Length-prefixed protobuf wire protocol (`unisource.rpc.v1`).
