import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:paperback_plugin_loader/src/admission.dart';
import 'package:paperback_plugin_loader/src/host/browser.dart';
import 'package:paperback_plugin_loader/src/host/network.dart';
import 'package:paperback_plugin_loader/src/paperback_runtime.dart';
import 'package:paperback_plugin_loader/src/runtime/promise_bridge.dart';
import 'package:paperback_plugin_loader/src/runtime/quickjs_runtime.dart';
import 'package:paperback_plugin_loader/src/runtime/runtime_limits.dart';
import 'package:quickjs/quickjs.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Runs one Paperback bundle inside a dedicated, killable Dart worker
/// [Isolate] on QuickJS-ng (matching Aidoku's `WasmIsolate` architecture).
///
/// Network fetches and browser calls (`executeInWebView`, Cloudflare bypass)
/// are serviced on the host isolate so replay clients, mocks, and platform
/// [BrowserPort]s work directly without crossing the isolate boundary.
/// Cancelling or closing adopts the worker's native [JsInterruptToken] to
/// interrupt even synchronous JS loops immediately.
final class PaperbackIsolateHost {
  PaperbackIsolateHost._(
    this._isolate,
    this._toWorker,
    this._fromWorker,
    this._onExit,
    this._exited,
    this._http,
    this._browser,
    this._onLog,
  );

  final Isolate _isolate;
  final SendPort _toWorker;
  final ReceivePort _fromWorker;
  final ReceivePort _onExit;
  final Future<void> _exited;
  final PaperbackHttp _http;
  final PaperbackHostBrowser? _browser;
  final void Function(String line)? _onLog;

  final Map<int, Completer<SourceOutcome<Map<String, Object?>>>> _pending =
      <int, Completer<SourceOutcome<Map<String, Object?>>>>{};
  final Map<int, CancellationSource> _opCancels = <int, CancellationSource>{};
  JsInterruptToken? _interruptToken;
  int _runningOpId = 0;
  int _nextId = 1;
  bool _closed = false;

  static const Duration _closeGraceTimeout = Duration(milliseconds: 500);

  /// Default maximum number of browser/Cloudflare calls permitted per operation.
  static const int defaultMaxBrowserCallsPerOperation = 4;

  /// Default cumulative deadline-pause budget per operation when no explicit
  /// pause budget is configured.
  static const Duration defaultMaxPauseBudget = Duration(minutes: 2);

  bool get isClosed => _closed;

  /// Pauses the running operation's QuickJS deadline (e.g. during visible
  /// browser interaction).
  void pauseDeadline() {
    if (!_closed) _toWorker.send(const <String, Object?>{'op': 'pauseDeadline'});
  }

  /// Resumes the running operation's QuickJS deadline.
  void resumeDeadline() {
    if (!_closed) _toWorker.send(const <String, Object?>{'op': 'resumeDeadline'});
  }

  /// Spawns a worker isolate configured with [limits].
  static Future<PaperbackIsolateHost> spawn({
    required PaperbackRuntimeLimits limits,
    required PaperbackHttp http,
    PaperbackHostBrowser? browser,
    String userAgent = paperbackDefaultUserAgent,
    Duration? maxPauseBudget,
    int maxBrowserCallsPerOperation = defaultMaxBrowserCallsPerOperation,
    void Function(String line)? onLog,
  }) async {
    final Duration effectiveMaxPause = maxPauseBudget ?? defaultMaxPauseBudget;
    final fromWorker = ReceivePort();
    final onExit = ReceivePort();
    final ready = Completer<SendPort>();
    final exited = Completer<void>();
    Isolate? isolate;
    PaperbackIsolateHost? host;
    try {
      isolate = await Isolate.spawn(
        _workerMain,
        <Object?>[
          fromWorker.sendPort,
          limits.memoryLimitBytes,
          limits.maxStackBytes,
          limits.operationDeadline.inMicroseconds,
          limits.jobSlice.inMicroseconds,
          browser != null,
          userAgent,
          maxBrowserCallsPerOperation,
          effectiveMaxPause.inMicroseconds,
        ],
        onExit: onExit.sendPort,
        errorsAreFatal: false,
        debugName: 'paperback-source-worker',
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
          ready.completeError(StateError('Paperback worker isolate exited before completing handshake'));
        }
        host?._onWorkerExit();
      });
      final SendPort toWorker = await ready.future;
      return host = PaperbackIsolateHost._(
        isolate,
        toWorker,
        fromWorker,
        onExit,
        exited.future,
        http,
        browser,
        onLog,
      );
    } on Object {
      isolate?.kill(priority: Isolate.immediate);
      fromWorker.close();
      onExit.close();
      rethrow;
    }
  }

  /// Loads and verifies [bytes] inside the worker isolate.
  Future<SourceOutcome<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})>> load({
    required Uint8List bytes,
    required ArtifactBinding binding,
    required SettingsSnapshot settings,
    required String apiFamily,
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'load',
      'bytes': TransferableTypedData.fromList(<Uint8List>[bytes]),
      'binding': binding.toJson(),
      'settings': settings,
      'apiFamily': apiFamily,
    }, cancel: cancel);
    return reply.map((Map<String, Object?> ok) {
      final PaperbackApiFamily family = PaperbackApiFamily.fromWire(ok['family']! as String)!;
      final sources = <PaperbackLoadedSource>[
        for (final Object? raw in ok['sources']! as List<Object?>)
          switch (raw! as Map<String, Object?>) {
            final Map<String, Object?> s => PaperbackLoadedSource(
              sourceId: s['sourceId']! as String,
              name: s['name']! as String,
              language: s['language'] as String?,
              version: s['version'] as String?,
            ),
          },
      ];
      return (family: family, sources: sources);
    });
  }

  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'updateSettings',
      'settings': settings,
    }, cancel: cancel);
    return reply.map((_) {});
  }

  Future<SourceOutcome<PaperbackSearchPage>> search(
    String sourceId,
    String query,
    String? cursor, {
    List<FilterValue> filters = const <FilterValue>[],
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'search',
      'sourceId': sourceId,
      'query': query,
      'cursor': cursor,
      if (filters.isNotEmpty) 'filters': <Map<String, Object?>>[for (final FilterValue f in filters) f.toJson()],
    }, cancel: cancel);
    return reply.map(PaperbackSearchPage.fromJson);
  }

  Future<SourceOutcome<PaperbackDetailsResult>> details(
    String sourceId,
    String mangaId, {
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(
      <String, Object?>{'op': 'details', 'sourceId': sourceId, 'mangaId': mangaId},
      cancel: cancel,
    );
    return reply.map(PaperbackDetailsResult.fromJson);
  }

  Future<SourceOutcome<ChapterPageList>> chapterPages(
    String sourceId,
    String mangaId,
    String chapterId, {
    Map<String, Object?>? chapterContext,
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'chapterPages',
      'sourceId': sourceId,
      'mangaId': mangaId,
      'chapterId': chapterId,
      if (chapterContext != null) 'chapterContext': chapterContext,
    }, cancel: cancel);
    return reply.map(
      (Map<String, Object?> ok) => ChapterPageList(
        pages: <ChapterPage>[
          for (final Object? raw in ok['pages'] as List<Object?>? ?? const <Object?>[])
            if (raw is Map<Object?, Object?>) ChapterPage.fromJson(Map<String, Object?>.from(raw)),
        ],
      ),
    );
  }

  Future<SourceOutcome<List<CatalogListing>>> listings(String sourceId, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(
      <String, Object?>{'op': 'listings', 'sourceId': sourceId},
      cancel: cancel,
    );
    return reply.map(
      (Map<String, Object?> ok) => <CatalogListing>[
        for (final Object? raw in ok['listings'] as List<Object?>? ?? const <Object?>[])
          if (raw is Map<Object?, Object?>) CatalogListing.fromJson(Map<String, Object?>.from(raw)),
      ],
    );
  }

  Future<SourceOutcome<PaperbackSearchPage>> browse(
    String sourceId,
    String mode,
    String? listingId,
    String? cursor, {
    List<FilterValue> filters = const <FilterValue>[],
    CancellationToken? cancel,
  }) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(<String, Object?>{
      'op': 'browse',
      'sourceId': sourceId,
      'mode': mode,
      'listingId': listingId,
      'cursor': cursor,
      if (filters.isNotEmpty) 'filters': <Map<String, Object?>>[for (final FilterValue f in filters) f.toJson()],
    }, cancel: cancel);
    return reply.map(PaperbackSearchPage.fromJson);
  }

  Future<SourceOutcome<List<SourceFilterDescriptor>>> filters(String sourceId, {CancellationToken? cancel}) async {
    final SourceOutcome<Map<String, Object?>> reply = await _call(
      <String, Object?>{'op': 'filters', 'sourceId': sourceId},
      cancel: cancel,
    );
    return reply.map(
      (Map<String, Object?> ok) => <SourceFilterDescriptor>[
        for (final Object? raw in ok['filters'] as List<Object?>? ?? const <Object?>[])
          if (raw is Map<Object?, Object?>) SourceFilterDescriptor.fromJson(Map<String, Object?>.from(raw)),
      ],
    );
  }

  /// Gracefully disposes the QuickJS runtime inside the worker isolate before
  /// exiting, falling back to [Isolate.kill] after a bounded grace window.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _interruptToken?.request();
    _interruptToken?.release();
    _interruptToken = null;
    for (final CancellationSource c in _opCancels.values.toList()) {
      c.cancel('Paperback package closed');
    }
    _opCancels.clear();
    _failPending(const CancelledFailure('Paperback package closed'));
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
    if (_closed) return const SourceFailed<Map<String, Object?>>(CancelledFailure('Paperback package closed'));
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Map<String, Object?>>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final int id = _nextId++;
    final completer = Completer<SourceOutcome<Map<String, Object?>>>();
    final opCancel = CancellationSource();
    _pending[id] = completer;
    _opCancels[id] = opCancel;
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

  Future<void> _handleHostCall(Map<Object?, Object?> msg) async {
    final callId = msg['callId']! as int;
    final opId = msg['opId']! as int;
    final kind = msg['kind']! as String;
    final CancellationToken cancel = _opCancels[opId]?.token ?? CancellationToken.none;
    try {
      final Map<String, Object?> result;
      switch (kind) {
        case 'fetch':
          final int missesBefore = _http.captureMisses.length;
          result = await _http.exchange(
            Map<String, Object?>.from(msg['wire']! as Map<Object?, Object?>),
            maxBodyBytes: msg['maxBodyBytes']! as int,
            cancel: cancel,
          );
          if (_http.captureMisses.length > missesBefore) {
            throw PaperbackBrowserException(
              SourceErrorFailure('No committed capture for: ${_http.captureMisses.sublist(missesBefore).join(', ')}'),
            );
          }
        case 'webview':
          final PaperbackHostBrowser? b = _browser;
          if (b == null) {
            throw const PaperbackBrowserException(
              CapabilityUnavailableFailure('executeInWebView', 'No browser port on this host'),
            );
          }
          result = await b.executeInWebView(
            msg['sourceId']! as String,
            Map<String, Object?>.from(msg['spec']! as Map<Object?, Object?>),
            cancel,
          );
        case 'cloudflareBypass':
          final PaperbackHostBrowser? b = _browser;
          if (b == null) {
            throw const PaperbackBrowserException(
              InteractionRequiredFailure('The source needs a Cloudflare bypass and this host has no browser'),
            );
          }
          result = await b.bypassCloudflare(
            msg['sourceId']! as String,
            Map<String, Object?>.from(msg['spec']! as Map<Object?, Object?>),
            cancel,
          );
        default:
          throw StateError('Unknown host call "$kind"');
      }
      if (!_closed) _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'ok': result});
    } on PaperbackBrowserException catch (e) {
      if (!_closed) {
        _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'failure': e.failure});
      }
    } on Object catch (e) {
      if (!_closed) {
        _toWorker.send(<String, Object?>{'op': 'hostReply', 'callId': callId, 'error': '$e'});
      }
    }
  }

  void _onWorkerExit() {
    _interruptToken?.release();
    _interruptToken = null;
    if (_closed) return;
    _closed = true;
    _failPending(const RuntimeUnavailableFailure('Paperback worker isolate exited unexpectedly'));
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

void _workerMain(List<Object?> init) {
  final toHost = init[0]! as SendPort;
  final limits = PaperbackRuntimeLimits(
    memoryLimitBytes: init[1]! as int,
    maxStackBytes: init[2]! as int,
    operationDeadline: Duration(microseconds: init[3]! as int),
    jobSlice: Duration(microseconds: init[4]! as int),
  );
  final hasBrowser = init[5]! as bool;
  final userAgent = init[6]! as String;
  final maxBrowserCallsPerOperation = init[7]! as int;
  final maxPauseBudget = Duration(microseconds: init[8]! as int);

  final inbox = ReceivePort();
  toHost.send(inbox.sendPort);

  final hostReplies = <int, Completer<Map<String, Object?>>>{};
  final cancels = <int, CancellationSource>{};
  final queuedOps = <int>{};
  var nextHostCall = 1;
  var currentOpId = 0;
  var opBrowserCalls = 0;
  var closing = false;

  SourceJsRuntime? runtime;
  PaperbackSourceHost? host;
  var chain = Future<void>.value();
  final pauser = _BoundedDeadlinePauser(
    maxPauseBudget: maxPauseBudget,
    onPause: () => runtime?.pauseDeadline(),
    onResume: () => runtime?.resumeDeadline(),
  );

  Future<Map<String, Object?>> callHost(String kind, Map<String, Object?> args, {bool pauseDeadline = false}) async {
    if (closing) throw const HostCallError('[cancelled] Paperback package closed');
    if (pauseDeadline) {
      opBrowserCalls++;
      if (opBrowserCalls > maxBrowserCallsPerOperation) {
        throw HostCallError(
          '[resource-limit] Exceeded maximum browser calls per operation ($maxBrowserCallsPerOperation)',
        );
      }
    }
    final int callId = nextHostCall++;
    final completer = Completer<Map<String, Object?>>();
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
    opBrowserCalls = 0;
    pauser.reset();
    toHost.send(<String, Object?>{'t': 'opStart', 'id': id});
    try {
      final Map<String, Object?> ok = await body(cancel.token);
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'ok': ok});
    } on PaperbackRuntimeException catch (e) {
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
        c.cancel('Paperback package closed');
      }
      cancels.clear();
      queuedOps.clear();
      for (final Completer<Map<String, Object?>> c in hostReplies.values.toList()) {
        if (!c.isCompleted) c.completeError(const HostCallError('[cancelled] Paperback package closed'));
      }
      hostReplies.clear();
      runtime?.requestInterrupt();
      host?.dispose();
      unawaited(
        chain.catchError((Object _) {}).whenComplete(() {
          host?.dispose();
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
      final Completer<Map<String, Object?>>? c = hostReplies.remove(callId);
      if (c == null || c.isCompleted) return;
      final Object? failure = raw['failure'];
      if (failure is SourceFailure) {
        c.completeError(PaperbackBrowserException(failure));
      } else if (raw['error'] != null) {
        c.completeError(HostCallError('${raw['error']}'));
      } else {
        c.complete(Map<String, Object?>.from(raw['ok']! as Map<Object?, Object?>));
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
              name: 'paperback',
              log: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
            );
            toHost.send(<String, Object?>{'t': 'token', 'address': rt.interruptTokenAddress});
            final PaperbackSourceHost h = host = PaperbackSourceHost(
              runtime: rt,
              fetch: (Map<String, Object?> wire, int maxBodyBytes) => callHost(
                'fetch',
                <String, Object?>{'wire': wire, 'maxBodyBytes': maxBodyBytes},
              ),
              browser: !hasBrowser
                  ? null
                  : PaperbackHostBrowser(
                      executeInWebView: (String sourceId, Map<String, Object?> spec, CancellationToken _) => callHost(
                        'webview',
                        <String, Object?>{'sourceId': sourceId, 'spec': spec},
                        pauseDeadline: true,
                      ),
                      bypassCloudflare: (String sourceId, Map<String, Object?> spec, CancellationToken _) => callHost(
                        'cloudflareBypass',
                        <String, Object?>{'sourceId': sourceId, 'spec': spec},
                        pauseDeadline: true,
                      ),
                    ),
              userAgent: userAgent,
              log: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
            );
            final Uint8List bytes = (raw['bytes']! as TransferableTypedData).materialize().asUint8List();
            final binding = ArtifactBinding.fromJson(
              Map<String, Object?>.from(raw['binding']! as Map<Object?, Object?>),
            );
            final settings = raw['settings']! as SettingsSnapshot;
            final List<PaperbackLoadedSource> sources = await h.load(
              bytes,
              binding,
              settings,
              apiFamily: raw['apiFamily'] as String?,
              cancel: cancel,
            );
            return <String, Object?>{
              'family': h.family.wire,
              'sources': <Object?>[
                for (final PaperbackLoadedSource s in sources)
                  <String, Object?>{
                    'sourceId': s.sourceId,
                    'name': s.name,
                    'language': s.language,
                    'version': s.version,
                  },
              ],
            };
          });
        case 'updateSettings':
          await runOp(id, (CancellationToken cancel) async {
            final settings = raw['settings']! as SettingsSnapshot;
            await host!.updateSettings(settings, cancel: cancel);
            return const <String, Object?>{};
          });
        case 'search':
          await runOp(id, (CancellationToken cancel) async {
            final List<FilterValue> filters = _decodeFilters(raw['filters']);
            final PaperbackSearchPage page = await host!.withCancel(
              cancel,
              () => host!.search(
                raw['sourceId']! as String,
                raw['query']! as String,
                raw['cursor'] as String?,
                filters: filters,
                cancel: cancel,
              ),
            );
            return page.toJson();
          });
        case 'details':
          await runOp(id, (CancellationToken cancel) async {
            final PaperbackDetailsResult result = await host!.withCancel(
              cancel,
              () => host!.details(raw['sourceId']! as String, raw['mangaId']! as String, cancel: cancel),
            );
            return result.toJson();
          });
        case 'chapterPages':
          await runOp(id, (CancellationToken cancel) async {
            final Object? rawCtx = raw['chapterContext'];
            final ChapterPageList pages = await host!.withCancel(
              cancel,
              () => host!.chapterPages(
                raw['sourceId']! as String,
                raw['mangaId']! as String,
                raw['chapterId']! as String,
                chapterContext: rawCtx is Map<Object?, Object?> ? Map<String, Object?>.from(rawCtx) : null,
                cancel: cancel,
              ),
            );
            return <String, Object?>{
              'pages': <Map<String, Object?>>[for (final ChapterPage p in pages.pages) p.toJson()],
            };
          });
        case 'listings':
          await runOp(id, (CancellationToken cancel) async {
            final List<CatalogListing> listings = await host!.withCancel(
              cancel,
              () => host!.listings(raw['sourceId']! as String, cancel: cancel),
            );
            return <String, Object?>{
              'listings': <Map<String, Object?>>[for (final CatalogListing l in listings) l.toJson()],
            };
          });
        case 'browse':
          await runOp(id, (CancellationToken cancel) async {
            final List<FilterValue> filters = _decodeFilters(raw['filters']);
            final PaperbackSearchPage page = await host!.withCancel(
              cancel,
              () => host!.browse(
                raw['sourceId']! as String,
                raw['mode']! as String,
                raw['listingId'] as String?,
                raw['cursor'] as String?,
                filters: filters,
                cancel: cancel,
              ),
            );
            return page.toJson();
          });
        case 'filters':
          await runOp(id, (CancellationToken cancel) async {
            final List<SourceFilterDescriptor> filters = await host!.withCancel(
              cancel,
              () => host!.filters(raw['sourceId']! as String, cancel: cancel),
            );
            return <String, Object?>{
              'filters': <Map<String, Object?>>[for (final SourceFilterDescriptor f in filters) f.toJson()],
            };
          });
      }
    });
  });
}

List<FilterValue> _decodeFilters(Object? raw) => <FilterValue>[
  for (final Object? item in raw as List<Object?>? ?? const <Object?>[])
    if (item is Map<Object?, Object?>) FilterValue.fromJson(Map<String, Object?>.from(item)),
];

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
