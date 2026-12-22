# Libraries & Workspace Layout

## Public Library Entrypoints

| Import | Purpose |
| --- | --- |
| `package:unisource/unisource.dart` | Unified media-agnostic API (`ContentKind`, `ItemRef`, `ItemMetadata`, `ContentUnit`, `ItemSnapshot`, sealed `UnitContent`, `UnisourceSession`, `UnisourceLoader`, `UnisourceRegistry`) |
| `package:unisource/io.dart` | `dart:io` artifact caches, worker supervision, and log redaction |
| `package:unisource/aidoku.dart` | Aidoku WASM (`.aix`) catalog, package, and loader APIs |
| `package:unisource/paperback.dart` | Paperback 0.8 / 0.9 QuickJS catalog and loader APIs |
| `package:unisource/mangayomi.dart` | Mangayomi JS / Dart multi-content (`manga`, `anime`, `novel`, `game`) APIs |
| `package:unisource/tachi.dart` | Tachiyomi / Mihon / Aniyomi JVM & Android APK catalog and worker APIs |
| `package:source_runtime_flutter/source_runtime_flutter.dart` | Flutter WebView challenge `BrowserPort` and platform runtime host registration |

## Workspace Layout

- `packages/unisource/` — Top-level umbrella package exposing both the unified API and per-ecosystem libraries.
- `packages/sources/` — `source_runtime`, `aidoku_plugin_loader`, `paperback_plugin_loader`, `mangayomi_plugin_loader`, `tachi_plugin_loader`, `js_source_runtime`, `source_runtime_flutter`.
- `packages/engines/` — Native & web execution engines (`quickjs`, `wasm3`, `wasm_runner`, `web_wasm_runner`, `scraper`, `jsoup`, `swiftsoup`).
- `packages/platforms/` — Platform bridges (`desktop_webview`, `source_runtime_android`, `source_runtime_ios`).
- `packages/dev/` — `app_lints`, `source_runtime_testing`.
- `tools/tachi-source-runner/` — Isolated JVM/Android extension runner (`unisource.tachi`).
- `proto/worker_rpc.proto` — Length-prefixed protobuf wire protocol (`unisource.rpc.v1`).
