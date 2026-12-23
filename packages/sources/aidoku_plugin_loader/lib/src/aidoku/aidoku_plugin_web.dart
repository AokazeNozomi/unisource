import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_plugin_base.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aix_parser.dart';
import 'package:aidoku_plugin_loader/src/models/chapter.dart';
import 'package:aidoku_plugin_loader/src/models/filter.dart';
import 'package:aidoku_plugin_loader/src/models/filter_info.dart';
import 'package:aidoku_plugin_loader/src/models/manga.dart';
import 'package:aidoku_plugin_loader/src/models/page.dart';
import 'package:aidoku_plugin_loader/src/models/setting_item.dart';
import 'package:aidoku_plugin_loader/src/models/source_info.dart';
import 'package:aidoku_plugin_loader/src/web/wasm_worker_isolate.dart';
import 'package:http/http.dart' as http;

/// A loaded Aidoku WASM source plugin (web implementation).
///
/// WASM executes in a Dart isolate (web worker) where synchronous XMLHttpRequest
/// is allowed, enabling HTTP host imports (`net::send`) to work. Communication
/// between the main thread and the worker uses [SendPort]/[ReceivePort].
final class AidokuPlugin extends AidokuPluginBase {
  AidokuPlugin._({
    required this._cmdPort,
    required this._mainPort,
    required super.sourceInfo,
    required super.settings,
    required super.filterDefinitions,
  });

  final SendPort _cmdPort;
  final ReceivePort _mainPort;

  /// Pending call completers, keyed by call ID.
  final Map<int, Completer<_WorkerResult>> _pending = <int, Completer<_WorkerResult>>{};
  int _nextCallId = 1;

  // ---------------------------------------------------------------------------
  // Factory
  // ---------------------------------------------------------------------------

  /// Load a plugin from raw .aix file bytes.
  ///
  /// [httpClient] exists for API parity with the native implementation. On the
  /// web, plugin requests are synchronous XHRs made inside the worker, so an
  /// injected client cannot serve them; passing one throws [UnsupportedError].
  static Future<AidokuPlugin> fromAix(
    Uint8List aixBytes, {
    Map<String, dynamic>? defaults,
    http.Client? httpClient,
    void Function(String line)? onLog,
  }) async {
    if (httpClient != null) {
      throw UnsupportedError('AidokuPlugin.fromAix(httpClient:) is not supported on the web');
    }
    final AixBundle bundle = AixParser.parse(aixBytes);
    final String sourceId = bundle.sourceInfo.id;
    final Map<String, Object> initialDefaults = buildAidokuInitialDefaults(bundle, defaults);

    final mainPort = ReceivePort();
    await Isolate.spawn(
      wasmWorkerMain,
      <String, Object?>{
        'mainPort': mainPort.sendPort,
        'wasmBytes': bundle.wasmBytes,
        'sourceId': sourceId,
        'defaults': initialDefaults,
      },
    );

    final readyCompleter = Completer<SendPort>();
    late final AidokuPlugin plugin;

    mainPort.listen((Object? rawMsg) {
      final msg = rawMsg! as Map<String, Object?>;
      final type = msg['type']! as String;

      if (type == 'ready') {
        readyCompleter.complete(msg['cmdPort']! as SendPort);
        return;
      }

      if (type == 'error' && !readyCompleter.isCompleted) {
        readyCompleter.completeError(Exception(msg['message'] as String?));
        return;
      }

      if (type == 'result') {
        final id = msg['id']! as int;
        final Completer<_WorkerResult>? completer = plugin._pending.remove(id);
        if (completer == null) return;

        final data = msg['data'] as Uint8List?;
        final int returnValue = (msg['returnValue'] as int?) ?? 0;
        final List<String> warnings = (msg['warnings'] as List<Object?>?)?.cast<String>() ?? const <String>[];
        plugin.addWarnings(warnings);

        completer.complete(_WorkerResult(data: data, returnValue: returnValue));
      } else if (type == 'partial_result') {
        final bytes = msg['data'] as Uint8List?;
        if (bytes != null) {
          final HomePartialResult? decoded = decodeHomePartialResultFromBytes(bytes);
          if (decoded != null) plugin.emitPartialResult(decoded);
        }
      } else if (type == 'log') {
        final message = msg['message'] as String?;
        if (message != null) onLog?.call(message);
      }
    });

    final SendPort cmdPort = await readyCompleter.future;

    return plugin = AidokuPlugin._(
      cmdPort: cmdPort,
      mainPort: mainPort,
      sourceInfo: bundle.sourceInfo,
      settings: bundle.settings ?? const <SettingItem>[],
      filterDefinitions: bundle.filters ?? const <FilterInfo>[],
    );
  }

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// Search for manga on this source. [page] is 1-based.
  Future<MangaPageResult> searchManga(
    String query,
    int page, {
    List<FilterValue> filters = const <FilterValue>[],
  }) async {
    final _WorkerResult result = await _call(
      'get_search_manga_list',
      rids: <Uint8List>[
        Uint8List.fromList(utf8.encode(query)),
        encodeFilters(filters),
      ],
      args: <Object?>[null, page, null],
    );
    return decodeSearchPageOrEmpty(result.data);
  }

  /// Fetch updated manga details. Returns null on error or no data.
  Future<Manga?> getMangaDetails(String key, {bool includeChapters = false}) async {
    final _WorkerResult result = await _call(
      'get_manga_update',
      rids: <Uint8List>[encodeMangaKey(key)],
      args: <Object?>[null, 1, if (includeChapters) 1 else 0],
    );
    return decodeMangaOrNull(result.data);
  }

  /// Fetch page image URLs for a chapter.
  Future<List<Page>> getPageList(Manga manga, Chapter chapter) async {
    final _WorkerResult result = await _call(
      'get_page_list',
      rids: <Uint8List>[encodeManga(manga), encodeChapter(chapter)],
      args: <Object?>[null, null],
    );
    return decodePageListOrEmpty(result.data);
  }

  /// Browse manga listing (page is 1-based, listing selects the source's listing).
  Future<MangaPageResult> getMangaList(int page, {SourceListing? listing}) async {
    Uint8List? data;

    if (listing != null) {
      final _WorkerResult result = await _call(
        'get_manga_list',
        rids: <Uint8List>[
          encodeListing(AidokuListing(id: listing.id, name: listing.name, kind: listing.kind)),
        ],
        args: <Object?>[null, page],
      );
      data = result.data;
    }

    if (data == null) {
      final _WorkerResult result = await _call(
        'get_search_manga_list',
        rids: <Uint8List>[
          Uint8List(0),
          Uint8List.fromList(<int>[0]),
        ],
        args: <Object?>[null, page, null],
      );
      data = result.data;
    }

    return decodeSearchPageOrEmpty(data);
  }

  /// Alternate cover URLs for a manga from `get_alternate_covers`.
  Future<List<String>> getAlternateCovers(Manga manga) async {
    final _WorkerResult result = await _call(
      'get_alternate_covers',
      rids: <Uint8List>[encodeManga(manga)],
      args: <Object?>[null],
    );
    return result.data == null ? const <String>[] : decodeStringVecResult(result.data!);
  }

  /// Custom image request for a URL from `get_image_request`.
  Future<ImageRequest?> getImageRequest(String url, {Map<String, String>? context}) async {
    final _WorkerResult result = await _call(
      'get_image_request',
      rids: <Uint8List>[encodeStringBytes(url), encodeOptionalStringMap(context)],
      args: <Object?>[null, null],
    );
    return result.data == null ? null : decodeImageRequestResult(result.data!);
  }

  /// Page description string from `get_page_description`.
  Future<String?> getPageDescription(Page page) async {
    final _WorkerResult result = await _call(
      'get_page_description',
      rids: <Uint8List>[encodePage(page)],
      args: <Object?>[null],
    );
    return result.data == null ? null : decodeStringResult(result.data!);
  }

  /// Process a page image (e.g. descramble) via `process_page_image`.
  Future<Uint8List?> processPageImage(Uint8List imageBytes, {Map<String, String>? context}) async {
    final _WorkerResult result = await _call(
      'process_page_image',
      rids: <Uint8List>[encodeImageResponse(imageBytes), encodeOptionalStringMap(context)],
      args: <Object?>[null, null],
    );
    return result.data;
  }

  /// Deliver a notification string to the plugin via `handle_notification`.
  Future<void> handleNotification(String notification) async {
    await _call(
      'handle_notification',
      rids: <Uint8List>[encodeStringBytes(notification)],
      args: <Object?>[null],
      returnType: 'void',
    );
  }

  /// Handle a deep link URL via `handle_deep_link`.
  Future<DeepLinkResult?> handleDeepLink(String url) async {
    final _WorkerResult result = await _call(
      'handle_deep_link',
      rids: <Uint8List>[encodeStringBytes(url)],
      args: <Object?>[null],
    );
    return result.data == null ? null : decodeDeepLinkResultFromBytes(result.data!);
  }

  /// Perform basic (username/password) login via `handle_basic_login`.
  Future<bool> handleBasicLogin(String key, String username, String password) async {
    final _WorkerResult result = await _call(
      'handle_basic_login',
      rids: <Uint8List>[encodeStringBytes(key), encodeStringBytes(username), encodeStringBytes(password)],
      args: <Object?>[null, null, null],
      returnType: 'bool',
    );
    return result.returnValue >= 0;
  }

  /// Perform web (cookie) login via `handle_web_login`.
  Future<bool> handleWebLogin(String key, Map<String, String> cookies) async {
    final _WorkerResult result = await _call(
      'handle_web_login',
      rids: <Uint8List>[encodeStringBytes(key), encodeStringMap(cookies)],
      args: <Object?>[null, null],
      returnType: 'bool',
    );
    return result.returnValue >= 0;
  }

  /// Migrate a manga key via `handle_key_migration`.
  Future<String?> handleMangaMigration(String key) async {
    final _WorkerResult result = await _call(
      'handle_key_migration',
      rids: <Uint8List>[encodeStringBytes(key)],
      args: <Object?>[null, -1],
    );
    return result.data == null ? null : decodeStringResult(result.data!);
  }

  /// Migrate a chapter key via `handle_key_migration`.
  Future<String?> handleChapterMigration(String mangaKey, String chapterKey) async {
    final _WorkerResult result = await _call(
      'handle_key_migration',
      rids: <Uint8List>[encodeStringBytes(mangaKey), encodeStringBytes(chapterKey)],
      args: <Object?>[null, null],
    );
    return result.data == null ? null : decodeStringResult(result.data!);
  }

  /// Shut down the worker isolate.
  void dispose() {
    _cmdPort.send(<String, Object?>{'type': 'shutdown'});
    _mainPort.close();
    closePartialResults();
    for (final Completer<_WorkerResult> completer in _pending.values) {
      if (!completer.isCompleted) completer.complete(const _WorkerResult());
    }
    _pending.clear();
  }

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  Future<_WorkerResult> _call(
    String exportName, {
    List<Uint8List> rids = const <Uint8List>[],
    List<Object?> args = const <Object?>[],
    String? returnType,
  }) async {
    final int id = _nextCallId++;
    final completer = Completer<_WorkerResult>();
    _pending[id] = completer;

    _cmdPort.send(<String, Object?>{
      'type': 'call',
      'id': id,
      'export': exportName,
      'rids': rids,
      'args': args,
      if (returnType != null) 'returnType': returnType,
    });

    return completer.future;
  }

  @override
  Future<Uint8List?> rawGet(String funcName) async => (await _call(funcName)).data;
}

class _WorkerResult {
  const _WorkerResult({this.data, this.returnValue = 0});
  final Uint8List? data;
  final int returnValue;
}
