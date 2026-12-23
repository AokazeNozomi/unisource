import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:d4rt/d4rt.dart';
import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/catalog/admission.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridge_registry.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/host/epub_parser.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/host/preferences_store.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_host.dart' show MangayomiLoadedInfo;
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_isolate.dart' show MangayomiHlsProxyUrlResolver;
import 'package:mangayomi_plugin_loader/src/models/item_type.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Runs one Mangayomi Dart extension (`sourceCodeLanguage: 0`) inside a
/// dedicated, killable Dart worker [Isolate] using sandboxed `d4rt`.
///
/// Enforces operation deadlines by killing the isolate if an operation
/// overruns [JsRuntimeLimits.operationDeadline] (excluding paused WebView
/// interaction windows), and routes every HTTP, WebView, extractor, and EPUB
/// call back to the host isolate.
final class MangayomiDartIsolateHost {
  MangayomiDartIsolateHost._(
    this._isolate,
    this._toWorker,
    this._fromWorker,
    this._onExit,
    this._exited,
    this._limits,
    this._http,
    this._browser,
    this._extractors,
    this._hlsProxyResolver,
    this._maxBrowserCallsPerOperation,
    this._maxPauseBudget,
    this._onLog,
    this._onSecret,
  );

  final Isolate _isolate;
  final SendPort _toWorker;
  final ReceivePort _fromWorker;
  final ReceivePort _onExit;
  final Future<void> _exited;
  final JsRuntimeLimits _limits;
  final MangayomiHttp _http;
  final MangayomiHostBrowser? _browser;
  final MangayomiExtractorRegistry _extractors;
  final MangayomiHlsProxyUrlResolver? _hlsProxyResolver;
  final int _maxBrowserCallsPerOperation;
  final Duration _maxPauseBudget;
  final void Function(String line)? _onLog;
  final void Function(String secret)? _onSecret;

  final Map<int, Completer<SourceOutcome<Map<String, Object?>>>> _pending =
      <int, Completer<SourceOutcome<Map<String, Object?>>>>{};
  final Map<int, CancellationSource> _opCancels = <int, CancellationSource>{};
  final Map<int, _PausableDeadline> _opDeadlines = <int, _PausableDeadline>{};
  final Map<int, int> _opBrowserCalls = <int, int>{};
  int _nextId = 1;
  bool _closed = false;

  static const Duration _closeGraceTimeout = Duration(milliseconds: 500);

  /// Default maximum number of browser/WebView calls permitted per operation.
  static const int defaultMaxBrowserCallsPerOperation = 4;

  /// Default cumulative deadline-pause budget per operation when no explicit
  /// pause budget is configured.
  static const Duration defaultMaxPauseBudget = Duration(minutes: 2);

  bool get isClosed => _closed;

  /// Pauses deadlines for active operations (e.g. while a visible browser
  /// interaction window is open).
  void pauseDeadline() {
    for (final _PausableDeadline d in _opDeadlines.values) {
      d.pause();
    }
  }

  /// Resumes deadlines paused by [pauseDeadline].
  void resumeDeadline() {
    for (final _PausableDeadline d in _opDeadlines.values) {
      d.resume();
    }
  }

  static Future<MangayomiDartIsolateHost> spawn({
    required JsRuntimeLimits limits,
    required MangayomiHttp http,
    MangayomiHostBrowser? browser,
    MangayomiExtractorRegistry? extractors,
    MangayomiHlsProxyUrlResolver? hlsProxyResolver,
    Duration? maxPauseBudget,
    int maxBrowserCallsPerOperation = defaultMaxBrowserCallsPerOperation,
    void Function(String line)? onLog,
    void Function(String secret)? onSecret,
  }) async {
    final Duration effectiveMaxPause = maxPauseBudget ?? defaultMaxPauseBudget;
    final fromWorker = ReceivePort();
    final onExit = ReceivePort();
    final ready = Completer<SendPort>();
    final exited = Completer<void>();
    Isolate? isolate;
    MangayomiDartIsolateHost? host;
    try {
      isolate = await Isolate.spawn(
        _dartWorkerMain,
        <Object?>[
          fromWorker.sendPort,
          limits.memoryLimitBytes,
          limits.maxStackBytes,
          limits.operationDeadline.inMicroseconds,
          limits.jobSlice.inMicroseconds,
        ],
        onExit: onExit.sendPort,
        errorsAreFatal: false,
        debugName: 'mangayomi-dart-source-worker',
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
          ready.completeError(StateError('Mangayomi Dart worker isolate exited before completing handshake'));
        }
        host?._onWorkerExit();
      });
      final SendPort toWorker = await ready.future;
      return host = MangayomiDartIsolateHost._(
        isolate,
        toWorker,
        fromWorker,
        onExit,
        exited.future,
        limits,
        http,
        browser,
        extractors ?? MangayomiExtractorRegistry(),
        hlsProxyResolver,
        maxBrowserCallsPerOperation,
        effectiveMaxPause,
        onLog,
        onSecret,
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
        headers: _stringMap(ok['headers']),
        preferences: _decodePreferences(ok['preferences']),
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
    return reply.map((Map<String, Object?> ok) => _stringMap(ok['headers']));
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
    return reply.map((Map<String, Object?> ok) => _decodePreferences(ok['preferences']));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final _PausableDeadline d in _opDeadlines.values) {
      d.cancel();
    }
    _opDeadlines.clear();
    _opBrowserCalls.clear();
    for (final CancellationSource c in _opCancels.values.toList()) {
      c.cancel('Mangayomi Dart package closed');
    }
    _opCancels.clear();
    _failPending(const CancelledFailure('Mangayomi Dart package closed'));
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

  Future<SourceOutcome<Map<String, Object?>>> _call(
    Map<String, Object?> request, {
    CancellationToken? cancel,
  }) async {
    if (_closed) return const SourceFailed<Map<String, Object?>>(CancelledFailure('Mangayomi Dart package closed'));
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Map<String, Object?>>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final int id = _nextId++;
    final completer = Completer<SourceOutcome<Map<String, Object?>>>();
    final opCancel = CancellationSource();
    final deadline = _PausableDeadline(_limits.operationDeadline, _maxPauseBudget, () {
      if (!completer.isCompleted) {
        completer.complete(
          SourceFailed<Map<String, Object?>>(
            TimeoutFailure('Mangayomi Dart operation exceeded ${_limits.operationDeadline.inMilliseconds} ms'),
          ),
        );
        unawaited(close());
      }
    });
    _pending[id] = completer;
    _opCancels[id] = opCancel;
    _opDeadlines[id] = deadline;
    _opBrowserCalls[id] = 0;

    if (cancel != null) {
      unawaited(
        cancel.whenCancelled.then((_) {
          if (!completer.isCompleted) {
            final String reason = cancel.reason ?? 'cancelled';
            opCancel.cancel(reason);
            deadline.cancel();
            completer.complete(SourceFailed<Map<String, Object?>>(CancelledFailure(reason)));
            if (!_closed) {
              _toWorker.send(<String, Object?>{'op': 'cancel', 'id': id, 'reason': reason});
            }
          }
        }),
      );
    }
    _toWorker.send(<String, Object?>{...request, 'id': id});
    try {
      return await completer.future;
    } finally {
      deadline.cancel();
      _opDeadlines.remove(id);
      _opBrowserCalls.remove(id);
      _pending.remove(id);
      _opCancels.remove(id);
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
              headers: _nullableStringMap(msg['headers']),
              body: msg['body'],
              reqCopyWith: msg['reqCopyWith'] is Map<Object?, Object?>
                  ? Map<String, Object?>.from(msg['reqCopyWith']! as Map<Object?, Object?>)
                  : null,
              maxBodyBytes: _limits.memoryLimitBytes,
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
          final _PausableDeadline? opDeadline = _opDeadlines[opId];
          opDeadline?.pause();
          try {
            result = await b.evaluateViaWebView(
              msg['url']! as String,
              _stringMap(msg['headers']),
              <String>[for (final Object? s in msg['scripts']! as List<Object?>) '$s'],
              Duration(seconds: clampWebViewTimeoutSeconds(msg['timeoutSeconds'])),
              cancel,
            );
          } finally {
            opDeadline?.resume();
          }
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
          if (raw is List<MVideo>) {
            result = <Map<String, Object?>>[for (final MVideo v in raw) v.toJson()];
          } else {
            result = raw;
          }
        case 'hlsProxy':
          final MangayomiHlsProxyUrlResolver? resolver = _hlsProxyResolver;
          final url = msg['url']! as String;
          result = resolver == null ? url : await resolver(url, _stringMap(msg['headers']));
        case 'parseEpub':
          final http.Response res = await MangayomiHttp.runWithCloudflareGuard(
            () => _consumeBrowserCall(opId),
            () => _http.sendResponse(
              method: 'GET',
              url: Uri.parse(msg['url']! as String),
              headers: _stringMap(msg['headers']),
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
              headers: _stringMap(msg['headers']),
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
          throw StateError('Unknown Mangayomi Dart host call "$kind"');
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
    if (_closed) return;
    _closed = true;
    _failPending(const RuntimeUnavailableFailure('Mangayomi Dart worker isolate exited unexpectedly'));
    _fromWorker.close();
    _onExit.close();
  }

  void _failPending(SourceFailure failure) {
    for (final Completer<SourceOutcome<Map<String, Object?>>> c in _pending.values.toList()) {
      if (!c.isCompleted) c.complete(SourceFailed<Map<String, Object?>>(failure));
    }
    _pending.clear();
  }

  static Map<String, String> _stringMap(Object? raw) {
    if (raw is! Map<Object?, Object?>) return const <String, String>{};
    return <String, String>{
      for (final MapEntry<Object?, Object?> e in raw.entries)
        if (e.key != null && e.value != null) '${e.key}': '${e.value}',
    };
  }

  static Map<String, String>? _nullableStringMap(Object? raw) => raw is Map<Object?, Object?> ? _stringMap(raw) : null;

  static List<SourcePreference> _decodePreferences(Object? raw) {
    if (raw is! List<Object?>) return const <SourcePreference>[];
    return <SourcePreference>[
      for (final Object? item in raw)
        if (item is Map<Object?, Object?>) SourcePreference.fromJson(Map<String, Object?>.from(item)),
    ];
  }
}

void _dartWorkerMain(List<Object?> init) {
  final toHost = init[0]! as SendPort;
  final limits = JsRuntimeLimits(
    memoryLimitBytes: init[1]! as int,
    maxStackBytes: init[2]! as int,
    operationDeadline: Duration(microseconds: init[3]! as int),
    jobSlice: Duration(microseconds: init[4]! as int),
  );

  final inbox = ReceivePort();
  toHost.send(inbox.sendPort);

  final hostReplies = <int, Completer<Object?>>{};
  final hostReplyOpIds = <int, int>{};
  final cancels = <int, CancellationSource>{};
  final queuedOps = <int>{};
  var nextHostCall = 1;
  var currentOpId = 0;
  var closing = false;

  D4rt? interpreter;
  MSource? loadedSource;
  MangayomiPreferencesStore? preferences;
  SourceJsRuntime? evalJsRuntime;
  var chain = Future<void>.value();

  SourceJsRuntime ensureEvalJs() => evalJsRuntime ??= SourceJsRuntime(
    limits: limits,
    name: 'mangayomi-dart-evaljs',
    log: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
  );

  Future<Object?> callHost(String kind, Map<String, Object?> args) async {
    if (closing) throw const BrowserStepException(CancelledFailure('Mangayomi Dart package closed'));
    final CancellationSource? activeCancel = cancels[currentOpId];
    if (activeCancel != null && activeCancel.token.isCancelled) {
      throw BrowserStepException(CancelledFailure(activeCancel.token.reason ?? 'cancelled'));
    }
    final int callId = nextHostCall++;
    final completer = Completer<Object?>();
    hostReplies[callId] = completer;
    hostReplyOpIds[callId] = currentOpId;
    toHost.send(<String, Object?>{'t': 'host', 'callId': callId, 'opId': currentOpId, 'kind': kind, ...args});
    return completer.future;
  }

  Future<void> runOp(int id, Future<Map<String, Object?>> Function() body) async {
    queuedOps.remove(id);
    final CancellationSource cancel = cancels[id] ??= CancellationSource();
    if (closing || cancel.token.isCancelled) {
      cancels.remove(id);
      if (!closing) {
        toHost.send(<String, Object?>{
          't': 'reply',
          'id': id,
          'failure': CancelledFailure(cancel.token.reason ?? 'cancelled'),
        });
      }
      return;
    }
    currentOpId = id;
    try {
      final Map<String, Object?> ok = await body();
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'ok': ok});
    } on BrowserStepException catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': e.failure});
    } on MangayomiAdmissionException catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': e.failure});
    } on Object catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': _failureFromError(e)});
    } finally {
      cancels.remove(id);
      if (currentOpId == id) currentOpId = 0;
    }
  }

  Object? invokeSafe(String method, List<Object?> args) => unwrapBridged(interpreter!.invoke(method, args));

  Future<Object?> invokeAsyncSafe(String method, List<Object?> args) async {
    final Object? raw = interpreter!.invoke(method, args);
    final Object? awaited = raw is Future<Object?> ? await raw : raw;
    return unwrapBridged(awaited);
  }

  inbox.listen((Object? raw) {
    if (raw is! Map<Object?, Object?>) return;
    final op = raw['op']! as String;
    if (op == 'close') {
      if (closing) return;
      closing = true;
      for (final CancellationSource c in cancels.values) {
        c.cancel('Mangayomi Dart package closed');
      }
      cancels.clear();
      queuedOps.clear();
      for (final Completer<Object?> c in hostReplies.values.toList()) {
        if (!c.isCompleted) {
          c.completeError(const BrowserStepException(CancelledFailure('Mangayomi Dart package closed')));
        }
      }
      hostReplies.clear();
      hostReplyOpIds.clear();
      evalJsRuntime?.requestInterrupt();
      unawaited(
        chain.catchError((Object _) {}).whenComplete(() {
          evalJsRuntime?.dispose();
          evalJsRuntime = null;
          inbox.close();
        }),
      );
      return;
    }
    if (op == 'cancel') {
      final id = raw['id']! as int;
      final String reason = raw['reason'] as String? ?? 'cancelled';
      if (currentOpId == id || queuedOps.contains(id)) {
        (cancels[id] ??= CancellationSource()).cancel(reason);
      }
      if (currentOpId == id) {
        for (final MapEntry<int, int> entry in hostReplyOpIds.entries.toList()) {
          if (entry.value == id) {
            hostReplyOpIds.remove(entry.key);
            final Completer<Object?>? c = hostReplies.remove(entry.key);
            if (c != null && !c.isCompleted) {
              c.completeError(BrowserStepException(CancelledFailure(reason)));
            }
          }
        }
        evalJsRuntime?.requestInterrupt();
      }
      return;
    }
    if (op == 'hostReply') {
      final callId = raw['callId']! as int;
      hostReplyOpIds.remove(callId);
      final Completer<Object?>? c = hostReplies.remove(callId);
      if (c == null || c.isCompleted) return;
      final Object? failure = raw['failure'];
      if (failure is SourceFailure) {
        c.completeError(BrowserStepException(failure));
      } else if (raw['error'] != null) {
        c.completeError(HostCallError('${raw['error']}'));
      } else {
        c.complete(raw['ok']);
      }
      return;
    }
    if (closing) return;
    final id = raw['id']! as int;
    queuedOps.add(id);
    chain = chain.then((_) async {
      switch (op) {
        case 'load':
          await runOp(id, () async {
            final Uint8List bytes = (raw['bytes']! as TransferableTypedData).materialize().asUint8List();
            final binding = ArtifactBinding.fromJson(
              Map<String, Object?>.from(raw['binding']! as Map<Object?, Object?>),
            );
            admitMangayomiSource(bytes, binding, expectedLanguage: MangayomiSourceLanguage.dart);
            final source = MSource.fromJson(Map<String, Object?>.from(raw['source']! as Map<Object?, Object?>));
            final settings = raw['settings']! as SettingsSnapshot;
            loadedSource = source;
            final MangayomiPreferencesStore prefs = preferences = MangayomiPreferencesStore(
              sourceId: raw['sourceId']! as String,
              initialSettings: settings,
              onSecret: (String secret) => toHost.send(<String, Object?>{'t': 'secret', 'value': secret}),
            );
            final D4rt d4rt = interpreter = D4rt();
            MangayomiDartBridgeRegistry.register(
              d4rt,
              preferences: prefs,
              callbacks: MangayomiDartBridgeCallbacks(
                http:
                    (
                      String method,
                      String url,
                      Map<String, String>? headers,
                      Object? body,
                      Map<String, Object?>? reqCopyWith,
                    ) async {
                      final Object? res = await callHost('http', <String, Object?>{
                        'method': method,
                        'url': url,
                        'headers': headers,
                        'body': body,
                        'reqCopyWith': reqCopyWith,
                      });
                      return Map<String, Object?>.from(res! as Map<Object?, Object?>);
                    },
                webview: (String url, Map<String, String> headers, List<String> scripts, int timeoutSeconds) async {
                  final Object? res = await callHost('webview', <String, Object?>{
                    'url': url,
                    'headers': headers,
                    'scripts': scripts,
                    'timeoutSeconds': timeoutSeconds,
                  });
                  return res?.toString() ?? '';
                },
                extract: (String name, List<Object?> args) async {
                  final Object? res = await callHost('extract', <String, Object?>{'name': name, 'args': args});
                  if (name.endsWith('FilesExtractor')) {
                    return res is List<Object?> ? <String>[for (final Object? s in res) '$s'] : const <String>[];
                  }
                  if (res is List<Object?>) {
                    return <MVideo>[
                      for (final Object? item in res)
                        if (item is Map<Object?, Object?>) MVideo.fromJson(Map<String, Object?>.from(item)),
                    ];
                  }
                  return const <MVideo>[];
                },
                evalJs: (String code) async {
                  final Object? out = await ensureEvalJs().evaluate(code, filename: 'mangayomi/dart_evaljs.js');
                  return out?.toString() ?? '';
                },
                evalJsSync: (String code) {
                  final Object? out = ensureEvalJs().evaluateSync(code, filename: 'mangayomi/dart_evaljs_sync.js');
                  return out?.toString() ?? '';
                },
                createHlsProxyUrl: (String url, Map<String, String> headers) async {
                  final Object? res = await callHost('hlsProxy', <String, Object?>{'url': url, 'headers': headers});
                  return res?.toString() ?? url;
                },
                parseEpub: (String bookName, String url, Map<String, String> headers) async {
                  final Object? res = await callHost('parseEpub', <String, Object?>{
                    'bookName': bookName,
                    'url': url,
                    'headers': headers,
                  });
                  return Map<String, Object?>.from(res! as Map<Object?, Object?>);
                },
                parseEpubChapter:
                    (String bookName, String url, Map<String, String> headers, String chapterTitle) async {
                      final Object? res = await callHost('parseEpubChapter', <String, Object?>{
                        'bookName': bookName,
                        'url': url,
                        'headers': headers,
                        'chapterTitle': chapterTitle,
                      });
                      return res?.toString() ?? '';
                    },
                onLog: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
              ),
            );
            final String code = utf8.decode(bytes, allowMalformed: true).replaceAll('Client(source)', 'Client()');
            _executeWithLegacyCompat(d4rt, code, source);

            var supportsLatest = true;
            try {
              supportsLatest = (invokeSafe('supportsLatest', const <Object?>[]) as bool?) ?? true;
            } on Object {
              supportsLatest = true;
            }
            String baseUrl = source.baseUrl ?? '';
            try {
              final custom = invokeSafe('baseUrl', const <Object?>[])?.toString();
              if (custom != null && custom.isNotEmpty) baseUrl = custom;
            } on Object {
              // Keep catalog baseUrl.
            }
            var headers = const <String, String>{};
            try {
              headers = stringMapFrom(invokeSafe('headers', const <Object?>[]));
            } on Object {
              try {
                headers = stringMapFrom(invokeSafe('getHeader', <Object?>[baseUrl]));
              } on Object {
                headers = const <String, String>{};
              }
            }
            final prefList = <SourcePreference>[];
            try {
              final Object? rawPrefs = invokeSafe('getSourcePreferences', const <Object?>[]);
              if (rawPrefs is List<Object?>) {
                for (final Object? p in rawPrefs) {
                  if (p is SourcePreference) prefList.add(p);
                }
              }
            } on Object {
              // Source defines no preferences.
            }
            prefs.seedDefaults(prefList);
            return <String, Object?>{
              'supportsLatest': supportsLatest,
              'baseUrl': baseUrl,
              'headers': headers,
              'preferences': <Map<String, Object?>>[for (final SourcePreference p in prefList) p.toJson()],
            };
          });
        case 'updateSettings':
          await runOp(id, () async {
            preferences!.applySettings(raw['settings']! as SettingsSnapshot);
            return const <String, Object?>{};
          });
        case 'getHeaders':
          await runOp(id, () async {
            var headers = const <String, String>{};
            try {
              headers = stringMapFrom(invokeSafe('headers', const <Object?>[]));
            } on Object {
              try {
                headers = stringMapFrom(invokeSafe('getHeader', <Object?>[raw['url'] ?? loadedSource?.baseUrl ?? '']));
              } on Object {
                headers = const <String, String>{};
              }
            }
            return <String, Object?>{'headers': headers};
          });
        case 'getPopular':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getPopular', <Object?>[raw['page']! as int]);
            return (result as MPages?)?.toJson() ?? MPages(<MManga>[]).toJson();
          });
        case 'getLatestUpdates':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getLatestUpdates', <Object?>[raw['page']! as int]);
            return (result as MPages?)?.toJson() ?? MPages(<MManga>[]).toJson();
          });
        case 'search':
          await runOp(id, () async {
            final List<Object?> filters = fromJsonFilterValuesToList(raw['filters']! as List<Object?>);
            final Object? result = await invokeAsyncSafe('search', <Object?>[
              raw['query']! as String,
              raw['page']! as int,
              MFilterList(filters),
            ]);
            return (result as MPages?)?.toJson() ?? MPages(<MManga>[]).toJson();
          });
        case 'getDetail':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getDetail', <Object?>[raw['url']! as String]);
            return (result as MManga?)?.toJson() ?? MManga().toJson();
          });
        case 'getPageList':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getPageList', <Object?>[raw['url']! as String]);
            final pages = <Map<String, Object?>>[
              if (result is List<Object?>)
                for (final Object? item in result) MPageUrl.fromRaw(item).toJson(),
            ];
            return <String, Object?>{'pages': pages};
          });
        case 'getVideoList':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getVideoList', <Object?>[raw['url']! as String]);
            final videos = <Map<String, Object?>>[
              if (result is List<Object?>)
                for (final Object? item in result)
                  if (item is MVideo)
                    item.toJson()
                  else if (item is Map<Object?, Object?>)
                    MVideo.fromJson(Map<String, Object?>.from(item)).toJson(),
            ];
            return <String, Object?>{'videos': videos};
          });
        case 'getHtmlContent':
          await runOp(id, () async {
            Object? result;
            try {
              result = await invokeAsyncSafe('getHtmlContent', <Object?>[
                raw['name']! as String,
                raw['url']! as String,
              ]);
            } on Object {
              result = await invokeAsyncSafe('getHtmlContent', <Object?>[raw['url']! as String]);
            }
            return <String, Object?>{'html': result?.toString() ?? ''};
          });
        case 'cleanHtmlContent':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('cleanHtmlContent', <Object?>[raw['html']! as String]);
            return <String, Object?>{'html': result?.toString() ?? ''};
          });
        case 'getFilterList':
          await runOp(id, () async {
            var list = const <Object?>[];
            try {
              final Object? result = invokeSafe('getFilterList', const <Object?>[]);
              if (result is List<Object?>) list = _unwrapFilterList(result);
            } on Object {
              list = const <Object?>[];
            }
            return <String, Object?>{'filters': filterValuesListToJson(list)};
          });
        case 'getSourcePreferences':
          await runOp(id, () async {
            final prefs = <Map<String, Object?>>[];
            try {
              final Object? result = invokeSafe('getSourcePreferences', const <Object?>[]);
              if (result is List<Object?>) {
                for (final Object? item in result) {
                  if (item is SourcePreference) prefs.add(item.toJson());
                }
              }
            } on Object {
              // Source defines no preferences.
            }
            return <String, Object?>{'preferences': prefs};
          });
      }
    });
  });
}

List<Object?> _unwrapFilterList(List<Object?> filters) => <Object?>[
  for (final Object? item in filters)
    switch (unwrapBridged(item)) {
      final SelectFilter f => SelectFilter(f.type, f.name, f.state, _unwrapFilterList(f.values), f.typeName),
      final SortFilter f => SortFilter(f.type, f.name, f.state, _unwrapFilterList(f.values), f.typeName),
      final GroupFilter f => GroupFilter(f.type, f.name, _unwrapFilterList(f.state), f.typeName),
      final Object? other => other,
    },
];

SourceFailure _failureFromError(Object error) {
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

/// Executes [code] in [d4rt], stripping legacy pre-Dart-3.11 `final` formal
/// parameter modifiers if `analyzer` rejects them (`Can't have modifier
/// 'final' here.`).
void _executeWithLegacyCompat(D4rt d4rt, String code, MSource source) {
  try {
    d4rt.execute(source: code, positionalArgs: <Object?>[source]);
  } on Object catch (e) {
    final msg = '$e';
    if (!msg.contains("Can't have modifier 'final' here")) rethrow;
    final String? patched = _stripDisallowedFinalModifiers(code, msg);
    if (patched == null || patched == code) rethrow;
    d4rt.execute(source: patched, positionalArgs: <Object?>[source]);
  }
}

String? _stripDisallowedFinalModifiers(String code, String errorMessage) {
  final Iterable<RegExpMatch> matches = RegExp(
    r"Line (\d+), Column (\d+): Can't have modifier 'final' here",
  ).allMatches(errorMessage);
  if (matches.isEmpty) return null;
  final List<String> lines = code.split('\n');
  final targets = <(int, int)>[
    for (final RegExpMatch m in matches) (int.parse(m.group(1)!) - 1, int.parse(m.group(2)!) - 1),
  ]..sort((a, b) => a.$1 != b.$1 ? b.$1.compareTo(a.$1) : b.$2.compareTo(a.$2));
  var changed = false;
  for (final (int lineIdx, int colIdx) in targets) {
    if (lineIdx < 0 || lineIdx >= lines.length) continue;
    final String line = lines[lineIdx];
    if (colIdx < 0 || colIdx + 5 > line.length) continue;
    if (line.substring(colIdx, colIdx + 5) != 'final') continue;
    final int end = colIdx + 5 < line.length && line[colIdx + 5] == ' ' ? colIdx + 6 : colIdx + 5;
    lines[lineIdx] = line.substring(0, colIdx) + line.substring(end);
    changed = true;
  }
  return changed ? lines.join('\n') : null;
}

/// A deadline timer that supports nested [pause]/[resume] windows (e.g.,
/// during WebView or visible Cloudflare interaction) while preserving the
/// remaining execution budget and capping cumulative pause duration to
/// [_maxPauseBudget].
final class _PausableDeadline {
  _PausableDeadline(Duration budget, this._maxPauseBudget, this._onExpire) : _remaining = budget {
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
