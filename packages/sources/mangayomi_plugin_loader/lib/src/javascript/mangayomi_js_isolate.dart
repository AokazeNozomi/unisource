import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/host/epub_parser.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/host/preferences_store.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_host.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:quickjs/quickjs.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Optional callback that turns an HLS playlist URL + headers into a local
/// proxy URL for Mangayomi's `createHlsProxyUrl(url, headers)`.
typedef MangayomiHlsProxyUrlResolver = Future<String> Function(String url, Map<String, String> headers);

/// Runs one Mangayomi JavaScript extension inside a dedicated, killable Dart
/// worker [Isolate] on QuickJS-ng.
///
/// Network fetches, WebView calls, video extractors, EPUB downloads, and HLS
/// proxy resolution are serviced on the host isolate so replay clients, mocks,
/// and platform [BrowserPort]s work without crossing the isolate boundary.
final class MangayomiJsIsolateHost {
  MangayomiJsIsolateHost._(
    this._isolate,
    this._toWorker,
    this._fromWorker,
    this._onExit,
    this._exited,
    this._http,
    this._browser,
    this._extractors,
    this._hlsProxyResolver,
    this._maxBrowserCallsPerOperation,
    this._onLog,
    this._onSecret,
  );

  final Isolate _isolate;
  final SendPort _toWorker;
  final ReceivePort _fromWorker;
  final ReceivePort _onExit;
  final Future<void> _exited;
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
  JsInterruptToken? _interruptToken;
  int _runningOpId = 0;
  int _nextId = 1;
  bool _closed = false;

  static const Duration _closeGraceTimeout = Duration(milliseconds: 500);

  /// Default maximum number of browser/WebView calls permitted per operation.
  static const int defaultMaxBrowserCallsPerOperation = 4;

  /// Default cumulative deadline-pause budget per operation when no explicit
  /// pause budget is configured.
  static const Duration defaultMaxPauseBudget = Duration(minutes: 2);

  bool get isClosed => _closed;

  /// Pauses the running operation's QuickJS deadline (e.g. while a visible
  /// Cloudflare browser challenge is shown).
  void pauseDeadline() {
    if (!_closed) _toWorker.send(const <String, Object?>{'op': 'pauseDeadline'});
  }

  /// Resumes the running operation's QuickJS deadline.
  void resumeDeadline() {
    if (!_closed) _toWorker.send(const <String, Object?>{'op': 'resumeDeadline'});
  }

  static Future<MangayomiJsIsolateHost> spawn({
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
    MangayomiJsIsolateHost? host;
    try {
      isolate = await Isolate.spawn(
        _workerMain,
        <Object?>[
          fromWorker.sendPort,
          limits.memoryLimitBytes,
          limits.maxStackBytes,
          limits.operationDeadline.inMicroseconds,
          limits.jobSlice.inMicroseconds,
          effectiveMaxPause.inMicroseconds,
        ],
        onExit: onExit.sendPort,
        errorsAreFatal: false,
        debugName: 'mangayomi-js-source-worker',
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
          ready.completeError(StateError('Mangayomi JS worker isolate exited before completing handshake'));
        }
        host?._onWorkerExit();
      });
      final SendPort toWorker = await ready.future;
      return host = MangayomiJsIsolateHost._(
        isolate,
        toWorker,
        fromWorker,
        onExit,
        exited.future,
        http,
        browser,
        extractors ?? MangayomiExtractorRegistry(),
        hlsProxyResolver,
        maxBrowserCallsPerOperation,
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
    _interruptToken?.request();
    _interruptToken?.release();
    _interruptToken = null;
    for (final CancellationSource c in _opCancels.values.toList()) {
      c.cancel('Mangayomi package closed');
    }
    _opCancels.clear();
    _opBrowserCalls.clear();
    _failPending(const CancelledFailure('Mangayomi package closed'));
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
    if (_closed) return const SourceFailed<Map<String, Object?>>(CancelledFailure('Mangayomi package closed'));
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Map<String, Object?>>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final int id = _nextId++;
    final completer = Completer<SourceOutcome<Map<String, Object?>>>();
    final opCancel = CancellationSource();
    _pending[id] = completer;
    _opCancels[id] = opCancel;
    _opBrowserCalls[id] = 0;
    if (cancel != null) {
      unawaited(
        cancel.whenCancelled.then((_) {
          if (!completer.isCompleted && !_closed) {
            opCancel.cancel(cancel.reason ?? 'cancelled');
            if (_runningOpId == id || _pending.length == 1) {
              _interruptToken?.request();
            }
            _toWorker.send(<String, Object?>{'op': 'cancel', 'id': id, 'reason': cancel.reason ?? 'cancelled'});
          }
        }),
      );
    }
    _toWorker.send(<String, Object?>{...request, 'id': id});
    try {
      return await completer.future;
    } finally {
      _pending.remove(id);
      _opCancels.remove(id);
      _opBrowserCalls.remove(id);
    }
  }

  void _onWorkerMessage(Map<Object?, Object?> msg) {
    final kind = msg['t'] as String?;
    switch (kind) {
      case 'token':
        _interruptToken?.release();
        _interruptToken = null;
        if (!_closed) {
          final addr = msg['address']! as int;
          _interruptToken = addr == 0 ? null : JsInterruptToken.fromAddress(addr);
        }
      case 'opStart':
        _runningOpId = msg['id']! as int;
      case 'opEnd':
        if (_runningOpId == msg['id']) _runningOpId = 0;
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
              maxBodyBytes: msg['maxBodyBytes']! as int,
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
          result = await b.evaluateViaWebView(
            msg['url']! as String,
            _stringMap(msg['headers']),
            <String>[for (final Object? s in msg['scripts']! as List<Object?>) '$s'],
            Duration(seconds: clampWebViewTimeoutSeconds(msg['timeoutSeconds'])),
            cancel,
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
          throw StateError('Unknown Mangayomi JS host call "$kind"');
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
    _interruptToken?.release();
    _interruptToken = null;
    if (_closed) return;
    _closed = true;
    _failPending(const RuntimeUnavailableFailure('Mangayomi JS worker isolate exited unexpectedly'));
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

void _workerMain(List<Object?> init) {
  final toHost = init[0]! as SendPort;
  final limits = JsRuntimeLimits(
    memoryLimitBytes: init[1]! as int,
    maxStackBytes: init[2]! as int,
    operationDeadline: Duration(microseconds: init[3]! as int),
    jobSlice: Duration(microseconds: init[4]! as int),
  );
  final maxPauseBudget = Duration(microseconds: init[5]! as int);

  final inbox = ReceivePort();
  toHost.send(inbox.sendPort);

  final hostReplies = <int, Completer<Object?>>{};
  final cancels = <int, CancellationSource>{};
  final queuedOps = <int>{};
  var nextHostCall = 1;
  var currentOpId = 0;
  var closing = false;

  SourceJsRuntime? runtime;
  MangayomiJsHost? host;
  var chain = Future<void>.value();
  final pauser = _BoundedDeadlinePauser(
    maxPauseBudget: maxPauseBudget,
    onPause: () => runtime?.pauseDeadline(),
    onResume: () => runtime?.resumeDeadline(),
  );

  Future<Object?> callHost(String kind, Map<String, Object?> args, {bool pauseDeadline = false}) async {
    if (closing) throw const HostCallError('[cancelled] Mangayomi package closed');
    final int callId = nextHostCall++;
    final completer = Completer<Object?>();
    hostReplies[callId] = completer;
    if (pauseDeadline) pauser.acquire();
    toHost.send(<String, Object?>{'t': 'host', 'callId': callId, 'opId': currentOpId, 'kind': kind, ...args});
    try {
      return await completer.future;
    } finally {
      if (pauseDeadline) pauser.release();
    }
  }

  Future<void> runOp(int id, Future<Map<String, Object?>> Function(CancellationToken cancel) body) async {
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
    pauser.reset();
    toHost.send(<String, Object?>{'t': 'opStart', 'id': id});
    try {
      final Map<String, Object?> ok = await body(cancel.token);
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'ok': ok});
    } on JsRuntimeException catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': e.failure});
    } on BrowserStepException catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': e.failure});
    } on Object catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': SourceErrorFailure('$e')});
    } finally {
      pauser.reset();
      cancels.remove(id);
      if (currentOpId == id) currentOpId = 0;
      if (!closing) toHost.send(<String, Object?>{'t': 'opEnd', 'id': id});
    }
  }

  inbox.listen((Object? raw) {
    if (raw is! Map<Object?, Object?>) return;
    final op = raw['op']! as String;
    if (op == 'close') {
      if (closing) return;
      closing = true;
      pauser.reset();
      for (final CancellationSource c in cancels.values) {
        c.cancel('Mangayomi package closed');
      }
      cancels.clear();
      queuedOps.clear();
      for (final Completer<Object?> c in hostReplies.values.toList()) {
        if (!c.isCompleted) c.completeError(const HostCallError('[cancelled] Mangayomi package closed'));
      }
      hostReplies.clear();
      runtime?.requestInterrupt();
      unawaited(
        chain.catchError((Object _) {}).whenComplete(() {
          runtime?.dispose();
          runtime = null;
          host = null;
          inbox.close();
        }),
      );
      return;
    }
    if (op == 'pauseDeadline') {
      pauser.acquire();
      return;
    }
    if (op == 'resumeDeadline') {
      pauser.release();
      return;
    }
    if (op == 'hostReply') {
      final callId = raw['callId']! as int;
      final Completer<Object?>? c = hostReplies.remove(callId);
      if (c == null || c.isCompleted) return;
      final Object? failure = raw['failure'];
      if (failure is SourceFailure) {
        c.completeError(HostCallError('[${failure.code}] ${failure.message}'));
      } else if (raw['error'] != null) {
        c.completeError(HostCallError('${raw['error']}'));
      } else {
        c.complete(raw['ok']);
      }
      return;
    }
    if (op == 'cancel') {
      final id = raw['id']! as int;
      final String reason = raw['reason'] as String? ?? 'cancelled';
      if (currentOpId == id || queuedOps.contains(id)) {
        (cancels[id] ??= CancellationSource()).cancel(reason);
      }
      if (currentOpId == id) {
        runtime?.requestInterrupt();
      }
      return;
    }
    if (closing) return;
    final id = raw['id']! as int;
    queuedOps.add(id);
    chain = chain.then((_) async {
      switch (op) {
        case 'load':
          await runOp(id, (CancellationToken cancel) async {
            runtime?.dispose();
            final SourceJsRuntime rt = runtime = SourceJsRuntime(
              limits: limits,
              name: 'mangayomi-js',
              log: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
            );
            toHost.send(<String, Object?>{'t': 'token', 'address': rt.interruptTokenAddress});
            final prefs = MangayomiPreferencesStore(
              sourceId: raw['sourceId']! as String,
              onSecret: (String secret) => toHost.send(<String, Object?>{'t': 'secret', 'value': secret}),
            );
            final MangayomiJsHost h = host = MangayomiJsHost(
              runtime: rt,
              preferences: prefs,
              callbacks: MangayomiJsBridgeCallbacks(
                http:
                    (
                      String method,
                      String url,
                      Map<String, String>? headers,
                      Object? body,
                      Map<String, Object?>? reqCopyWith,
                      int maxBodyBytes,
                    ) async {
                      final Object? res = await callHost('http', <String, Object?>{
                        'method': method,
                        'url': url,
                        'headers': headers,
                        'body': body,
                        'reqCopyWith': reqCopyWith,
                        'maxBodyBytes': maxBodyBytes,
                      });
                      return Map<String, Object?>.from(res! as Map<Object?, Object?>);
                    },
                webview: (String url, Map<String, String> headers, List<String> scripts, int timeoutSeconds) async {
                  final Object? res = await callHost('webview', <String, Object?>{
                    'url': url,
                    'headers': headers,
                    'scripts': scripts,
                    'timeoutSeconds': timeoutSeconds,
                  }, pauseDeadline: true);
                  return res?.toString() ?? '';
                },
                extract: (String name, List<Object?> args) => callHost('extract', <String, Object?>{
                  'name': name,
                  'args': args,
                }),
                createHlsProxyUrl: (String url, Map<String, String> headers) async {
                  final Object? res = await callHost('hlsProxy', <String, Object?>{
                    'url': url,
                    'headers': headers,
                  });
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
              ),
            );
            final Uint8List bytes = (raw['bytes']! as TransferableTypedData).materialize().asUint8List();
            final binding = ArtifactBinding.fromJson(
              Map<String, Object?>.from(raw['binding']! as Map<Object?, Object?>),
            );
            final source = MSource.fromJson(Map<String, Object?>.from(raw['source']! as Map<Object?, Object?>));
            final settings = raw['settings']! as SettingsSnapshot;
            final MangayomiLoadedInfo info = await h.load(
              bytes: bytes,
              binding: binding,
              source: source,
              settings: settings,
              cancel: cancel,
            );
            return <String, Object?>{
              'supportsLatest': info.supportsLatest,
              'baseUrl': info.baseUrl,
              'headers': info.headers,
              'preferences': <Map<String, Object?>>[for (final SourcePreference p in info.preferences) p.toJson()],
            };
          });
        case 'updateSettings':
          await runOp(id, (CancellationToken _) async {
            host!.updateSettings(raw['settings']! as SettingsSnapshot);
            return const <String, Object?>{};
          });
        case 'getHeaders':
          await runOp(id, (CancellationToken cancel) async {
            final Map<String, String> headers = await host!.getHeaders(raw['url']! as String, cancel: cancel);
            return <String, Object?>{'headers': headers};
          });
        case 'getPopular':
          await runOp(id, (CancellationToken cancel) async {
            final MPages pages = await host!.getPopular(raw['page']! as int, cancel: cancel);
            return pages.toJson();
          });
        case 'getLatestUpdates':
          await runOp(id, (CancellationToken cancel) async {
            final MPages pages = await host!.getLatestUpdates(raw['page']! as int, cancel: cancel);
            return pages.toJson();
          });
        case 'search':
          await runOp(id, (CancellationToken cancel) async {
            final List<Object?> filters = fromJsonFilterValuesToList(raw['filters']! as List<Object?>);
            final MPages pages = await host!.search(
              raw['query']! as String,
              raw['page']! as int,
              filters,
              cancel: cancel,
            );
            return pages.toJson();
          });
        case 'getDetail':
          await runOp(id, (CancellationToken cancel) async {
            final MManga manga = await host!.getDetail(raw['url']! as String, cancel: cancel);
            return manga.toJson();
          });
        case 'getPageList':
          await runOp(id, (CancellationToken cancel) async {
            final List<MPageUrl> pages = await host!.getPageList(raw['url']! as String, cancel: cancel);
            return <String, Object?>{
              'pages': <Map<String, Object?>>[for (final MPageUrl p in pages) p.toJson()],
            };
          });
        case 'getVideoList':
          await runOp(id, (CancellationToken cancel) async {
            final List<MVideo> videos = await host!.getVideoList(raw['url']! as String, cancel: cancel);
            return <String, Object?>{
              'videos': <Map<String, Object?>>[for (final MVideo v in videos) v.toJson()],
            };
          });
        case 'getHtmlContent':
          await runOp(id, (CancellationToken cancel) async {
            final String html = await host!.getHtmlContent(
              raw['name']! as String,
              raw['url']! as String,
              cancel: cancel,
            );
            return <String, Object?>{'html': html};
          });
        case 'cleanHtmlContent':
          await runOp(id, (CancellationToken cancel) async {
            final String html = await host!.cleanHtmlContent(raw['html']! as String, cancel: cancel);
            return <String, Object?>{'html': html};
          });
        case 'getFilterList':
          await runOp(id, (CancellationToken cancel) async {
            final List<Object?> filters = await host!.getFilterList(cancel: cancel);
            return <String, Object?>{'filters': filterValuesListToJson(filters)};
          });
        case 'getSourcePreferences':
          await runOp(id, (CancellationToken cancel) async {
            final List<SourcePreference> prefs = await host!.getSourcePreferences(cancel: cancel);
            return <String, Object?>{
              'preferences': <Map<String, Object?>>[for (final SourcePreference p in prefs) p.toJson()],
            };
          });
      }
    });
  });
}

/// Bounds cumulative `pauseDeadline` duration per operation so repeated browser
/// or Cloudflare calls cannot freeze the operation deadline indefinitely.
final class _BoundedDeadlinePauser {
  _BoundedDeadlinePauser({
    required this.maxPauseBudget,
    required this.onPause,
    required this.onResume,
  });

  final Duration maxPauseBudget;
  final void Function() onPause;
  final void Function() onResume;

  final Stopwatch _watch = Stopwatch();
  Timer? _budgetTimer;
  Duration _used = Duration.zero;
  int _activeDepth = 0;
  bool _currentlyPaused = false;

  void reset() {
    _cancelTimer();
    if (_currentlyPaused) {
      _currentlyPaused = false;
      onResume();
    }
    _watch
      ..stop()
      ..reset();
    _used = Duration.zero;
    _activeDepth = 0;
  }

  void acquire() {
    _activeDepth++;
    if (_activeDepth > 1 || _currentlyPaused) return;
    final Duration remaining = maxPauseBudget - _used;
    if (remaining <= Duration.zero) return;
    _currentlyPaused = true;
    _watch
      ..reset()
      ..start();
    onPause();
    _budgetTimer = Timer(remaining, _expireBudget);
  }

  void release() {
    if (_activeDepth == 0) return;
    _activeDepth--;
    if (_activeDepth > 0 || !_currentlyPaused) return;
    _cancelTimer();
    _watch.stop();
    _used += _watch.elapsed;
    _watch.reset();
    _currentlyPaused = false;
    onResume();
  }

  void _expireBudget() {
    _budgetTimer = null;
    if (!_currentlyPaused) return;
    _watch.stop();
    _used = maxPauseBudget;
    _watch.reset();
    _currentlyPaused = false;
    onResume();
  }

  void _cancelTimer() {
    _budgetTimer?.cancel();
    _budgetTimer = null;
  }
}
