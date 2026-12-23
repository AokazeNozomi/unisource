import 'dart:async';
import 'dart:isolate';

import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/mangayomi_isolate_host_base.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_worker.dart';
import 'package:quickjs/quickjs.dart';
import 'package:unisource_runner/unisource_runner.dart';

export 'package:mangayomi_plugin_loader/src/host/mangayomi_isolate_host_base.dart' show MangayomiHlsProxyUrlResolver;

/// Runs one Mangayomi JavaScript extension inside a dedicated, killable Dart
/// worker [Isolate] on QuickJS-ng.
///
/// Network fetches, WebView calls, video extractors, EPUB downloads, and HLS
/// proxy resolution are serviced on the host isolate so replay clients, mocks,
/// and platform [BrowserPort]s work without crossing the isolate boundary.
final class MangayomiJsIsolateHost extends MangayomiIsolateHostBase {
  MangayomiJsIsolateHost._({
    required super.connection,
    required super.limits,
    required super.http,
    required super.browser,
    required super.extractors,
    required super.hlsProxyResolver,
    required super.maxBrowserCallsPerOperation,
    required super.onLog,
    required super.onSecret,
  });

  /// Default maximum number of browser/WebView calls permitted per operation.
  static const int defaultMaxBrowserCallsPerOperation = MangayomiIsolateHostBase.defaultMaxBrowserCallsPerOperation;

  /// Default cumulative deadline-pause budget per operation when no explicit
  /// pause budget is configured.
  static const Duration defaultMaxPauseBudget = MangayomiIsolateHostBase.defaultMaxPauseBudget;

  JsInterruptToken? _interruptToken;
  int _runningOpId = 0;

  @override
  String get workerLabel => 'Mangayomi JS';

  @override
  String get closedMessage => 'Mangayomi package closed';

  @override
  String get unexpectedExitMessage => 'Mangayomi JS worker isolate exited unexpectedly';

  /// Pauses the running operation's QuickJS deadline (e.g. while a visible
  /// Cloudflare browser challenge is shown).
  @override
  void pauseDeadline() {
    sendToWorker(const <String, Object?>{'op': 'pauseDeadline'});
  }

  /// Resumes the running operation's QuickJS deadline.
  @override
  void resumeDeadline() {
    sendToWorker(const <String, Object?>{'op': 'resumeDeadline'});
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
  }) {
    final Duration effectiveMaxPause = maxPauseBudget ?? defaultMaxPauseBudget;
    return MangayomiIsolateHostBase.spawnWorker<MangayomiJsIsolateHost>(
      entrypoint: mangayomiJsWorkerMain,
      buildInit: (SendPort hostPort) => <Object?>[
        hostPort,
        limits.memoryLimitBytes,
        limits.maxStackBytes,
        limits.operationDeadline.inMicroseconds,
        limits.jobSlice.inMicroseconds,
        effectiveMaxPause.inMicroseconds,
      ],
      debugName: 'mangayomi-js-source-worker',
      handshakeErrorMessage: 'Mangayomi JS worker isolate exited before completing handshake',
      buildHost: (MangayomiWorkerConnection connection) => MangayomiJsIsolateHost._(
        connection: connection,
        limits: limits,
        http: http,
        browser: browser,
        extractors: extractors ?? MangayomiExtractorRegistry(),
        hlsProxyResolver: hlsProxyResolver,
        maxBrowserCallsPerOperation: maxBrowserCallsPerOperation,
        onLog: onLog,
        onSecret: onSecret,
      ),
    );
  }

  @override
  void onCustomWorkerMessage(String kind, Map<Object?, Object?> msg) {
    switch (kind) {
      case 'token':
        _interruptToken?.release();
        _interruptToken = null;
        if (!isClosed) {
          final addr = msg['address']! as int;
          _interruptToken = addr == 0 ? null : JsInterruptToken.fromAddress(addr);
        }
      case 'opStart':
        _runningOpId = msg['id']! as int;
      case 'opEnd':
        if (_runningOpId == msg['id']) _runningOpId = 0;
    }
  }

  @override
  void onOperationCancel(
    int id,
    String reason,
    Completer<SourceOutcome<Map<String, Object?>>> completer,
    CancellationSource opCancel,
  ) {
    if (isClosed) return;
    opCancel.cancel(reason);
    if (_runningOpId == id || pendingCount == 1) {
      _interruptToken?.request();
    }
    sendToWorker(<String, Object?>{'op': 'cancel', 'id': id, 'reason': reason});
  }

  @override
  void onBeforeClose() {
    _interruptToken?.request();
    _interruptToken?.release();
    _interruptToken = null;
  }

  @override
  void onWorkerExited() {
    _interruptToken?.release();
    _interruptToken = null;
  }
}
