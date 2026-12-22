import 'dart:convert';
import 'dart:typed_data';

import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/catalog/admission.dart';
import 'package:mangayomi_plugin_loader/src/host/crypto.dart';
import 'package:mangayomi_plugin_loader/src/host/date_parser.dart';
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/js_unpacker.dart';
import 'package:mangayomi_plugin_loader/src/host/preferences_store.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/javascript/js_assets.g.dart';
import 'package:mangayomi_plugin_loader/src/models/item_type.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:quickjs/quickjs.dart';
import 'package:source_runtime/source_contracts.dart';

/// Host-isolate asynchronous bridge functions called from [MangayomiJsHost].
final class MangayomiJsBridgeCallbacks {
  const MangayomiJsBridgeCallbacks({
    required this.http,
    required this.webview,
    required this.extract,
    required this.createHlsProxyUrl,
    required this.parseEpub,
    required this.parseEpubChapter,
  });

  final Future<Map<String, Object?>> Function(
    String method,
    String url,
    Map<String, String>? headers,
    Object? body,
    Map<String, Object?>? reqCopyWith,
    int maxBodyBytes,
  )
  http;

  final Future<String> Function(String url, Map<String, String> headers, List<String> scripts, int timeoutSeconds)
  webview;

  final Future<Object?> Function(String name, List<Object?> args) extract;

  final Future<String> Function(String url, Map<String, String> headers) createHlsProxyUrl;

  final Future<Map<String, Object?>> Function(String bookName, String url, Map<String, String> headers) parseEpub;

  final Future<String> Function(String bookName, String url, Map<String, String> headers, String chapterTitle)
  parseEpubChapter;
}

/// Metadata discovered when loading a Mangayomi JS extension.
final class MangayomiLoadedInfo {
  const MangayomiLoadedInfo({
    required this.supportsLatest,
    required this.baseUrl,
    required this.headers,
    required this.preferences,
  });

  final bool supportsLatest;
  final String baseUrl;
  final Map<String, String> headers;
  final List<SourcePreference> preferences;
}

/// Hosts one Mangayomi JavaScript extension (`sourceCodeLanguage: 1`) inside a
/// [SourceJsRuntime].
final class MangayomiJsHost {
  MangayomiJsHost({
    required this.runtime,
    required this.callbacks,
    required this.preferences,
  });

  final SourceJsRuntime runtime;
  final MangayomiJsBridgeCallbacks callbacks;
  final MangayomiPreferencesStore preferences;
  final DomHandleTable _dom = DomHandleTable();

  /// Verifies and loads [bytes], installs all Mangayomi JS host globals,
  /// evaluates `DefaultExtension`, and seeds default source preferences.
  Future<MangayomiLoadedInfo> load({
    required Uint8List bytes,
    required ArtifactBinding binding,
    required MSource source,
    required SettingsSnapshot settings,
    CancellationToken? cancel,
  }) async {
    try {
      admitMangayomiSource(bytes, binding, expectedLanguage: MangayomiSourceLanguage.javascript);
    } on MangayomiAdmissionException catch (e) {
      throw JsRuntimeException(e.failure, reason: JsFailureReason.sourceError);
    }
    preferences.applySettings(settings);
    _installHost(source);
    await runtime.evaluate(mangayomiPreludeJs, filename: 'mangayomi/prelude.js', cancel: cancel);
    await runtime.evaluate(
      '${utf8.decode(bytes, allowMalformed: true)}\n;void 0;',
      filename: 'mangayomi/source/${binding.sha256.substring(0, 12)}.js',
      cancel: cancel,
    );
    await runtime.evaluate(mangayomiOperationsJs, filename: 'mangayomi/operations.js', cancel: cancel);
    final raw = (await _op('__myOpsLoad', const <Object?>[], cancel))! as Map<String, Object?>;
    final List<SourcePreference> prefs = _decodePreferences(raw['preferences']);
    preferences.seedDefaults(prefs);
    return MangayomiLoadedInfo(
      supportsLatest: raw['supportsLatest'] != false,
      baseUrl: (raw['baseUrl'] as String?) ?? source.baseUrl ?? '',
      headers: _stringMap(raw['headers']),
      preferences: prefs,
    );
  }

  void updateSettings(SettingsSnapshot settings) => preferences.applySettings(settings);

  Future<Map<String, String>> getHeaders(String url, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetHeaders', <Object?>[url], cancel);
    return _stringMap(raw);
  }

  Future<MPages> getPopular(int page, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetPopular', <Object?>[page], cancel);
    return raw is Map<Object?, Object?> ? MPages.fromJson(Map<String, Object?>.from(raw)) : MPages(<MManga>[]);
  }

  Future<MPages> getLatestUpdates(int page, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetLatestUpdates', <Object?>[page], cancel);
    return raw is Map<Object?, Object?> ? MPages.fromJson(Map<String, Object?>.from(raw)) : MPages(<MManga>[]);
  }

  Future<MPages> search(String query, int page, List<Object?> filters, {CancellationToken? cancel}) async {
    final String filtersJson = jsonEncode(filterValuesListToJson(filters));
    final Object? raw = await _op('__myOpsSearch', <Object?>[query, page, filtersJson], cancel);
    return raw is Map<Object?, Object?> ? MPages.fromJson(Map<String, Object?>.from(raw)) : MPages(<MManga>[]);
  }

  Future<MManga> getDetail(String url, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetDetail', <Object?>[url], cancel);
    return raw is Map<Object?, Object?> ? MManga.fromJson(Map<String, Object?>.from(raw)) : MManga();
  }

  Future<List<MPageUrl>> getPageList(String url, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetPageList', <Object?>[url], cancel);
    if (raw is! List<Object?>) return const <MPageUrl>[];
    return <MPageUrl>[for (final Object? item in raw) MPageUrl.fromRaw(item)];
  }

  Future<List<MVideo>> getVideoList(String url, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetVideoList', <Object?>[url], cancel);
    if (raw is! List<Object?>) return const <MVideo>[];
    return <MVideo>[
      for (final Object? item in raw)
        if (item is Map<Object?, Object?>) MVideo.fromJson(Map<String, Object?>.from(item)),
    ];
  }

  Future<String> getHtmlContent(String name, String url, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetHtmlContent', <Object?>[name, url], cancel);
    return raw?.toString() ?? '';
  }

  Future<String> cleanHtmlContent(String html, {CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsCleanHtmlContent', <Object?>[html], cancel);
    return raw?.toString() ?? '';
  }

  Future<List<Object?>> getFilterList({CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetFilterList', const <Object?>[], cancel);
    return raw is List<Object?> ? fromJsonFilterValuesToList(raw) : const <Object?>[];
  }

  Future<List<SourcePreference>> getSourcePreferences({CancellationToken? cancel}) async {
    final Object? raw = await _op('__myOpsGetSourcePreferences', const <Object?>[], cancel);
    return _decodePreferences(raw);
  }

  Future<Object?> _op(String function, List<Object?> args, CancellationToken? cancel) async {
    try {
      final Object? reply = await runtime.call(function, args, cancel: cancel);
      final map = reply! as Map<String, Object?>;
      final failure = map['failure'] as Map<String, Object?>?;
      if (failure != null) {
        final String message = failure['message'] as String? ?? 'unknown failure';
        throw JsRuntimeException(
          SourceFailure.fromJson(<String, Object?>{
            'code': 'source-error',
            ...failure,
            'message': message,
          }),
          reason: JsFailureReason.sourceError,
          stack: failure['stack'] as String?,
        );
      }
      return map['ok'];
    } finally {
      _dom.clear();
    }
  }

  void _installHost(MSource source) {
    final JsContext ctx = runtime.context;
    runtime.installGlobal('__mySource', ctx.fromDart(source.toJson()));

    // Async host bridges (network, webview, extractors, EPUB, HLS proxy).
    runtime.bridge.registerAsync('__myHost.http', (List<Object?> args) async {
      final String method = _strArg(args, 0, fallback: 'GET');
      final String url = _strArg(args, 1);
      final Map<String, String>? headers = _nullableStringMap(_arg(args, 2));
      final Object? body = _arg(args, 3);
      final Object? rawCopy = _arg(args, 4);
      final Map<String, Object?>? reqCopyWith = rawCopy is Map<Object?, Object?>
          ? Map<String, Object?>.from(rawCopy)
          : null;
      final Map<String, Object?> response = await callbacks.http(
        method,
        url,
        headers,
        body,
        reqCopyWith,
        runtime.limits.memoryLimitBytes,
      );
      // Omit raw Uint8List bodyBytes on the JS response map so JSON.stringify
      // matches Mangayomi's Response.toJson() shape cleanly.
      return <String, Object?>{
        for (final MapEntry<String, Object?> e in response.entries)
          if (e.key != 'bodyBytes') e.key: e.value,
      };
    });

    runtime.bridge.registerAsync('__myHost.webview', (List<Object?> args) {
      final String url = _strArg(args, 0);
      final Map<String, String> headers = _stringMap(_arg(args, 1));
      final List<String> scripts = _stringList(_arg(args, 2));
      final int timeoutSeconds = (_arg(args, 3) as num?)?.toInt() ?? 30;
      return callbacks.webview(url, headers, scripts, timeoutSeconds);
    });

    runtime.bridge.registerAsync('__myHost.extract', (List<Object?> args) async {
      final String name = _strArg(args, 0);
      final extractorArgs = _arg(args, 1) is List<Object?> ? _arg(args, 1)! as List<Object?> : const <Object?>[];
      return callbacks.extract(name, extractorArgs);
    });

    runtime.bridge.registerAsync('__myHost.createHlsProxyUrl', (List<Object?> args) {
      return callbacks.createHlsProxyUrl(_strArg(args, 0), _stringMap(_arg(args, 1)));
    });

    runtime.bridge.registerAsync('__myHost.parseEpub', (List<Object?> args) {
      return callbacks.parseEpub(_strArg(args, 0), _strArg(args, 1), _stringMap(_arg(args, 2)));
    });

    runtime.bridge.registerAsync('__myHost.parseEpubChapter', (List<Object?> args) {
      return callbacks.parseEpubChapter(
        _strArg(args, 0),
        _strArg(args, 1),
        _stringMap(_arg(args, 2)),
        _strArg(args, 3),
      );
    });

    // Synchronous preferences bridge.
    _sync('__myHost.prefGet', (JsContext c, List<JsValue> args) {
      final String key = _jsStr(args, 0);
      return c.fromDart(preferences.get(key));
    });
    _sync('__myHost.prefGetString', (JsContext c, List<JsValue> args) {
      return c.string(preferences.getString(_jsStr(args, 0), _jsStr(args, 1)));
    });
    _sync('__myHost.prefSetString', (JsContext c, List<JsValue> args) {
      return c.boolean(preferences.setString(_jsStr(args, 0), _jsStr(args, 1)));
    });

    // Synchronous crypto / unpack / date / text helpers.
    _sync('__myHost.cryptoHandler', (JsContext c, List<JsValue> args) {
      final bool encrypt = args.length > 3 && c.toDart(args[3]) == true;
      return c.string(MangayomiCrypto.cryptoHandler(_jsStr(args, 0), _jsStr(args, 1), _jsStr(args, 2), encrypt));
    });
    _sync('__myHost.encryptAESCryptoJS', (JsContext c, List<JsValue> args) {
      return c.string(MangayomiCrypto.encryptAESCryptoJS(_jsStr(args, 0), _jsStr(args, 1)));
    });
    _sync('__myHost.decryptAESCryptoJS', (JsContext c, List<JsValue> args) {
      return c.string(MangayomiCrypto.decryptAESCryptoJS(_jsStr(args, 0), _jsStr(args, 1)));
    });
    _sync('__myHost.decryptAESGCM', (JsContext c, List<JsValue> args) {
      return c.string(
        MangayomiCrypto.decryptAESGCM(_jsStr(args, 0), _jsStr(args, 1), _jsStr(args, 2), _jsStr(args, 3)),
      );
    });
    _sync('__myHost.deobfuscateJsPassword', (JsContext c, List<JsValue> args) {
      return c.string(MangayomiCrypto.deobfuscateJsPassword(_jsStr(args, 0)));
    });
    _sync('__myHost.unpackJs', (JsContext c, List<JsValue> args) {
      return c.string(MangayomiJsUnpacker.unpackJs(_jsStr(args, 0)));
    });
    _sync('__myHost.unpackJsAndCombine', (JsContext c, List<JsValue> args) {
      return c.string(MangayomiJsUnpacker.unpackJsAndCombine(_jsStr(args, 0)));
    });
    _sync('__myHost.parseDates', (JsContext c, List<JsValue> args) {
      final Object? rawList = args.isNotEmpty ? c.toDart(args[0]) : const <Object?>[];
      final List<Object?> values = rawList is List<Object?> ? rawList : <Object?>[rawList];
      return c.fromDart(MangayomiDateParser.parseDates(values, _jsStr(args, 1), _jsStr(args, 2)));
    });
    _sync('__myHost.getUrlWithoutDomain', (JsContext c, List<JsValue> args) {
      return c.string(MangayomiTextHelpers.getUrlWithoutDomain(_jsStr(args, 0)));
    });
    _sync('__myHost.getMapValue', (JsContext c, List<JsValue> args) {
      final bool encode = args.length > 2 && c.toDart(args[2]) == true;
      return c.string(MangayomiTextHelpers.getMapValue(_jsStr(args, 0), _jsStr(args, 1), encode: encode));
    });
    _sync('__myHost.parseStatus', (JsContext c, List<JsValue> args) {
      final Object? raw = args.length > 1 ? c.toDart(args[1]) : const <Object?>[];
      final MStatus status = MangayomiTextHelpers.parseStatus(
        _jsStr(args, 0),
        raw is List<Object?> ? raw : const <Object?>[],
      );
      return c.fromDart(status.index);
    });
    _sync('__myHost.regExp', (JsContext c, List<JsValue> args) {
      final int type = args.length > 3 ? ((c.toDart(args[3]) as num?)?.toInt() ?? 0) : 0;
      final int group = args.length > 4 ? ((c.toDart(args[4]) as num?)?.toInt() ?? 0) : 0;
      return c.string(MangayomiTextHelpers.regExp(_jsStr(args, 0), _jsStr(args, 1), _jsStr(args, 2), type, group));
    });
    _sync('__myHost.sortMapList', (JsContext c, List<JsValue> args) {
      final Object? raw = args.isNotEmpty ? c.toDart(args[0]) : const <Object?>[];
      final int type = args.length > 2 ? ((c.toDart(args[2]) as num?)?.toInt() ?? 0) : 0;
      return c.fromDart(
        MangayomiTextHelpers.sortMapList(raw is List<Object?> ? raw : const <Object?>[], _jsStr(args, 1), type),
      );
    });

    // Synchronous DOM + XPath bridge.
    _installDomBridge();
  }

  void _installDomBridge() {
    _sync('__myDom.clear', (JsContext c, List<JsValue> args) {
      _dom.clear();
      return c.undefined();
    });
    _sync('__myDom.docElement', (JsContext c, List<JsValue> args) {
      final doc = MDocument.parse(_jsStr(args, 0));
      final MElement? el = switch (_jsStr(args, 1)) {
        'body' => doc.body,
        'documentElement' => doc.documentElement,
        'head' => doc.head,
        _ => doc.parent,
      };
      return c.fromDart(_dom.store(el));
    });
    _sync('__myDom.docString', (JsContext c, List<JsValue> args) {
      final doc = MDocument.parse(_jsStr(args, 0));
      return c.string(_jsStr(args, 1) == 'text' ? doc.text : doc.outerHtml);
    });
    _sync('__myDom.docSelectFirst', (JsContext c, List<JsValue> args) {
      final doc = MDocument.parse(_jsStr(args, 0));
      return c.fromDart(_dom.store(doc.selectFirst(_jsStr(args, 1))));
    });
    _sync('__myDom.docSelect', (JsContext c, List<JsValue> args) {
      final doc = MDocument.parse(_jsStr(args, 0));
      final keys = <int>[for (final MElement e in doc.select(_jsStr(args, 1))) _dom.store(e)];
      return c.fromDart(keys);
    });
    _sync('__myDom.docXpath', (JsContext c, List<JsValue> args) {
      return c.fromDart(MDocument.parse(_jsStr(args, 0)).xpath(_jsStr(args, 1)));
    });
    _sync('__myDom.docXpathFirst', (JsContext c, List<JsValue> args) {
      return c.string(MDocument.parse(_jsStr(args, 0)).xpathFirst(_jsStr(args, 1)));
    });
    _sync('__myDom.docBy', (JsContext c, List<JsValue> args) {
      final doc = MDocument.parse(_jsStr(args, 0));
      final String name = _jsStr(args, 2);
      final List<MElement> list = switch (_jsStr(args, 1)) {
        'children' => doc.children,
        'getElementsByTagName' => doc.getElementsByTagName(name),
        _ => doc.getElementsByClassName(name),
      };
      return c.fromDart(<int>[for (final MElement e in list) _dom.store(e)]);
    });
    _sync('__myDom.docById', (JsContext c, List<JsValue> args) {
      return c.fromDart(_dom.store(MDocument.parse(_jsStr(args, 0)).getElementById(_jsStr(args, 1))));
    });
    _sync('__myDom.docAttr', (JsContext c, List<JsValue> args) {
      return c.string(MDocument.parse(_jsStr(args, 0)).attr(_jsStr(args, 1)));
    });
    _sync('__myDom.docHasAttr', (JsContext c, List<JsValue> args) {
      return c.boolean(MDocument.parse(_jsStr(args, 0)).hasAttr(_jsStr(args, 1)));
    });

    _sync('__myDom.eleString', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      final String value = switch (_jsStr(args, 0)) {
        'text' => el?.text ?? '',
        'innerHtml' => el?.innerHtml ?? '',
        'outerHtml' => el?.outerHtml ?? '',
        'className' => el?.className ?? '',
        'localName' => el?.localName ?? '',
        'namespaceUri' => el?.namespaceUri ?? '',
        'getSrc' => el?.getSrc ?? '',
        'getImg' => el?.getImg ?? '',
        'getHref' => el?.getHref ?? '',
        _ => el?.getDataSrc ?? '',
      };
      return c.string(value);
    });
    _sync('__myDom.eleSibling', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      final MElement? next = switch (_jsStr(args, 0)) {
        'parent' => el?.parent,
        'nextElementSibling' => el?.nextElementSibling,
        _ => el?.previousElementSibling,
      };
      return c.fromDart(_dom.store(next));
    });
    _sync('__myDom.eleBy', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 2));
      final String name = _jsStr(args, 1);
      final List<MElement> list = switch (_jsStr(args, 0)) {
        'children' => el?.children ?? const <MElement>[],
        'getElementsByTagName' => el?.getElementsByTagName(name) ?? const <MElement>[],
        _ => el?.getElementsByClassName(name) ?? const <MElement>[],
      };
      return c.fromDart(<int>[for (final MElement e in list) _dom.store(e)]);
    });
    _sync('__myDom.eleSelectFirst', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      return c.fromDart(_dom.store(el?.selectFirst(_jsStr(args, 0))));
    });
    _sync('__myDom.eleSelect', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      final List<MElement> list = el?.select(_jsStr(args, 0)) ?? const <MElement>[];
      return c.fromDart(<int>[for (final MElement e in list) _dom.store(e)]);
    });
    _sync('__myDom.eleAttr', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      return c.string(el?.attr(_jsStr(args, 0)) ?? '');
    });
    _sync('__myDom.eleHasAttr', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      return c.boolean(el?.hasAttr(_jsStr(args, 0)) ?? false);
    });
    _sync('__myDom.eleXpath', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      return c.fromDart(el?.xpath(_jsStr(args, 0)) ?? const <String>[]);
    });
    _sync('__myDom.eleXpathFirst', (JsContext c, List<JsValue> args) {
      final MElement? el = _dom.get(_jsInt(c, args, 1));
      return c.string(el?.xpathFirst(_jsStr(args, 0)) ?? '');
    });
  }

  void _sync(String path, JsValue Function(JsContext c, List<JsValue> args) fn) {
    runtime.installGlobal(
      path,
      runtime.context.newHostFunction(
        path.split('.').last,
        (JsContext c, JsValue self, List<JsValue> args) => fn(c, args),
      ),
    );
  }

  static Object? _arg(List<Object?> args, int index) => index < args.length ? args[index] : null;
  static String _strArg(List<Object?> args, int index, {String fallback = ''}) =>
      _arg(args, index)?.toString() ?? fallback;
  static String _jsStr(List<JsValue> args, int index) => index < args.length ? args[index].toDartString() : '';
  static int _jsInt(JsContext c, List<JsValue> args, int index) =>
      index < args.length ? ((c.toDart(args[index]) as num?)?.toInt() ?? 0) : 0;

  static Map<String, String> _stringMap(Object? raw) {
    if (raw is! Map<Object?, Object?>) return const <String, String>{};
    return <String, String>{
      for (final MapEntry<Object?, Object?> e in raw.entries)
        if (e.key != null && e.value != null) '${e.key}': '${e.value}',
    };
  }

  static Map<String, String>? _nullableStringMap(Object? raw) {
    if (raw is! Map<Object?, Object?>) return null;
    return _stringMap(raw);
  }

  static List<String> _stringList(Object? raw) =>
      raw is List<Object?> ? <String>[for (final Object? e in raw) '$e'] : const <String>[];

  static List<SourcePreference> _decodePreferences(Object? raw) {
    if (raw is! List<Object?>) return const <SourcePreference>[];
    return <SourcePreference>[
      for (final Object? item in raw)
        if (item is Map<Object?, Object?>) SourcePreference.fromJson(Map<String, Object?>.from(item)),
    ];
  }
}
