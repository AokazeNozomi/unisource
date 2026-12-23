import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_webview/src/desktop_browser_session.dart';
import 'package:unisource_webview/src/helper_process.dart';

export 'package:unisource_webview/src/desktop_browser_session.dart' show DesktopBrowserSession;

/// Configuration of a [DesktopBrowserPort]. Every time bound is supplied by
/// the caller (KTD25); none has a default.
@immutable
final class DesktopWebViewConfig {
  const DesktopWebViewConfig({
    required this.helperExecutable,
    required this.dataRoot,
    required this.startupTimeout,
    required this.shutdownGrace,
    this.expectedSha256,
    this.allowVisibleWindows = true,
    this.offline = false,
    this.testHooks = false,
    this.launcher,
    this.onLog,
    this.extraArguments = const <String>[],
    this.wipeRetry,
  });

  /// The verified helper binary (see `RuntimeArtifactManifest`).
  final File helperExecutable;

  /// Optional lowercase hex SHA-256 digest re-verified immediately before
  /// every `HelperProcess.start`.
  final String? expectedSha256;

  /// Parent of the helper's per-process data directories; stale ones are
  /// wiped when a helper starts (KTD20).
  final Directory dataRoot;

  /// How long a starting helper may take to report ready.
  final Duration startupTimeout;

  /// How long a helper may take to exit after `shutdown` before it is killed.
  final Duration shutdownGrace;

  /// When false (unattended runs), [BrowserSession.showForInteraction]
  /// returns [BrowserInteractionRequired] without opening a window.
  final bool allowVisibleWindows;

  /// Replay mode: the helper blocks every non-loopback request, so a test can
  /// never reach a server.
  final bool offline;

  /// Enables helper test operations (`debugRequestClose`).
  final bool testHooks;

  final HelperLauncher? launcher;

  /// Receives helper stderr lines; pass a redacting sink (KTD9).
  final void Function(String line)? onLog;

  /// Appended to the helper's arguments (tests).
  final List<String> extraArguments;

  /// How long [DesktopBrowserPort.wipeAllSourceData] keeps retrying a stale
  /// data directory that is still in use (a dead helper's browser processes
  /// releasing files), or `null` for a single attempt.
  final Duration? wipeRetry;
}

/// `BrowserPort` over one `desktop_webview_helper` process (KTD20).
///
/// One port (and so one helper process) serves one conversion; each source
/// session is a separate WebView with its own ephemeral store. The helper is
/// started on first use; if it dies, open sessions resolve as cancelled and
/// the next [openSession] starts a fresh helper, whose start-up wipe removes
/// anything the dead one left behind.
class DesktopBrowserPort implements BrowserPort, DesktopBrowserPortHost {
  DesktopBrowserPort(this.config);

  final DesktopWebViewConfig config;

  Future<HelperStart>? _starting;
  HelperProcess? _helper;
  StreamSubscription<Map<String, Object?>>? _eventSub;
  final Map<String, DesktopBrowserSession> _sessions = <String, DesktopBrowserSession>{};
  final List<SourceIdentity> _opened = <SourceIdentity>[];
  int _validFrom = 0;
  int _nextSession = 0;
  bool _disposed = false;

  /// Info from the running helper's `ready` event, if one is running.
  HelperInfo? get helperInfo => _helper?.info;

  @override
  int get validFrom => _validFrom;

  @override
  bool get allowVisibleWindows => config.allowVisibleWindows;

  @override
  bool get testHooks => config.testHooks;

  @override
  void Function(String line)? get onLog => config.onLog;

  @override
  void removeSession(String id) => _sessions.remove(id);

  List<String> get helperArguments => <String>[
    '--data-root',
    config.dataRoot.path,
    if (config.offline) '--offline',
    if (config.testHooks) '--test-hooks',
    ...config.extraArguments,
  ];

  /// Starts the helper if it is not running. Returns the failure outcome
  /// (typed for [operation]) when it cannot run.
  Future<(HelperProcess?, BrowserOutcome<T>?)> ensureHelper<T>(String operation) async {
    if (_disposed) return (null, BrowserCancelled<T>('Browser port disposed'));
    final HelperProcess? running = _helper;
    if (running != null && running.isAlive) return (running, null);
    final Future<HelperStart> starting = _starting ??= HelperProcess.start(
      executable: config.helperExecutable.path,
      arguments: helperArguments,
      startupTimeout: config.startupTimeout,
      expectedSha256: config.expectedSha256,
      launcher: config.launcher,
      onLog: config.onLog,
    );
    final HelperStart started = await starting;
    if (identical(_starting, starting)) _starting = null;
    if (_disposed) {
      return (null, BrowserCancelled<T>('Browser port disposed'));
    }
    switch (started) {
      case HelperStarted(:final HelperProcess process):
        if (!identical(_helper, process)) {
          unawaited(_eventSub?.cancel());
          _helper = process;
          _eventSub = process.events.listen(dispatchHelperEvent);
          unawaited(process.gone.then((String reason) => handleHelperGone(process, reason)));
        }
        return (process, null);
      case HelperFatal(:final String code, :final String message):
        return (null, BrowserCapabilityUnavailable<T>(operation, 'Browser helper cannot run ($code): $message'));
      case HelperLaunchFailed(:final String message):
        return (null, BrowserCapabilityUnavailable<T>(operation, 'Browser helper failed to start: $message'));
    }
  }

  void dispatchHelperEvent(Map<String, Object?> event) {
    final id = event['session'] as String?;
    final DesktopBrowserSession? session = id == null ? null : _sessions[id];
    session?.handleEvent(event);
  }

  void handleHelperGone(HelperProcess process, String reason) {
    if (!identical(_helper, process)) return;
    _helper = null;
    unawaited(_eventSub?.cancel());
    _eventSub = null;
    final dead = <DesktopBrowserSession>[
      for (final DesktopBrowserSession s in _sessions.values)
        if (identical(s.helper, process)) s,
    ];
    for (final s in dead) {
      _sessions.remove(s.id);
      s.terminate('browser helper exited: $reason', helperDied: true);
    }
  }

  @override
  Future<BrowserOutcome<void>> wipeAllSourceData() async {
    final (HelperProcess? helper, BrowserOutcome<void>? failed) = await ensureHelper<void>('wipeAllSourceData');
    if (helper == null) return failed!;
    return switch (await helper.request('wipe', <String, Object?>{
      if (config.wipeRetry != null) 'retryMs': config.wipeRetry!.inMilliseconds,
    })) {
      HelperOk() => const BrowserCompleted<void>(null),
      HelperError(:final String message) => BrowserCapabilityUnavailable<void>('wipeAllSourceData', message),
      HelperGone(:final String reason) => BrowserCancelled<void>(reason),
    };
  }

  @override
  Future<BrowserOutcome<BrowserSession>> openSession(BrowserSessionRequest request, {CancellationToken? cancel}) async {
    if (_disposed) return const BrowserCancelled<BrowserSession>('Browser port disposed');
    if (request.generation < _validFrom) {
      return BrowserCancelled<BrowserSession>('Generation ${request.generation} is fenced');
    }
    if (cancel?.isCancelled ?? false) return BrowserCancelled<BrowserSession>(cancel!.reason ?? 'cancelled');
    final (HelperProcess? helper, BrowserOutcome<BrowserSession>? failed) = await ensureHelper<BrowserSession>(
      'openSession',
    );
    if (helper == null) return failed!;
    final id = 's${++_nextSession}';
    final HelperReply reply = await helper.request('open', <String, Object?>{
      'session': id,
      'userAgent': ?request.userAgent,
      'title': 'Source browser: ${request.source.sourceId}',
    });
    switch (reply) {
      case HelperOk():
        final session = DesktopBrowserSession(
          host: this,
          helper: helper,
          id: id,
          source: request.source,
          generation: request.generation,
        );
        if (request.generation < _validFrom || (cancel?.isCancelled ?? false) || _disposed) {
          // Fenced or cancelled while the WebView was being created.
          unawaited(helper.request('close', <String, Object?>{'session': id}));
          return BrowserCancelled<BrowserSession>(cancel?.reason ?? 'Generation ${request.generation} is fenced');
        }
        _sessions[id] = session;
        _opened.add(request.source);
        return BrowserCompleted<BrowserSession>(session);
      case HelperError(:final String code, :final String message):
        return switch (code) {
          'interaction-required' => BrowserInteractionRequired<BrowserSession>(message),
          // The helper is shutting down (port disposal) or the open was dropped.
          'cancelled' || 'session-closed' => BrowserCancelled<BrowserSession>(message),
          _ => BrowserCapabilityUnavailable<BrowserSession>('openSession', message),
        };
      case HelperGone(:final String reason):
        return BrowserCancelled<BrowserSession>(reason);
    }
  }

  @override
  Future<void> fence(int generation) async {
    if (generation > _validFrom) _validFrom = generation;
    final stale = <DesktopBrowserSession>[
      for (final DesktopBrowserSession s in _sessions.values)
        if (s.generation < _validFrom) s,
    ];
    await Future.wait(<Future<void>>[
      for (final DesktopBrowserSession s in stale) s.fenceClose('Generation ${s.generation} is fenced'),
    ]);
  }

  /// Closes every session and shuts the helper down (conversion end). An
  /// unresponsive helper is killed once [DesktopWebViewConfig.shutdownGrace]
  /// has passed, whether it hangs in a session close or in shutdown.
  Future<void> dispose() async {
    _disposed = true;
    final Future<HelperStart>? starting = _starting;
    if (starting != null) {
      final HelperStart started = await starting;
      if (identical(_starting, starting)) _starting = null;
      if (started case HelperStarted(:final HelperProcess process) when _helper == null) {
        _helper = process;
      }
    }
    final HelperProcess? helper = _helper;
    final List<DesktopBrowserSession> open = _sessions.values.toList();
    final bool closed = await Future.wait(<Future<void>>[for (final DesktopBrowserSession s in open) s.close()])
        .then((_) => true)
        .timeout(config.shutdownGrace, onTimeout: () => false);
    _helper = null;
    await _eventSub?.cancel();
    _eventSub = null;
    if (helper == null) return;
    if (closed) {
      await helper.shutdown(grace: config.shutdownGrace);
    } else {
      config.onLog?.call('[desktop_webview] sessions did not close within ${config.shutdownGrace}; killing the helper');
      await helper.kill();
    }
  }

  /// Kills the helper without closing sessions (crash simulation).
  @visibleForTesting
  Future<void> debugKillHelper() async => _helper?.kill();

  /// The running helper, for tests that speak to it directly.
  @visibleForTesting
  HelperProcess? get debugHelper => _helper;

  /// The source of every session this port opened, in order.
  @visibleForTesting
  List<SourceIdentity> get debugOpenedSources => List<SourceIdentity>.unmodifiable(_opened);

  /// Number of sessions currently open.
  @visibleForTesting
  int get debugOpenSessions => _sessions.length;

  /// Open sessions whose interaction window is shown (or being shown).
  @visibleForTesting
  Iterable<DesktopBrowserSession> get debugShowingSessions =>
      _sessions.values.where((DesktopBrowserSession s) => s.isShowing);
}
