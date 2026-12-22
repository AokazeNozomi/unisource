/// Mangayomi source host: QuickJS-ng (JavaScript) and sandboxed `d4rt` (Dart)
/// runtimes with full Mangayomi API support (manga, anime, novel, games),
/// catalog parsing, multisrc-safe admission, DOM/XPath, crypto, extractors,
/// in-memory EPUB parsing, and `BrowserPort` integration.
library;

export 'package:js_source_runtime/js_source_runtime.dart' show JsRuntimeLimits;

export 'src/catalog/admission.dart';
export 'src/catalog/catalog.dart';
export 'src/dart_eval/bridge_registry.dart' show MangayomiDartBridgeRegistry;
export 'src/host/crypto.dart';
export 'src/host/date_parser.dart';
export 'src/host/dom_document.dart';
export 'src/host/epub_parser.dart';
export 'src/host/extractors/extractor_registry.dart';
export 'src/host/extractors/hls_playlist.dart';
export 'src/host/js_unpacker.dart';
export 'src/host/network_client.dart';
export 'src/host/preferences_store.dart';
export 'src/host/text_helpers.dart';
export 'src/host/webview_bridge.dart';
export 'src/javascript/mangayomi_js_host.dart' show MangayomiLoadedInfo;
export 'src/javascript/mangayomi_js_isolate.dart' show MangayomiHlsProxyUrlResolver;
export 'src/mapping/contract_mapper.dart';
export 'src/models/item_type.dart';
export 'src/models/m_filter.dart';
export 'src/models/m_manga.dart';
export 'src/models/m_source.dart';
export 'src/models/source_preference.dart';
export 'src/provider.dart';
