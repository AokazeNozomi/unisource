import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/host/mangayomi_isolate_host_base.dart';
import 'package:mangayomi_plugin_loader/src/host/preferences_store.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_host.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Worker isolate entrypoint for the Mangayomi JS QuickJS-ng isolate host.
void mangayomiJsWorkerMain(List<Object?> init) {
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
