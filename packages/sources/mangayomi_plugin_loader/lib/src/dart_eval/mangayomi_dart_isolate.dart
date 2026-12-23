import 'dart:async';
import 'dart:isolate';

import 'package:mangayomi_plugin_loader/src/dart_eval/mangayomi_dart_worker.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/mangayomi_isolate_host_base.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Runs one Mangayomi Dart extension (`sourceCodeLanguage: 0`) inside a
/// dedicated, killable Dart worker [Isolate] using sandboxed `d4rt`.
///
/// Enforces operation deadlines by killing the isolate if an operation
/// overruns [JsRuntimeLimits.operationDeadline] (excluding paused WebView
/// interaction windows), and routes every HTTP, WebView, extractor, and EPUB
/// call back to the host isolate.
final class MangayomiDartIsolateHost extends MangayomiIsolateHostBase {
  MangayomiDartIsolateHost._({
    required super.connection,
    required super.limits,
    required super.http,
    required super.browser,
    required super.extractors,
    required super.hlsProxyResolver,
    required super.maxBrowserCallsPerOperation,
    required this._maxPauseBudget,
    required super.onLog,
    required super.onSecret,
  });

  /// Default maximum number of browser/WebView calls permitted per operation.
  static const int defaultMaxBrowserCallsPerOperation = MangayomiIsolateHostBase.defaultMaxBrowserCallsPerOperation;

  /// Default cumulative deadline-pause budget per operation when no explicit
  /// pause budget is configured.
  static const Duration defaultMaxPauseBudget = MangayomiIsolateHostBase.defaultMaxPauseBudget;

  final Duration _maxPauseBudget;
  final Map<int, MangayomiPausableDeadline> _opDeadlines = <int, MangayomiPausableDeadline>{};

  @override
  String get workerLabel => 'Mangayomi Dart';

  @override
  String get closedMessage => 'Mangayomi Dart package closed';

  @override
  String get unexpectedExitMessage => 'Mangayomi Dart worker isolate exited unexpectedly';

  /// Pauses deadlines for active operations (e.g. while a visible browser
  /// interaction window is open).
  @override
  void pauseDeadline() {
    for (final MangayomiPausableDeadline d in _opDeadlines.values) {
      d.pause();
    }
  }

  /// Resumes deadlines paused by [pauseDeadline].
  @override
  void resumeDeadline() {
    for (final MangayomiPausableDeadline d in _opDeadlines.values) {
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
  }) {
    final Duration effectiveMaxPause = maxPauseBudget ?? defaultMaxPauseBudget;
    return MangayomiIsolateHostBase.spawnWorker<MangayomiDartIsolateHost>(
      entrypoint: mangayomiDartWorkerMain,
      buildInit: (SendPort hostPort) => <Object?>[
        hostPort,
        limits.memoryLimitBytes,
        limits.maxStackBytes,
        limits.operationDeadline.inMicroseconds,
        limits.jobSlice.inMicroseconds,
      ],
      debugName: 'mangayomi-dart-source-worker',
      handshakeErrorMessage: 'Mangayomi Dart worker isolate exited before completing handshake',
      buildHost: (MangayomiWorkerConnection connection) => MangayomiDartIsolateHost._(
        connection: connection,
        limits: limits,
        http: http,
        browser: browser,
        extractors: extractors ?? MangayomiExtractorRegistry(),
        hlsProxyResolver: hlsProxyResolver,
        maxBrowserCallsPerOperation: maxBrowserCallsPerOperation,
        maxPauseBudget: effectiveMaxPause,
        onLog: onLog,
        onSecret: onSecret,
      ),
    );
  }

  @override
  void onOperationStart(int id, Completer<SourceOutcome<Map<String, Object?>>> completer) {
    _opDeadlines[id] = MangayomiPausableDeadline(limits.operationDeadline, _maxPauseBudget, () {
      if (!completer.isCompleted) {
        completer.complete(
          SourceFailed<Map<String, Object?>>(
            TimeoutFailure('Mangayomi Dart operation exceeded ${limits.operationDeadline.inMilliseconds} ms'),
          ),
        );
        unawaited(close());
      }
    });
  }

  @override
  void onOperationCancel(
    int id,
    String reason,
    Completer<SourceOutcome<Map<String, Object?>>> completer,
    CancellationSource opCancel,
  ) {
    opCancel.cancel(reason);
    _opDeadlines[id]?.cancel();
    completer.complete(SourceFailed<Map<String, Object?>>(CancelledFailure(reason)));
    sendToWorker(<String, Object?>{'op': 'cancel', 'id': id, 'reason': reason});
  }

  @override
  void onOperationFinally(int id) {
    _opDeadlines.remove(id)?.cancel();
  }

  @override
  Future<T> runWebViewHostCall<T>(int opId, Future<T> Function() body) async {
    final MangayomiPausableDeadline? opDeadline = _opDeadlines[opId];
    opDeadline?.pause();
    try {
      return await body();
    } finally {
      opDeadline?.resume();
    }
  }

  @override
  void onBeforeClose() {
    for (final MangayomiPausableDeadline d in _opDeadlines.values) {
      d.cancel();
    }
    _opDeadlines.clear();
  }

  @override
  void onWorkerExited() {
    for (final MangayomiPausableDeadline d in _opDeadlines.values) {
      d.cancel();
    }
    _opDeadlines.clear();
  }
}
