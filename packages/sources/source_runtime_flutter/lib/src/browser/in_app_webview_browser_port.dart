import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:source_runtime/source_contracts.dart';
import 'package:source_runtime_flutter/src/browser/in_app_webview_overlay.dart';
import 'package:source_runtime_flutter/src/browser/in_app_webview_session.dart';

export 'in_app_webview_session.dart' show InAppWebViewBrowserSession;

/// Configuration of [InAppWebViewBrowserPort].
@immutable
final class InAppWebViewBrowserConfig {
  const InAppWebViewBrowserConfig({
    this.allowInteraction = true,
    this.navigatorKey,
    this.offlineAllowedHosts,
    this.inspectable = false,
    this.onLog,
  });

  /// Whether [BrowserSession.showForInteraction] may present the WebView to
  /// the user. `false` for unattended runs.
  final bool allowInteraction;

  /// Root navigator key whose [Overlay] hosts visible interaction views.
  /// When `null` (or unmounted), sessions fall back to [HeadlessInAppWebView].
  final GlobalKey<NavigatorState>? navigatorKey;

  /// Replay/test mode: when non-null, only requests to these hosts are
  /// permitted; all other http(s) requests are blocked.
  final Set<String>? offlineAllowedHosts;

  /// Enables remote WebView inspection in debug builds.
  final bool inspectable;

  /// Diagnostic sink (redacted by the composition root).
  final void Function(String line)? onLog;
}

/// Shared Flutter [BrowserPort] backed by `flutter_inappwebview` (OS-builtin
/// WebView on Android and WKWebView on iOS, no external browser required).
///
/// Sessions prefer hosting their `InAppWebView` inside the root [Overlay]
/// (parked offscreen while hidden and expanded to a modal scaffold during
/// [BrowserSession.showForInteraction]) so the native WebView and its DOM,
/// cookies and JS state survive show/hide transitions without disposal. When
/// no Flutter [Overlay] is mounted (headless tests), sessions fall back to
/// [HeadlessInAppWebView].
final class InAppWebViewBrowserPort implements BrowserPort {
  InAppWebViewBrowserPort({this.config = const InAppWebViewBrowserConfig()});

  final InAppWebViewBrowserConfig config;

  final Set<InAppWebViewBrowserSession> _sessions = <InAppWebViewBrowserSession>{};
  SourceIdentity? _activeStorageSource;
  int _nextSession = 1;
  int _validFrom = 0;
  bool _backgrounded = false;
  bool _disposed = false;
  _LifecycleObserver? _observer;

  /// Currently open sessions (for resource-leak checks in tests).
  Set<InAppWebViewBrowserSession> get sessions => Set<InAppWebViewBrowserSession>.unmodifiable(_sessions);

  /// Whether the app is currently backgrounded.
  bool get isBackgrounded => _backgrounded;

  /// Cancels pending operations while backgrounded and refuses new ones until
  /// the app returns to the foreground (KTD12/KTD18).
  void setBackgrounded(bool backgrounded) {
    if (_backgrounded == backgrounded) return;
    _backgrounded = backgrounded;
    if (backgrounded) {
      for (final InAppWebViewBrowserSession s in _sessions.toList()) {
        s.cancelAllOperations('app-backgrounded');
      }
    }
  }

  /// Subscribes to [WidgetsBinding] app-lifecycle transitions.
  void bindToAppLifecycle() {
    if (_observer != null || _disposed) return;
    final observer = _LifecycleObserver(this);
    _observer = observer;
    WidgetsBinding.instance.addObserver(observer);
  }

  GlobalKey<NavigatorState>? get _navKey => config.navigatorKey;

  void _log(String message) => config.onLog?.call('[mobile_webview] $message');

  Future<void> _ensureStorageOwner(SourceIdentity source) async {
    if (_activeStorageSource == source) return;
    if (_activeStorageSource != null) {
      await CookieManager.instance().deleteAllCookies();
      await wipeInAppWebStorage();
    }
    _activeStorageSource = source;
  }

  @override
  Future<BrowserOutcome<void>> wipeAllSourceData() async {
    if (_disposed) {
      return const BrowserCancelled<void>('Browser port disposed');
    }
    try {
      await CookieManager.instance().deleteAllCookies();
      await wipeInAppWebStorage();
      if (defaultTargetPlatform == TargetPlatform.android) {
        await InAppWebViewController.clearAllCache();
      }
      _activeStorageSource = null;
      return const BrowserCompleted<void>(null);
    } on Object catch (e) {
      return BrowserCapabilityUnavailable<void>(
        'wipeAllSourceData',
        'Failed to wipe WebView data: $e',
      );
    }
  }

  @override
  Future<BrowserOutcome<BrowserSession>> openSession(
    BrowserSessionRequest request, {
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<BrowserSession>? dead = _checkAlive<BrowserSession>(
      request.generation,
      cancel,
    );
    if (dead != null) return dead;
    await _ensureStorageOwner(request.source);
    final sessionId = 'wv-${_nextSession++}';
    final session = InAppWebViewBrowserSession(
      _PortHostBridge(this),
      sessionId,
      request.source,
      request.generation,
      initialUserAgent: request.userAgent,
    );
    _sessions.add(session);
    final BrowserOutcome<void> started = await session.startSession(cancel);
    if (started is! BrowserCompleted<void>) {
      _sessions.remove(session);
      await session.close();
      return switch (started) {
        BrowserCancelled<void>(:final String reason) => BrowserCancelled<BrowserSession>(reason),
        BrowserCapabilityUnavailable<void>(
          :final String operation,
          :final String reason,
        ) =>
          BrowserCapabilityUnavailable<BrowserSession>(operation, reason),
        BrowserNavigationFailed<void>(:final Uri url, :final String reason) => BrowserNavigationFailed<BrowserSession>(
          url,
          reason,
        ),
        BrowserInteractionRequired<void>(:final String reason) => BrowserInteractionRequired<BrowserSession>(reason),
        BrowserScriptError<void>(:final String message) => BrowserScriptError<BrowserSession>(message),
        BrowserCompleted<void>() => throw StateError('unreachable'),
      };
    }
    final BrowserCancelled<BrowserSession>? postDead = _checkAlive<BrowserSession>(request.generation, cancel);
    if (postDead != null) {
      await session.close();
      return postDead;
    }
    return BrowserCompleted<BrowserSession>(session);
  }

  @override
  Future<void> fence(int validFrom) async {
    if (validFrom > _validFrom) _validFrom = validFrom;
    final List<InAppWebViewBrowserSession> stale = _sessions
        .where((InAppWebViewBrowserSession s) => s.generation < _validFrom)
        .toList();
    for (final s in stale) {
      await s.closeWithReason('Generation ${s.generation} is fenced');
    }
  }

  /// Drops all sessions immediately (test hook simulating process abandonment).
  @visibleForTesting
  Future<void> debugAbandon() async {
    for (final InAppWebViewBrowserSession s in _sessions.toList()) {
      await s.closeWithReason('Browser port abandoned');
    }
  }

  /// Closes every session and detaches any lifecycle observer.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final _LifecycleObserver? observer = _observer;
    if (observer != null) {
      _observer = null;
      WidgetsBinding.instance.removeObserver(observer);
    }
    for (final InAppWebViewBrowserSession s in _sessions.toList()) {
      await s.closeWithReason('Browser port disposed');
    }
  }

  BrowserCancelled<T>? _checkAlive<T>(
    int generation,
    CancellationToken? cancel,
  ) {
    if (_disposed) return BrowserCancelled<T>('Browser port disposed');
    if (_backgrounded) return BrowserCancelled<T>('app-backgrounded');
    return BrowserOpTracker.checkAlive<T>(
      closedReason: null,
      generation: generation,
      validFrom: _validFrom,
      cancel: cancel,
    );
  }
}

final class _PortHostBridge implements InAppWebViewPortHost {
  _PortHostBridge(this._port);

  final InAppWebViewBrowserPort _port;

  @override
  bool get allowInteraction => _port.config.allowInteraction;

  @override
  bool get inspectable => _port.config.inspectable;

  @override
  Set<String>? get offlineAllowedHosts => _port.config.offlineAllowedHosts;

  @override
  GlobalKey<NavigatorState>? get navigatorKey => _port._navKey;

  @override
  int get validFrom => _port._validFrom;

  @override
  bool get isBackgrounded => _port._backgrounded;

  @override
  SourceIdentity? get activeStorageSource => _port._activeStorageSource;

  @override
  set activeStorageSource(SourceIdentity? value) => _port._activeStorageSource = value;

  @override
  void log(String message) => _port._log(message);

  @override
  Future<void> ensureStorageOwner(SourceIdentity source) => _port._ensureStorageOwner(source);

  @override
  void removeSession(InAppWebViewBrowserSession session) => _port._sessions.remove(session);
}

final class _LifecycleObserver with WidgetsBindingObserver {
  _LifecycleObserver(this._port);

  final InAppWebViewBrowserPort _port;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _port.setBackgrounded(false);
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _port.setBackgrounded(true);
      case AppLifecycleState.inactive:
        break;
    }
  }
}
