import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_host_bridge.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_plugin_base.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aix_parser.dart';
import 'package:aidoku_plugin_loader/src/models/chapter.dart';
import 'package:aidoku_plugin_loader/src/models/filter.dart';
import 'package:aidoku_plugin_loader/src/models/filter_info.dart';
import 'package:aidoku_plugin_loader/src/models/manga.dart';
import 'package:aidoku_plugin_loader/src/models/page.dart';
import 'package:aidoku_plugin_loader/src/models/setting_item.dart';
import 'package:aidoku_plugin_loader/src/models/source_info.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_isolate.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_semaphore_io.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_shared_state_io.dart';
import 'package:http/http.dart' as http;
import 'package:wasm_runner/wasm_runner.dart';

/// A loaded Aidoku WASM source plugin (native implementation).
///
/// WASM executes in a long-running background [Isolate]. When a host import
/// requires async work (HTTP, sleep), the WASM isolate thread blocks via a
/// POSIX/Win32 semaphore while the main isolate performs the async operation.
final class AidokuPlugin extends AidokuPluginBase {
  AidokuPlugin._({
    required this._isolate,
    required this._wasmCmdPort,
    required this._asyncPort,
    required this._semaphore,
    required this._sharedState,
    required super.sourceInfo,
    required super.settings,
    required super.filterDefinitions,
    required http.Client httpClient,
    required this._exit,
    void Function(String line)? onLog,
  }) {
    _bridge = AidokuAsyncBridge(
      semaphore: _semaphore,
      sharedState: _sharedState,
      httpClient: httpClient,
      onPartialResult: emitPartialResult,
      onLog: onLog,
    );
  }

  final Isolate _isolate;
  final SendPort _wasmCmdPort;
  final ReceivePort _asyncPort;
  final WasmSemaphore _semaphore;
  final WasmSharedState _sharedState;
  late final AidokuAsyncBridge _bridge;
  bool _disposed = false;

  static const Duration _disposeShutdownTimeout = Duration(seconds: 5);
  static const Duration _disposeKillGrace = Duration(milliseconds: 500);

  /// Clamps a plugin-requested sleep duration (in seconds) into `[0, 30]`,
  /// treating non-finite or negative values as `0`.
  static int clampSleepSeconds(num seconds) => AidokuAsyncBridge.clampSleepSeconds(seconds);

  // Shared HTTP client reused for every plugin that is not given its own.
  static final http.Client _sharedHttpClient = http.Client();

  // Completes when the WASM isolate exits, for any reason (shutdown, an
  // uncaught error, or a kill). Every reply wait races it, so a dead isolate
  // fails the call instead of leaving `port.first` waiting forever.
  final AidokuIsolateExit _exit;

  // ---------------------------------------------------------------------------
  // Factory
  // ---------------------------------------------------------------------------

  /// Load a plugin from raw .aix file bytes.
  ///
  /// [httpClient] replaces the shared client used for the plugin's network
  /// requests (for example a capture-replay client in tests). The caller owns
  /// it; [dispose] does not close it.
  static Future<AidokuPlugin> fromAix(
    Uint8List aixBytes, {
    Map<String, dynamic>? defaults,
    http.Client? httpClient,
    void Function(String line)? onLog,
  }) async {
    final AixBundle bundle = AixParser.parse(aixBytes);
    final String sourceId = bundle.sourceInfo.id;
    final Map<String, Object> initialDefaults = buildAidokuInitialDefaults(bundle, defaults);

    final WasmSemaphore semaphore = WasmSemaphore.create();
    final sharedState = WasmSharedState();

    // asyncPort: receives WasmHttpMsg / WasmSleepMsg from the WASM isolate.
    final asyncPort = ReceivePort();
    // handshakePort: receives the WASM isolate's command port on startup.
    final handshakePort = ReceivePort();

    // One port for both notifications keeps them ordered: an uncaught error
    // is delivered before the exit that it causes.
    final exit = AidokuIsolateExit();
    Isolate? isolate;
    final SendPort wasmCmdPort;
    try {
      isolate = await Isolate.spawn(
        wasmIsolateMain,
        WasmIsolateInit(
          handshakePort: handshakePort.sendPort,
          asyncPort: asyncPort.sendPort,
          wasmBytes: bundle.wasmBytes,
          semaphoreAddress: semaphore.address,
          resultSlotAddress: sharedState.resultSlotAddress,
          statusSlotAddress: sharedState.statusSlotAddress,
          bufferPtrSlotAddress: sharedState.bufferPtrSlotAddress,
          bufferLenSlotAddress: sharedState.bufferLenSlotAddress,
          headersPtrSlotAddress: sharedState.headersPtrSlotAddress,
          headersLenSlotAddress: sharedState.headersLenSlotAddress,
          sourceId: sourceId,
          initialDefaults: initialDefaults,
        ),
        onExit: exit.port.sendPort,
        onError: exit.port.sendPort,
      );

      wasmCmdPort = await exit.race(handshakePort, 'start') as SendPort;
    } on Object {
      if (isolate != null) {
        isolate.kill(priority: Isolate.immediate);
        await exit.exited.timeout(_disposeKillGrace, onTimeout: () {});
      }
      handshakePort.close();
      asyncPort.close();
      if (isolate == null || exit.isExited) {
        exit.close();
        semaphore.dispose();
        sharedState.dispose();
      } else {
        unawaited(
          exit.exited.whenComplete(() {
            exit.close();
            semaphore.dispose();
            sharedState.dispose();
          }),
        );
      }
      rethrow;
    }

    final plugin = AidokuPlugin._(
      isolate: isolate,
      wasmCmdPort: wasmCmdPort,
      asyncPort: asyncPort,
      semaphore: semaphore,
      sharedState: sharedState,
      sourceInfo: bundle.sourceInfo,
      settings: bundle.settings ?? const <SettingItem>[],
      filterDefinitions: bundle.filters ?? const <FilterInfo>[],
      httpClient: httpClient ?? _sharedHttpClient,
      exit: exit,
      onLog: onLog,
    );

    asyncPort.listen((Object? msg) {
      unawaited(plugin._bridge.handleMessage(msg));
    });

    return plugin;
  }

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  /// Search for manga on this source. [page] is 1-based.
  ///
  /// Throws [Exception] if the WASM plugin encounters a fatal error (e.g. trap).
  Future<MangaPageResult> searchManga(
    String query,
    int page, {
    List<FilterValue> filters = const <FilterValue>[],
  }) async {
    final (
      Uint8List? data,
      String? error,
      List<String> warnings,
    ) = await _sendReply<(Uint8List?, String?, List<String>)>(
      'WasmSearchCmd',
      (SendPort replyPort) => WasmSearchCmd(
        queryBytes: Uint8List.fromList(utf8.encode(query)),
        page: page,
        filtersBytes: encodeFilters(filters),
        replyPort: replyPort,
      ),
    );
    addWarnings(warnings);
    if (error != null) throw WasmRuntimeException(error);
    return decodeSearchPageOrEmpty(data);
  }

  /// Fetch updated manga details. Returns null on error or no data.
  Future<Manga?> getMangaDetails(String key, {bool includeChapters = false}) async {
    final (
      Uint8List? data,
      String? error,
      List<String> warnings,
    ) = await _sendReply<(Uint8List?, String?, List<String>)>(
      'WasmMangaDetailsCmd',
      (SendPort replyPort) => WasmMangaDetailsCmd(
        keyBytes: Uint8List.fromList(utf8.encode(key)),
        replyPort: replyPort,
        includeChapters: includeChapters,
      ),
    );
    addWarnings(warnings);
    if (error != null) throw WasmRuntimeException(error);
    return decodeMangaOrNull(data);
  }

  /// Fetch page image URLs for a chapter.
  Future<List<Page>> getPageList(Manga manga, Chapter chapter) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmPageListCmd',
      (SendPort replyPort) => WasmPageListCmd(
        mangaBytes: encodeManga(manga),
        chapterBytes: encodeChapter(chapter),
        replyPort: replyPort,
      ),
    );
    return decodePageListOrEmpty(data);
  }

  /// Browse manga listing (page is 1-based, listing selects the source's listing).
  Future<MangaPageResult> getMangaList(int page, {SourceListing? listing}) async {
    final Uint8List? listingBytes = listing != null
        ? encodeListing(AidokuListing(id: listing.id, name: listing.name, kind: listing.kind))
        : null;
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmMangaListCmd',
      (SendPort replyPort) => WasmMangaListCmd(listingBytes: listingBytes, page: page, replyPort: replyPort),
    );
    return decodeSearchPageOrEmpty(data);
  }

  /// Alternate cover URLs for a manga from `get_alternate_covers`.
  Future<List<String>> getAlternateCovers(Manga manga) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmAlternateCoversCmd',
      (SendPort replyPort) => WasmAlternateCoversCmd(mangaBytes: encodeManga(manga), replyPort: replyPort),
    );
    return data == null ? const <String>[] : decodeStringVecResult(data);
  }

  /// Custom image request for a URL from `get_image_request`.
  Future<ImageRequest?> getImageRequest(String url, {Map<String, String>? context}) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmImageRequestCmd',
      (SendPort replyPort) => WasmImageRequestCmd(
        urlBytes: encodeStringBytes(url),
        contextBytes: encodeOptionalStringMap(context),
        replyPort: replyPort,
      ),
    );
    return data == null ? null : decodeImageRequestResult(data);
  }

  /// Page description string from `get_page_description`.
  Future<String?> getPageDescription(Page page) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmPageDescriptionCmd',
      (SendPort replyPort) => WasmPageDescriptionCmd(pageBytes: encodePage(page), replyPort: replyPort),
    );
    return data == null ? null : decodeStringResult(data);
  }

  /// Process a page image (e.g. descramble) via `process_page_image`.
  ///
  /// Returns standard image bytes (PNG/JPEG/WebP) usable with `Image.memory()`
  /// or `package:image`.
  Future<Uint8List?> processPageImage(Uint8List imageBytes, {Map<String, String>? context}) => _sendReply<Uint8List?>(
    'WasmProcessPageImageCmd',
    (SendPort replyPort) => WasmProcessPageImageCmd(
      imageBytes: encodeImageResponse(imageBytes),
      contextBytes: encodeOptionalStringMap(context),
      replyPort: replyPort,
    ),
  );

  /// Deliver a notification string to the plugin via `handle_notification`.
  Future<void> handleNotification(String notification) => _sendReply<Object?>(
    'WasmNotificationCmd',
    (SendPort replyPort) => WasmNotificationCmd(notifBytes: encodeStringBytes(notification), replyPort: replyPort),
  );

  /// Handle a deep link URL via `handle_deep_link`.
  Future<DeepLinkResult?> handleDeepLink(String url) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmDeepLinkCmd',
      (SendPort replyPort) => WasmDeepLinkCmd(urlBytes: encodeStringBytes(url), replyPort: replyPort),
    );
    return data == null ? null : decodeDeepLinkResultFromBytes(data);
  }

  /// Perform basic (username/password) login via `handle_basic_login`.
  Future<bool> handleBasicLogin(String key, String username, String password) async {
    final Object? result = await _sendReply<Object?>(
      'WasmBasicLoginCmd',
      (SendPort replyPort) => WasmBasicLoginCmd(
        keyBytes: encodeStringBytes(key),
        usernameBytes: encodeStringBytes(username),
        passwordBytes: encodeStringBytes(password),
        replyPort: replyPort,
      ),
    );
    return result is bool && result;
  }

  /// Perform web (cookie) login via `handle_web_login`.
  Future<bool> handleWebLogin(String key, Map<String, String> cookies) async {
    final Object? result = await _sendReply<Object?>(
      'WasmWebLoginCmd',
      (SendPort replyPort) => WasmWebLoginCmd(
        keyBytes: encodeStringBytes(key),
        cookiesBytes: encodeStringMap(cookies),
        replyPort: replyPort,
      ),
    );
    return result is bool && result;
  }

  /// Migrate a manga key via `handle_key_migration`.
  Future<String?> handleMangaMigration(String key) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmMangaMigrationCmd',
      (SendPort replyPort) => WasmMangaMigrationCmd(keyBytes: encodeStringBytes(key), replyPort: replyPort),
    );
    return data == null ? null : decodeStringResult(data);
  }

  /// Migrate a chapter key via `handle_key_migration`.
  Future<String?> handleChapterMigration(String mangaKey, String chapterKey) async {
    final Uint8List? data = await _sendReply<Uint8List?>(
      'WasmChapterMigrationCmd',
      (SendPort replyPort) => WasmChapterMigrationCmd(
        mangaKeyBytes: encodeStringBytes(mangaKey),
        chapterKeyBytes: encodeStringBytes(chapterKey),
        replyPort: replyPort,
      ),
    );
    return data == null ? null : decodeStringResult(data);
  }

  /// Shut down the WASM background isolate and free native resources once the
  /// isolate exits. Native semaphore and shared-state memory are never freed
  /// while the worker isolate is still alive. Idempotent.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _bridge.dispose();

    _wasmCmdPort.send(const WasmShutdownCmd());
    // Fail in-flight and subsequent calls immediately without closing the exit
    // listener yet, so we only free native memory once the isolate has stopped.
    _exit.failPendingCalls();
    closePartialResults();

    var cleaned = false;
    void cleanupNative() {
      if (cleaned) return;
      cleaned = true;
      _exit.close();
      _asyncPort.close();
      _semaphore.dispose();
      _sharedState.dispose();
    }

    if (_exit.isExited) {
      cleanupNative();
      return;
    }

    final timer = Timer(_disposeShutdownTimeout, () {
      if (!_exit.isExited) {
        _isolate.kill(priority: Isolate.immediate);
      }
    });
    unawaited(
      _exit.exited.whenComplete(() {
        timer.cancel();
        cleanupNative();
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // Internal
  // ---------------------------------------------------------------------------

  Future<T> _sendReply<T>(String label, Object Function(SendPort replyPort) buildCmd) async {
    final port = ReceivePort();
    try {
      _wasmCmdPort.send(buildCmd(port.sendPort));
      return await _exit.race(port, label) as T;
    } finally {
      port.close();
    }
  }

  @override
  Future<Uint8List?> rawGet(String funcName) =>
      _sendReply<Uint8List?>(funcName, (SendPort replyPort) => WasmRawGetCmd(funcName: funcName, replyPort: replyPort));
}
