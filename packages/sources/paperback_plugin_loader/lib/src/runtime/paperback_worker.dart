import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:paperback_plugin_loader/src/host/browser.dart';
import 'package:paperback_plugin_loader/src/paperback_runtime.dart';
import 'package:paperback_plugin_loader/src/runtime/promise_bridge.dart';
import 'package:paperback_plugin_loader/src/runtime/quickjs_runtime.dart';
import 'package:paperback_plugin_loader/src/runtime/runtime_limits.dart';
import 'package:unisource_api/unisource_api.dart';

/// Entrypoint for the dedicated Paperback QuickJS worker isolate.
void paperbackWorkerMain(List<Object?> init) {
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
