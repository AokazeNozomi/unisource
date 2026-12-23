/// Mangayomi source host: QuickJS-ng (JavaScript) and sandboxed `d4rt` (Dart)
/// runtimes with full Mangayomi API support (manga, anime, novel, games),
/// catalog parsing, multisrc-safe admission, DOM/XPath, crypto, extractors,
/// in-memory EPUB parsing, and `BrowserPort` integration.
library;

export 'package:js_source_runtime/js_source_runtime.dart' show JsRuntimeLimits;

export 'src/catalog/admission.dart';
export 'src/catalog/catalog.dart';
export 'src/dart_eval/bridge_registry.dart' show MangayomiDartBridgeRegistry;
export 'src/host/date_parser.dart' show MangayomiDateParser;
export 'src/host/dom_document.dart' show MDocument, MElement;
export 'src/host/epub_parser.dart' show MangayomiEpubParser, ParsedEpubBook, ParsedEpubChapter;
export 'src/host/extractors/extractor_registry.dart' show MangayomiExtractorOverride, MangayomiExtractorRegistry;
export 'src/host/extractors/hls_playlist.dart' show MangayomiExtractorContext;
export 'src/host/js_unpacker.dart' show MangayomiJsUnpacker;
export 'src/host/mangayomi_isolate_host_base.dart' show MangayomiHlsProxyUrlResolver;
export 'src/host/network_client.dart' show MangayomiCloudflareSolver, MangayomiHttp;
export 'src/host/text_helpers.dart' show MangayomiTextHelpers;
export 'src/host/webview_bridge.dart' show clampWebViewTimeout, clampWebViewTimeoutSeconds;
export 'src/models/item_type.dart';
export 'src/models/m_filter.dart' hide filterValuesListToJson, fromJsonFilterValuesToList;
export 'src/models/m_manga.dart';
export 'src/models/m_source.dart';
export 'src/models/source_preference.dart';
export 'src/provider.dart';
