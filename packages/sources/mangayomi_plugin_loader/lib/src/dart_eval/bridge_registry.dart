import 'package:d4rt/d4rt.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/document_bridge.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/filter_bridge.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/http_bridge.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/models_bridge.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/source_preference_bridge.dart';
import 'package:mangayomi_plugin_loader/src/host/crypto.dart';
import 'package:mangayomi_plugin_loader/src/host/date_parser.dart';
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/js_unpacker.dart';
import 'package:mangayomi_plugin_loader/src/host/preferences_store.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';

/// Host callbacks injected into a sandboxed `d4rt` Mangayomi interpreter.
final class MangayomiDartBridgeCallbacks {
  const MangayomiDartBridgeCallbacks({
    required this.http,
    required this.webview,
    required this.extract,
    required this.evalJs,
    required this.evalJsSync,
    required this.createHlsProxyUrl,
    required this.parseEpub,
    required this.parseEpubChapter,
    required this.onLog,
  });

  final DartHttpExchange http;
  final Future<String> Function(String url, Map<String, String> headers, List<String> scripts, int timeoutSeconds)
  webview;
  final Future<Object?> Function(String name, List<Object?> args) extract;
  final Future<String> Function(String code) evalJs;
  final String Function(String code) evalJsSync;
  final Future<String> Function(String url, Map<String, String> headers) createHlsProxyUrl;
  final Future<Map<String, Object?>> Function(String bookName, String url, Map<String, String> headers) parseEpub;
  final Future<String> Function(String bookName, String url, Map<String, String> headers, String chapterTitle)
  parseEpubChapter;
  final void Function(String line) onLog;
}

/// Registers the full Mangayomi Dart extension bridge (`package:mangayomi/bridge_lib.dart`)
/// into a sandboxed [D4rt] interpreter without granting any filesystem,
/// process, or raw network permissions.
abstract final class MangayomiDartBridgeRegistry {
  /// All top-level function names registered into the `d4rt` interpreter
  /// (used by JS↔Dart parity tests).
  static const List<String> topLevelFunctionNames = <String>[
    'getPreferenceValue',
    'getPrefStringValue',
    'cryptoHandler',
    'encryptAESCryptoJS',
    'decryptAESCryptoJS',
    'decryptAESGCM',
    'deobfuscateJsPassword',
    'unpackJs',
    'unpackJsAndCombine',
    'substringAfter',
    'substringAfterLast',
    'substringBefore',
    'substringBeforeLast',
    'substringBetween',
    'getUrlWithoutDomain',
    'getMapValue',
    'parseStatus',
    'parseDates',
    'regExp',
    'sortMapList',
    'parseHtml',
    'xpath',
    'evaluateJavascriptViaWebview',
    'evalJs',
    'evalJsSync',
    'createHlsProxyUrl',
    'parseEpub',
    'parseEpubChapter',
    'print',
    ...MangayomiExtractorRegistry.extractorNames,
  ];

  static void register(
    D4rt interpreter, {
    required MangayomiPreferencesStore preferences,
    required MangayomiDartBridgeCallbacks callbacks,
  }) {
    registerDocumentBridges(interpreter);
    registerHttpBridges(interpreter, callbacks.http);
    registerModelBridges(interpreter);
    registerFilterBridges(interpreter);
    registerSourcePreferenceBridges(interpreter);

    void fn(String name, NativeFunctionImpl impl) {
      interpreter.registertopLevelFunction(name, impl);
    }

    // Preferences.
    fn('getPreferenceValue', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      // Mangayomi Dart extensions pass (sourceId, key); tolerate single (key).
      final String key = pos.length >= 2 ? strArg(pos, 1) : strArg(pos, 0);
      return preferences.get(key);
    });
    fn('getPrefStringValue', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      if (pos.length >= 3) return preferences.getString(strArg(pos, 1), strArg(pos, 2));
      return preferences.getString(strArg(pos, 0), strArg(pos, 1));
    });

    // Crypto & unpacking.
    fn('cryptoHandler', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      return MangayomiCrypto.cryptoHandler(strArg(pos, 0), strArg(pos, 1), strArg(pos, 2), boolArg(pos, 3));
    });
    fn('encryptAESCryptoJS', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      return MangayomiCrypto.encryptAESCryptoJS(strArg(pos, 0), strArg(pos, 1));
    });
    fn('decryptAESCryptoJS', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      return MangayomiCrypto.decryptAESCryptoJS(strArg(pos, 0), strArg(pos, 1));
    });
    fn('decryptAESGCM', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      return MangayomiCrypto.decryptAESGCM(strArg(pos, 0), strArg(pos, 1), strArg(pos, 2), strArg(pos, 3));
    });
    fn(
      'deobfuscateJsPassword',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiCrypto.deobfuscateJsPassword(strArg(pos, 0)),
    );
    fn(
      'unpackJs',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiJsUnpacker.unpackJs(strArg(pos, 0)),
    );
    fn(
      'unpackJsAndCombine',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiJsUnpacker.unpackJsAndCombine(strArg(pos, 0)),
    );

    // String, URL, JSON, regex, status, and date helpers.
    fn(
      'substringAfter',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiTextHelpers.substringAfter(strArg(pos, 0), strArg(pos, 1)),
    );
    fn(
      'substringAfterLast',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiTextHelpers.substringAfterLast(strArg(pos, 0), strArg(pos, 1)),
    );
    fn(
      'substringBefore',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiTextHelpers.substringBefore(strArg(pos, 0), strArg(pos, 1)),
    );
    fn(
      'substringBeforeLast',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiTextHelpers.substringBeforeLast(strArg(pos, 0), strArg(pos, 1)),
    );
    fn(
      'substringBetween',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiTextHelpers.substringBetween(strArg(pos, 0), strArg(pos, 1), strArg(pos, 2)),
    );
    fn(
      'getUrlWithoutDomain',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MangayomiTextHelpers.getUrlWithoutDomain(strArg(pos, 0)),
    );
    fn('getMapValue', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named, List<RuntimeType>? _) {
      return MangayomiTextHelpers.getMapValue(
        strArg(pos, 0),
        strArg(pos, 1),
        encode: unwrapBridged(named['encode']) == true,
      );
    });
    fn('parseStatus', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      final Object? rawList = argAt(pos, 1);
      return MangayomiTextHelpers.parseStatus(strArg(pos, 0), rawList is List<Object?> ? rawList : const <Object?>[]);
    });
    fn('parseDates', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      final Object? rawList = argAt(pos, 0);
      return MangayomiDateParser.parseDates(
        rawList is List<Object?> ? rawList : <Object?>[rawList],
        strArg(pos, 1),
        strArg(pos, 2),
      );
    });
    fn('regExp', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      return MangayomiTextHelpers.regExp(
        strArg(pos, 0),
        strArg(pos, 1),
        strArg(pos, 2),
        intArg(pos, 3),
        intArg(pos, 4),
      );
    });
    fn('sortMapList', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      final Object? rawList = argAt(pos, 0);
      return MangayomiTextHelpers.sortMapList(
        rawList is List<Object?> ? rawList : const <Object?>[],
        strArg(pos, 1),
        intArg(pos, 2),
      );
    });

    // DOM & XPath.
    fn(
      'parseHtml',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          MDocument.parse(strArg(pos, 0)),
    );
    fn(
      'xpath',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          queryXPathHtml(strArg(pos, 0), strArg(pos, 1)),
    );

    // WebView, QuickJS eval, HLS proxy, EPUB.
    fn(
      'evaluateJavascriptViaWebview',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named, List<RuntimeType>? _) {
        final Object? rawTime = named.containsKey('time') ? unwrapBridged(named['time']) : argAt(pos, 3);
        final int timeoutSeconds = clampWebViewTimeoutSeconds(rawTime);
        return callbacks.webview(
          strArg(pos, 0),
          stringMapFrom(argAt(pos, 1)),
          stringListFrom(argAt(pos, 2)),
          timeoutSeconds,
        );
      },
    );
    fn(
      'evalJs',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          callbacks.evalJs(strArg(pos, 0)),
    );
    fn(
      'evalJsSync',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          callbacks.evalJsSync(strArg(pos, 0)),
    );
    fn(
      'createHlsProxyUrl',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          callbacks.createHlsProxyUrl(strArg(pos, 0), stringMapFrom(argAt(pos, 1))),
    );
    fn(
      'parseEpub',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          callbacks.parseEpub(strArg(pos, 0), strArg(pos, 1), stringMapFrom(argAt(pos, 2))),
    );
    fn(
      'parseEpubChapter',
      (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) =>
          callbacks.parseEpubChapter(strArg(pos, 0), strArg(pos, 1), stringMapFrom(argAt(pos, 2)), strArg(pos, 3)),
    );

    // All 18 video & cloud-drive extractors.
    for (final String extractorName in MangayomiExtractorRegistry.extractorNames) {
      fn(extractorName, (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
        final unwrapped = <Object?>[for (final Object? arg in pos) unwrapBridged(arg)];
        return callbacks.extract(extractorName, unwrapped);
      });
    }

    // Redacted logging.
    fn('print', (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _, List<RuntimeType>? _) {
      callbacks.onLog('[mangayomi-dart] ${argAt(pos, 0)}');
      return null;
    });
  }
}
