import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_isolate_exited_exception.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_plugin_base.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_user_agent.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aix_parser.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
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
    required this._httpClient,
    required this._exit,
    this._onLog,
  });

  final Isolate _isolate;
  final SendPort _wasmCmdPort;
  final ReceivePort _asyncPort;
  final WasmSemaphore _semaphore;
  final WasmSharedState _sharedState;
  final void Function(String line)? _onLog;
  bool _disposed = false;
  final Completer<void> _disposeCompleter = Completer<void>();
  final Set<Timer> _activeTimers = <Timer>{};
  final Set<void Function()> _pendingWakeups = <void Function()>{};

  static const int _maxHttpResponseBytes = 32 * 1024 * 1024;
  static const int _maxSleepSeconds = 30;
  static const Duration _disposeShutdownTimeout = Duration(seconds: 5);
  static const Duration _disposeKillGrace = Duration(milliseconds: 500);

  /// Clamps a plugin-requested sleep duration (in seconds) into `[0, 30]`,
  /// treating non-finite or negative values as `0`.
  static int clampSleepSeconds(num seconds) {
    if (!seconds.isFinite || seconds <= 0) return 0;
    if (seconds >= _maxSleepSeconds) return _maxSleepSeconds;
    return seconds.toInt().clamp(0, _maxSleepSeconds);
  }

  RateLimiter? _rateLimiter;

  // Shared HTTP client reused for every plugin that is not given its own.
  static final http.Client _sharedHttpClient = http.Client();

  // HTTP client used for this plugin's `net::send` requests.
  final http.Client _httpClient;

  // Completes when the WASM isolate exits, for any reason (shutdown, an
  // uncaught error, or a kill). Every reply wait races it, so a dead isolate
  // fails the call instead of leaving `port.first` waiting forever.
  final _IsolateExit _exit;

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
    final exit = _IsolateExit();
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

    asyncPort.listen((Object? msg) async {
      try {
        if (msg is WasmHttpMsg) {
          await plugin._handleHttpMsg(msg);
        } else if (msg is WasmSleepMsg) {
          await plugin._handleSleepMsg(msg);
        } else if (msg is WasmLogMsg) {
          final line = msg.stackTrace.isEmpty ? '[wasm] ${msg.message}' : '[wasm] ${msg.message}\n${msg.stackTrace}';
          plugin._onLog?.call(line);
        } else if (msg is WasmRateLimitMsg) {
          plugin._rateLimiter = RateLimiter(
            RateLimitConfig(permits: msg.permits, periodMs: msg.periodMs),
          );
        } else if (msg is WasmPartialResultMsg) {
          final HomePartialResult? decoded = decodeHomePartialResultFromBytes(msg.data);
          if (decoded != null) plugin.emitPartialResult(decoded);
        }
      } on Object catch (e, st) {
        plugin._onLog?.call('[wasm/async] unhandled error: $e\n$st');
      }
    });

    return plugin;
  }

  Future<void> _waitCancellable(Duration duration) {
    if (_disposed || duration <= Duration.zero) return Future<void>.value();
    final completer = Completer<void>();
    late final Timer timer;
    void finish() {
      _activeTimers.remove(timer);
      _pendingWakeups.remove(finish);
      if (timer.isActive) timer.cancel();
      if (!completer.isCompleted) completer.complete();
    }

    timer = Timer(duration, finish);
    _activeTimers.add(timer);
    _pendingWakeups.add(finish);
    return completer.future;
  }

  Future<void> _handleSleepMsg(WasmSleepMsg msg) async {
    try {
      final int seconds = clampSleepSeconds(msg.seconds);
      if (!_disposed && seconds > 0) {
        await _waitCancellable(Duration(seconds: seconds));
      }
    } finally {
      if (_disposed && !_sharedState.isDisposed) {
        _sharedState.writeError();
      }
      if (!_semaphore.isDisposed) {
        _semaphore.signal();
      }
    }
  }

  Future<void> _handleHttpMsg(WasmHttpMsg msg) async {
    try {
      if (_disposed) {
        _sharedState.writeError();
        return;
      }
      final Uri? uri = Uri.tryParse(msg.url);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || !uri.hasAuthority || uri.host.isEmpty) {
        _sharedState.writeError();
        return;
      }
      final String methodStr = msg.method >= 0 && msg.method < _httpMethodNames.length
          ? _httpMethodNames[msg.method]
          : 'GET';
      final int timeoutSeconds = (msg.timeout.isFinite && msg.timeout > 0) ? msg.timeout.toInt().clamp(1, 300) : 30;
      final attemptTimeout = Duration(seconds: timeoutSeconds);

      const maxRetries = 3;
      for (var attempt = 0; attempt <= maxRetries; attempt++) {
        if (_disposed) {
          _sharedState.writeError();
          return;
        }
        // Enforce rate limiting before every attempt (first and retries).
        final RateLimiter? limiter = _rateLimiter;
        if (limiter != null) {
          final Duration wait = limiter.waitDuration();
          if (wait > Duration.zero) {
            await _waitCancellable(wait);
          }
          if (_disposed) {
            _sharedState.writeError();
            return;
          }
          limiter.recordRequest();
        }

        final request = http.Request(methodStr, uri);
        request.headers.addAll(msg.headers);
        // Aidoku's own host adds its WebView user agent when the source sets
        // none (WasmNet.swift, AidokuRunner.swift). Some sites (Weeb Central)
        // refuse the Dart client's default `Dart/<version> (dart:io)`.
        if (!request.headers.keys.any((String k) => k.toLowerCase() == 'user-agent')) {
          request.headers['User-Agent'] = aidokuDefaultUserAgent;
        }
        if (msg.body != null) {
          request.bodyBytes = Uint8List.fromList(msg.body!);
        }
        final elapsed = Stopwatch()..start();
        final Future<http.StreamedResponse> sendFuture = _httpClient.send(request).timeout(attemptTimeout);
        final http.StreamedResponse? maybeResponse = await Future.any<http.StreamedResponse?>(
          <Future<http.StreamedResponse?>>[
            sendFuture,
            _disposeCompleter.future.then((_) => null),
          ],
        );
        if (_disposed || maybeResponse == null) {
          unawaited(
            sendFuture.then(
              (http.StreamedResponse s) => s.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel(),
              onError: (Object _, StackTrace _) {},
            ),
          );
          _sharedState.writeError();
          return;
        }
        final http.StreamedResponse response = maybeResponse;
        final Duration remaining = attemptTimeout - elapsed.elapsed;
        final Uint8List body = await _readBoundedResponseBody(
          response,
          maxBytes: _maxHttpResponseBytes,
          timeout: remaining <= Duration.zero ? Duration.zero : remaining,
          abort: _disposeCompleter.future,
        );

        if (response.statusCode == 429 && attempt < maxRetries) {
          final int delayMs = _retryDelayMs(response.headers['retry-after'], attempt);
          await _waitCancellable(Duration(milliseconds: delayMs));
          continue;
        }

        // Collect response headers (lowercased keys for case-insensitive lookup).
        final respHeaders = <String, String>{};
        response.headers.forEach((String key, String value) {
          respHeaders[key.toLowerCase()] = value;
        });
        _sharedState.writeResponse(statusCode: response.statusCode, body: body, headers: respHeaders);
        return;
      }
    } on Object {
      if (!_sharedState.isDisposed) {
        _sharedState.writeError();
      }
    } finally {
      if (!_semaphore.isDisposed) {
        _semaphore.signal();
      }
    }
  }

  static Future<Uint8List> _readBoundedResponseBody(
    http.StreamedResponse response, {
    required int maxBytes,
    required Duration timeout,
    Future<void>? abort,
  }) async {
    Future<void> cancelStream() async {
      try {
        await response.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
      } on Object {
        // Best-effort stream cleanup.
      }
    }

    final int? declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      await cancelStream();
      throw FormatException('HTTP response exceeds $maxBytes bytes');
    }
    if (timeout <= Duration.zero) {
      await cancelStream();
      throw TimeoutException('HTTP response timed out');
    }
    final builder = BytesBuilder(copy: false);
    final done = Completer<Uint8List>();
    late final StreamSubscription<List<int>> sub;
    var finished = false;
    late final Timer timer;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (finished) return;
      finished = true;
      timer.cancel();
      unawaited(sub.cancel());
      if (!done.isCompleted) done.completeError(error, stackTrace);
    }

    sub = response.stream.listen(
      (List<int> chunk) {
        if (finished) return;
        if (builder.length + chunk.length > maxBytes) {
          fail(FormatException('HTTP response exceeds $maxBytes bytes'));
          return;
        }
        builder.add(chunk);
      },
      onError: (Object e, StackTrace st) {
        if (finished) return;
        finished = true;
        timer.cancel();
        if (!done.isCompleted) done.completeError(e, st);
      },
      onDone: () {
        if (finished) return;
        finished = true;
        timer.cancel();
        if (!done.isCompleted) done.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    timer = Timer(timeout, () {
      fail(TimeoutException('HTTP response body timed out after $timeout', timeout));
    });
    if (abort != null) {
      unawaited(
        abort.then((_) {
          fail(const AidokuIsolateExitedException('http'));
        }),
      );
    }
    return done.future;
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
    if (!_disposeCompleter.isCompleted) _disposeCompleter.complete();
    for (final void Function() wakeup in _pendingWakeups.toList()) {
      wakeup();
    }
    _activeTimers.clear();
    _pendingWakeups.clear();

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

/// Watches the WASM isolate's exit and error notifications.
final class _IsolateExit {
  _IsolateExit() {
    port.handler = (Object? message) {
      if (message is List && message.isNotEmpty) {
        // onError: [error, stackTrace] as strings.
        _error ??= '${message.first}';
        return;
      }
      // onExit: null.
      close();
    };
  }

  /// Fails pending and future [race] calls immediately while keeping [port]
  /// open until the isolate actually reports `onExit`.
  void failPendingCalls() {
    if (!_callsFailed.isCompleted) _callsFailed.complete();
  }

  /// Treats the isolate as gone from now on and closes the exit port.
  void close() {
    port.close();
    if (!_callsFailed.isCompleted) _callsFailed.complete();
    if (!_exited.isCompleted) _exited.complete();
  }

  final RawReceivePort port = RawReceivePort();
  final Completer<void> _callsFailed = Completer<void>();
  final Completer<void> _exited = Completer<void>();
  String? _error;

  bool get isExited => _exited.isCompleted;
  Future<void> get exited => _exited.future;

  /// Waits for the first message on [reply], or fails with
  /// [AidokuIsolateExitedException] once the isolate has exited or disposal
  /// begins. Closes [reply] either way.
  ///
  /// Returns `dynamic`, like `ReceivePort.first`, so call sites keep their
  /// existing reply casts.
  Future<dynamic> race(ReceivePort reply, String operation) async {
    final Future<dynamic> first = reply.first;
    // The loser of the race must not surface as an unhandled error.
    first.ignore();
    try {
      return await Future.any(<Future<dynamic>>[
        first,
        _callsFailed.future.then<dynamic>(
          (_) => throw AidokuIsolateExitedException(operation, error: _error),
        ),
      ]);
    } finally {
      reply.close();
    }
  }
}

const List<String> _httpMethodNames = <String>['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD'];

/// Parse `Retry-After` header (integer seconds or HTTP-date) and return delay
/// in milliseconds, falling back to exponential backoff: 1s, 2s, 4s.
/// Uses exponential backoff as a floor so `Retry-After: 0` doesn't cause
/// immediate retries. Clamped to 60 seconds max.
int _retryDelayMs(String? retryAfter, int attempt) {
  const maxDelayMs = 60000;
  final int backoffMs = (1000 * (1 << attempt)).clamp(0, maxDelayMs);
  if (retryAfter != null) {
    final int? seconds = int.tryParse(retryAfter);
    if (seconds != null) {
      final int headerMs = (seconds * 1000).clamp(0, maxDelayMs);
      return headerMs > backoffMs ? headerMs : backoffMs;
    }
    try {
      final DateTime date = HttpDate.parse(retryAfter);
      final int headerMs = date.difference(DateTime.now()).inMilliseconds.clamp(0, maxDelayMs);
      return headerMs > backoffMs ? headerMs : backoffMs;
    } on Object {
      // Fall through to exponential backoff.
    }
  }
  return backoffMs;
}
