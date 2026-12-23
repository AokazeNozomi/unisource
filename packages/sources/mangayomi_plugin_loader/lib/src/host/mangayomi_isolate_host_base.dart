import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/host/epub_parser.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:meta/meta.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Optional callback that turns an HLS playlist URL + headers into a local
/// proxy URL for Mangayomi's `createHlsProxyUrl(url, headers)`.
typedef MangayomiHlsProxyUrlResolver = Future<String> Function(String url, Map<String, String> headers);

/// Metadata discovered when loading a Mangayomi JS or Dart extension.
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

/// Live IPC channels for a spawned Mangayomi worker [Isolate].
final class MangayomiWorkerConnection {
  const MangayomiWorkerConnection({
    required this.isolate,
    required this.toWorker,
    required this.fromWorker,
    required this.onExit,
    required this.exited,
  });

  final Isolate isolate;
  final SendPort toWorker;
  final ReceivePort fromWorker;
  final ReceivePort onExit;
  final Future<void> exited;
}

/// Shared host-side base for killable Mangayomi worker isolates (QuickJS-ng
/// JavaScript and sandboxed `d4rt` Dart).
///
/// Services HTTP, WebView, video extractor, HLS proxy, and EPUB host calls on
/// the host isolate with per-operation browser/Cloudflare call caps so replay
/// clients, mocks, and platform [BrowserPort]s never cross isolate boundaries.
abstract base class MangayomiIsolateHostBase {
  MangayomiIsolateHostBase({
    required MangayomiWorkerConnection connection,
    required this.limits,
    required this._http,
    required this._browser,
    required this._extractors,
    required this._hlsProxyResolver,
    required this._maxBrowserCallsPerOperation,
    required this._onLog,
    required this._onSecret,
  }) : _isolate = connection.isolate,
       _toWorker = connection.toWorker,
       _fromWorker = connection.fromWorker,
       _onExit = connection.onExit,
       _exited = connection.exited;

  /// Default maximum number of browser/WebView calls permitted per operation.
  static const int defaultMaxBrowserCallsPerOperation = 4;

  /// Default cumulative deadline-pause budget per operation when no explicit
  /// pause budget is configured.
  static const Duration defaultMaxPauseBudget = Duration(minutes: 2);

  static const Duration _closeGraceTimeout = Duration(milliseconds: 500);

  final Isolate _isolate;
  final SendPort _toWorker;
  final ReceivePort _fromWorker;
  final ReceivePort _onExit;
  final Future<void> _exited;
  @protected
  final JsRuntimeLimits limits;
  final MangayomiHttp _http;
  final MangayomiHostBrowser? _browser;
  final MangayomiExtractorRegistry _extractors;
  final MangayomiHlsProxyUrlResolver? _hlsProxyResolver;
  final int _maxBrowserCallsPerOperation;
  final void Function(String line)? _onLog;
  final void Function(String secret)? _onSecret;

  final Map<int, Completer<SourceOutcome<Map<String, Object?>>>> _pending =
      <int, Completer<SourceOutcome<Map<String, Object?>>>>{};
  final Map<int, CancellationSource> _opCancels = <int, CancellationSource>{};
  final Map<int, int> _opBrowserCalls = <int, int>{};
  int _nextId = 1;
  bool _closed = false;

  bool get isClosed => _closed;

  @protected
  int get pendingCount => _pending.length;

  @protected
  String get workerLabel;

  @protected
  String get closedMessage;

  @protected
  String get unexpectedExitMessage;

  /// Pauses the running operation's deadline (e.g. while a visible Cloudflare
  /// or WebView interaction window is open).
  void pauseDeadline();

  /// Resumes deadlines paused by [pauseDeadline].
  void resumeDeadline();

  @protected
  void sendToWorker(Map<String, Object?> message) {
    if (!_closed) _toWorker.send(message);
  }

  /// Spawns a worker isolate, performs the initial [SendPort] handshake, and
  /// wires message/exit dispatch to the constructed host instance.
  @protected
  static Future<T> spawnWorker<T extends MangayomiIsolateHostBase>({
    required void Function(List<Object?> init) entrypoint,
    required List<Object?> Function(SendPort hostPort) buildInit,
    required String debugName,
    required String handshakeErrorMessage,
    required T Function(MangayomiWorkerConnection connection) buildHost,
  }) async {
    final fromWorker = ReceivePort();
    final onExit = ReceivePort();
    final ready = Completer<SendPort>();
    final exited = Completer<void>();
    Isolate? isolate;
    T? host;
    try {
      isolate = await Isolate.spawn(
        entrypoint,
        buildInit(fromWorker.sendPort),
        onExit: onExit.sendPort,
        errorsAreFatal: false,
        debugName: debugName,
      );
      fromWorker.listen((Object? msg) {
        if (msg is SendPort) {
          if (!ready.isCompleted) ready.complete(msg);
          return;
        }
        if (msg is Map<Object?, Object?>) host?._onWorkerMessage(msg);
      });
      onExit.listen((_) {
        if (!exited.isCompleted) exited.complete();
        if (!ready.isCompleted) {
          ready.completeError(StateError(handshakeErrorMessage));
        }
        host?._onWorkerExit();
      });
      final SendPort toWorker = await ready.future;
      return host = buildHost(
        MangayomiWorkerConnection(
          isolate: isolate,
          toWorker: toWorker,
          fromWorker: fromWorker,
          onExit: onExit,
          exited: exited.future,
        ),
      );
    } on Object {
      isolate?.kill(priority: Isolate.immediate);
      fromWorker.close();
      onExit.close();
      rethrow;
    }
  }

  Future<SourceOutcome<MangayomiLoadedInfo>> load({
    required Uint8List bytes,
    required ArtifactBinding binding,
    required MSource source,
    required String sourceId,
    required SettingsSnapshot settings,
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'load',
      'bytes': TransferableTypedData.fromList(<Uint8List>[bytes]),
      'binding': binding.toJson(),
      'source': source.toJson(),
      'sourceId': sourceId,
      'settings': settings,
    }, cancel: cancel);
    return reply.map(
      (Map<String, Object?> ok) => MangayomiLoadedInfo(
        supportsLatest: ok['supportsLatest'] != false,
        baseUrl: ok['baseUrl'] as String? ?? source.baseUrl ?? '',
        headers: mangayomiStringMap(ok['headers']),
        preferences: decodeMangayomiPreferences(ok['preferences']),
      ),
    );
  }

  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) async {
    _http.clearSessionState();
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'updateSettings',
      'settings': settings,
    }, cancel: cancel);
    return reply.map((_) {});
  }

  Future<SourceOutcome<Map<String, String>>> getHeaders(String url, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getHeaders',
      'url': url,
    }, cancel: cancel);
    return reply.map((Map<String, Object?> ok) => mangayomiStringMap(ok['headers']));
  }

  Future<SourceOutcome<MPages>> getPopular(int page, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getPopular',
      'page': page,
    }, cancel: cancel);
    return reply.map(MPages.fromJson);
  }

  Future<SourceOutcome<MPages>> getLatestUpdates(int page, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getLatestUpdates',
      'page': page,
    }, cancel: cancel);
    return reply.map(MPages.fromJson);
  }

  Future<SourceOutcome<MPages>> search(
    String query,
    int page,
    List<Object?> filters, {
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'search',
      'query': query,
      'page': page,
      'filters': filterValuesListToJson(filters),
    }, cancel: cancel);
    return reply.map(MPages.fromJson);
  }

  Future<SourceOutcome<MManga>> getDetail(String url, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getDetail',
      'url': url,
    }, cancel: cancel);
    return reply.map(MManga.fromJson);
  }

  Future<SourceOutcome<List<MPageUrl>>> getPageList(String url, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getPageList',
      'url': url,
    }, cancel: cancel);
    return reply.map(
      (Map<String, Object?> ok) => <MPageUrl>[
        for (final Object? raw in ok['pages'] as List<Object?>? ?? const <Object?>[]) MPageUrl.fromRaw(raw),
      ],
    );
  }

  Future<SourceOutcome<List<MVideo>>> getVideoList(String url, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getVideoList',
      'url': url,
    }, cancel: cancel);
    return reply.map(
      (Map<String, Object?> ok) => <MVideo>[
        for (final Object? raw in ok['videos'] as List<Object?>? ?? const <Object?>[])
          if (raw is Map<Object?, Object?>) MVideo.fromJson(Map<String, Object?>.from(raw)),
      ],
    );
  }

  Future<SourceOutcome<String>> getHtmlContent(String name, String url, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getHtmlContent',
      'name': name,
      'url': url,
    }, cancel: cancel);
    return reply.map((Map<String, Object?> ok) => ok['html'] as String? ?? '');
  }

  Future<SourceOutcome<String>> cleanHtmlContent(String html, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'cleanHtmlContent',
      'html': html,
    }, cancel: cancel);
    return reply.map((Map<String, Object?> ok) => ok['html'] as String? ?? '');
  }

  Future<SourceOutcome<List<Object?>>> getFilterList({CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getFilterList',
    }, cancel: cancel);
    return reply.map(
      (Map<String, Object?> ok) => fromJsonFilterValuesToList(ok['filters'] as List<Object?>? ?? const <Object?>[]),
    );
  }

  Future<SourceOutcome<List<SourcePreference>>> getSourcePreferences({CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'getSourcePreferences',
    }, cancel: cancel);
    return reply.map((Map<String, Object?> ok) => decodeMangayomiPreferences(ok['preferences']));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onBeforeClose();
    for (final CancellationSource c in _opCancels.values.toList()) {
      c.cancel(closedMessage);
    }
    _opCancels.clear();
    _opBrowserCalls.clear();
    _failPending(CancelledFailure(closedMessage));
    _toWorker.send(const <String, Object?>{'op': 'close'});
    try {
      await _exited.timeout(_closeGraceTimeout);
    } on TimeoutException {
      _isolate.kill(priority: Isolate.immediate);
    } finally {
      _fromWorker.close();
      _onExit.close();
    }
  }

  @protected
  void onCustomWorkerMessage(String kind, Map<Object?, Object?> msg) {}

  @protected
  void onOperationStart(int id, Completer<SourceOutcome<Map<String, Object?>>> completer) {}

  @protected
  void onOperationCancel(
    int id,
    String reason,
    Completer<SourceOutcome<Map<String, Object?>>> completer,
    CancellationSource opCancel,
  );

  @protected
  void onOperationFinally(int id) {}

  @protected
  Future<T> runWebViewHostCall<T>(int opId, Future<T> Function() body) => body();

  @protected
  void onBeforeClose() {}

  @protected
  void onWorkerExited() {}

  Future<SourceOutcome<Map<String, Object?>>> _call(
    Map<String, Object?> request, {
    CancellationToken? cancel,
  }) async {
    if (_closed) return SourceFailed<Map<String, Object?>>(CancelledFailure(closedMessage));
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Map<String, Object?>>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final int id = _nextId++;
    final completer = Completer<SourceOutcome<Map<String, Object?>>>();
    final opCancel = CancellationSource();
    _pending[id] = completer;
    _opCancels[id] = opCancel;
    _opBrowserCalls[id] = 0;
    onOperationStart(id, completer);

    final CancellationRegistration? cancelReg = cancel?.addListener(() {
      if (!completer.isCompleted) {
        onOperationCancel(id, cancel.reason ?? 'cancelled', completer, opCancel);
      }
    });
    _toWorker.send(<String, Object?>{...request, 'id': id});
    try {
      return await completer.future;
    } finally {
      cancelReg?.cancel();
      onOperationFinally(id);
      _pending.remove(id);
      _opCancels.remove(id);
      _opBrowserCalls.remove(id);
    }
  }

  void _onWorkerMessage(Map<Object?, Object?> msg) {
    final kind = msg['t'] as String?;
    switch (kind) {
      case 'log':
        _onLog?.call(msg['line']! as String);
      case 'secret':
        _onSecret?.call(msg['value']! as String);
      case 'reply':
        final id = msg['id']! as int;
        final Completer<SourceOutcome<Map<String, Object?>>>? c = _pending.remove(id);
        if (c == null || c.isCompleted) return;
        final Object? failure = msg['failure'];
        if (failure is SourceFailure) {
          c.complete(SourceFailed<Map<String, Object?>>(failure));
        } else {
          c.complete(
            SourceSuccess<Map<String, Object?>>(Map<String, Object?>.from(msg['ok']! as Map<Object?, Object?>)),
          );
        }
      case 'host':
        unawaited(_handleHostCall(msg));
      default:
        if (kind != null) onCustomWorkerMessage(kind, msg);
    }
  }

  void _consumeBrowserCall(int opId) {
    final int calls = (_opBrowserCalls[opId] ?? 0) + 1;
    _opBrowserCalls[opId] = calls;
    if (calls > _maxBrowserCallsPerOperation) {
      throw BrowserStepException(
        SourceErrorFailure(
          '[resource-limit] Exceeded maximum browser calls per operation ($_maxBrowserCallsPerOperation)',
        ),
      );
    }
  }

  Future<void> _handleHostCall(Map<Object?, Object?> msg) async {
    final callId = msg['callId']! as int;
    final opId = msg['opId']! as int;
    final kind = msg['kind']! as String;
    final CancellationToken cancel = _opCancels[opId]?.token ?? CancellationToken.none;
    try {
      final Object? result;
      switch (kind) {
        case 'http':
          final int missesBefore = _http.captureMisses.length;
          result = await MangayomiHttp.runWithCloudflareGuard(
            () => _consumeBrowserCall(opId),
            () => _http.exchange(
              method: msg['method']! as String,
              url: msg['url']! as String,
              headers: mangayomiNullableStringMap(msg['headers']),
              body: msg['body'],
              reqCopyWith: msg['reqCopyWith'] is Map<Object?, Object?>
                  ? Map<String, Object?>.from(msg['reqCopyWith']! as Map<Object?, Object?>)
                  : null,
              maxBodyBytes: (msg['maxBodyBytes'] as int?) ?? limits.memoryLimitBytes,
              cancel: cancel,
            ),
          );
          if (_http.captureMisses.length > missesBefore) {
            throw BrowserStepException(
              SourceErrorFailure('No committed capture for: ${_http.captureMisses.sublist(missesBefore).join(', ')}'),
            );
          }
        case 'webview':
          final MangayomiHostBrowser? b = _browser;
          if (b == null) {
            throw const BrowserStepException(
              CapabilityUnavailableFailure('evaluateJavascriptViaWebview', 'No browser port on this host'),
            );
          }
          _consumeBrowserCall(opId);
          result = await runWebViewHostCall<String>(
            opId,
            () => b.evaluateViaWebView(
              msg['url']! as String,
              mangayomiStringMap(msg['headers']),
              <String>[for (final Object? s in msg['scripts']! as List<Object?>) '$s'],
              Duration(seconds: clampWebViewTimeoutSeconds(msg['timeoutSeconds'])),
              cancel,
            ),
          );
        case 'extract':
          final ctx = MangayomiExtractorContext(httpClient: _http, cancel: cancel);
          final Object? raw = await MangayomiHttp.runWithCloudflareGuard(
            () => _consumeBrowserCall(opId),
            () => _extractors.invoke(
              msg['name']! as String,
              ctx,
              msg['args']! as List<Object?>,
            ),
          );
          result = raw is List<MVideo> ? <Map<String, Object?>>[for (final MVideo v in raw) v.toJson()] : raw;
        case 'hlsProxy':
          final MangayomiHlsProxyUrlResolver? resolver = _hlsProxyResolver;
          final url = msg['url']! as String;
          result = resolver == null ? url : await resolver(url, mangayomiStringMap(msg['headers']));
        case 'parseEpub':
          final http.Response res = await MangayomiHttp.runWithCloudflareGuard(
            () => _consumeBrowserCall(opId),
            () => _http.sendResponse(
              method: 'GET',
              url: Uri.parse(msg['url']! as String),
              headers: mangayomiStringMap(msg['headers']),
              cancel: cancel,
            ),
          );
          final ParsedEpubBook book = MangayomiEpubParser.parseBytes(res.bodyBytes);
          result = <String, Object?>{
            'title': book.title,
            'author': book.author,
            'chapters': <String>[for (final ParsedEpubChapter ch in book.chapters) ch.title],
          };
        case 'parseEpubChapter':
          final http.Response res = await MangayomiHttp.runWithCloudflareGuard(
            () => _consumeBrowserCall(opId),
            () => _http.sendResponse(
              method: 'GET',
              url: Uri.parse(msg['url']! as String),
              headers: mangayomiStringMap(msg['headers']),
              cancel: cancel,
            ),
          );
          final ParsedEpubBook book = MangayomiEpubParser.parseBytes(res.bodyBytes);
          final target = msg['chapterTitle']! as String;
          var content = '';
          for (final ParsedEpubChapter ch in book.chapters) {
            if (ch.title == target) {
              content = ch.content;
              break;
            }
          }
          result = content;
        default:
          throw StateError('Unknown $workerLabel host call "$kind"');
      }
      if (!_closed) _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'ok': result});
    } on BrowserStepException catch (e) {
      if (!_closed) _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'failure': e.failure});
    } on HostCallError catch (e) {
      if (!_closed) _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'error': e.message});
    } on Object catch (e) {
      if (!_closed) _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'error': '$e'});
    }
  }

  void _onWorkerExit() {
    onWorkerExited();
    if (_closed) return;
    _closed = true;
    _failPending(RuntimeUnavailableFailure(unexpectedExitMessage));
    _fromWorker.close();
    _onExit.close();
  }

  void _failPending(SourceFailure failure) {
    for (final Completer<SourceOutcome<Map<String, Object?>>> c in _pending.values.toList()) {
      if (!c.isCompleted) c.complete(SourceFailed<Map<String, Object?>>(failure));
    }
    _pending.clear();
  }
}

/// Maps a Mangayomi worker/host error string carrying a `[code]` prefix to its
/// structured [SourceFailure].
SourceFailure failureFromMangayomiError(Object error) {
  final String text = error is HostCallError ? error.message : '$error';
  final RegExpMatch? match = RegExp(r'\[([a-z-]+)\]\s*(.*)$', dotAll: true).firstMatch(text);
  if (match != null) {
    final String code = match.group(1)!;
    final String message = match.group(2)!.trim();
    return switch (code) {
      'interaction-required' => InteractionRequiredFailure(message),
      'capability-unavailable' => CapabilityUnavailableFailure('mangayomi', message),
      'timeout' => TimeoutFailure(message),
      'cancelled' => CancelledFailure(message),
      'artifact-incompatible' => ArtifactIncompatibleFailure(message),
      'unsupported-api' => UnsupportedApiFailure(message),
      'runtime-unavailable' => RuntimeUnavailableFailure(message),
      _ => SourceErrorFailure(message.isEmpty ? text : message),
    };
  }
  return SourceErrorFailure(text);
}

/// A deadline timer that supports nested [pause]/[resume] windows (e.g.
/// during WebView or visible Cloudflare interaction) while preserving the
/// remaining execution budget and capping cumulative pause duration to
/// [_maxPauseBudget].
final class MangayomiPausableDeadline {
  MangayomiPausableDeadline(Duration budget, this._maxPauseBudget, this._onExpire) : _remaining = budget {
    _startTimer();
  }

  final Duration _maxPauseBudget;
  final void Function() _onExpire;
  Duration _remaining;
  Duration _pausedUsed = Duration.zero;
  final Stopwatch _stopwatch = Stopwatch();
  final Stopwatch _pauseStopwatch = Stopwatch();
  Timer? _timer;
  Timer? _pauseBudgetTimer;
  int _pauseDepth = 0;
  bool _currentlyPaused = false;
  bool _done = false;

  void _startTimer() {
    if (_done) return;
    _stopwatch
      ..reset()
      ..start();
    _timer = Timer(_remaining <= Duration.zero ? Duration.zero : _remaining, () {
      if (_done) return;
      _done = true;
      _stopwatch.stop();
      _pauseBudgetTimer?.cancel();
      _pauseBudgetTimer = null;
      _onExpire();
    });
  }

  void pause() {
    if (_done) return;
    _pauseDepth++;
    if (_pauseDepth > 1 || _currentlyPaused) return;
    final Duration pauseRemaining = _maxPauseBudget - _pausedUsed;
    if (pauseRemaining <= Duration.zero) return;
    _timer?.cancel();
    _timer = null;
    _stopwatch.stop();
    _remaining -= _stopwatch.elapsed;
    if (_remaining < Duration.zero) _remaining = Duration.zero;
    _currentlyPaused = true;
    _pauseStopwatch
      ..reset()
      ..start();
    _pauseBudgetTimer = Timer(pauseRemaining, _expirePauseBudget);
  }

  void resume() {
    if (_done || _pauseDepth == 0) return;
    _pauseDepth--;
    if (_pauseDepth > 0 || !_currentlyPaused) return;
    _pauseBudgetTimer?.cancel();
    _pauseBudgetTimer = null;
    _pauseStopwatch.stop();
    _pausedUsed += _pauseStopwatch.elapsed;
    _pauseStopwatch.reset();
    _currentlyPaused = false;
    _startTimer();
  }

  void _expirePauseBudget() {
    _pauseBudgetTimer = null;
    if (_done || !_currentlyPaused) return;
    _pauseStopwatch.stop();
    _pausedUsed = _maxPauseBudget;
    _pauseStopwatch.reset();
    _currentlyPaused = false;
    _startTimer();
  }

  void cancel() {
    if (_done) return;
    _done = true;
    _timer?.cancel();
    _timer = null;
    _pauseBudgetTimer?.cancel();
    _pauseBudgetTimer = null;
    _stopwatch.stop();
    _pauseStopwatch.stop();
  }
}

/// Converts a raw wire map into a `Map<String, String>`, ignoring null entries.
Map<String, String> mangayomiStringMap(Object? raw) {
  if (raw is! Map<Object?, Object?>) return const <String, String>{};
  return <String, String>{
    for (final MapEntry<Object?, Object?> e in raw.entries)
      if (e.key != null && e.value != null) '${e.key}': '${e.value}',
  };
}

/// Converts a raw wire map into a nullable `Map<String, String>`.
Map<String, String>? mangayomiNullableStringMap(Object? raw) =>
    raw is Map<Object?, Object?> ? mangayomiStringMap(raw) : null;

/// Decodes a raw wire list of preference maps into [SourcePreference] objects.
List<SourcePreference> decodeMangayomiPreferences(Object? raw) {
  if (raw is! List<Object?>) return const <SourcePreference>[];
  return <SourcePreference>[
    for (final Object? item in raw)
      if (item is Map<Object?, Object?>) SourcePreference.fromJson(Map<String, Object?>.from(item)),
  ];
}
