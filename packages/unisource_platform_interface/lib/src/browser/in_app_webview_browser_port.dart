import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_cookies.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_overlay.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_scripts.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_session.dart';
import 'package:unisource_platform_interface/src/browser_config.dart';

export 'package:unisource_platform_interface/src/browser_config.dart' show InAppWebViewBrowserConfig;

export 'in_app_webview_session.dart' show InAppWebViewBrowserSession;

/// Platform WebView operations used by [InAppWebViewBrowserPort], injectable
/// for unit tests.
@visibleForTesting
class InAppWebViewPlatformOps {
  const InAppWebViewPlatformOps();

  Future<void> deleteAllCookies() => CookieManager.instance().deleteAllCookies();

  Future<List<BrowserCookie>> readCookies(Uri url) => readInAppWebViewCookies(url);

  Future<void> writeCookie(Uri url, BrowserCookie cookie) => writeInAppWebViewCookie(url, cookie);

  Future<void> wipeWebStorage() => wipeInAppWebStorage();

  Future<void> clearAllCache() => InAppWebViewController.clearAllCache();

  Future<bool> isWebViewFeatureSupported(WebViewFeature feature) => WebViewFeature.isFeatureSupported(feature);

  Future<void> setProxyOverride(ProxySettings settings) => ProxyController.instance().setProxyOverride(
    settings: settings,
  );

  Future<void> clearProxyOverride() => ProxyController.instance().clearProxyOverride();

  Future<void> setServiceWorkerClient(ServiceWorkerClient? client) async {
    await ServiceWorkerController.instance().setServiceWorkerClient(client);
  }

  Future<BrowserOutcome<void>> startSession(
    InAppWebViewBrowserSession session,
    CancellationToken? cancel,
  ) => session.startSession(cancel);

  /// Waits for a removed Flutter [OverlayEntry] to finish unmounting its
  /// native WebView subtree on the next frame (bounded so close cannot hang
  /// when no frames are pumped).
  Future<void> awaitOverlayTeardown() async {
    final SchedulerBinding scheduler;
    try {
      scheduler = SchedulerBinding.instance;
    } on Object {
      return;
    }
    try {
      if (scheduler.schedulerPhase == SchedulerPhase.persistentCallbacks) {
        await scheduler.endOfFrame.timeout(const Duration(milliseconds: 250));
      }
      scheduler.scheduleFrame();
      await scheduler.endOfFrame.timeout(const Duration(milliseconds: 250));
    } on TimeoutException {
      // Bounded fallback when the engine is backgrounded or no frames are pumped.
    }
  }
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
  InAppWebViewBrowserPort({
    this.config = const InAppWebViewBrowserConfig(),
    @visibleForTesting InAppWebViewPlatformOps? platformOps,
  }) : _platformOps = platformOps ?? const InAppWebViewPlatformOps();

  final InAppWebViewBrowserConfig config;
  final InAppWebViewPlatformOps _platformOps;

  final Set<InAppWebViewBrowserSession> _sessions = <InAppWebViewBrowserSession>{};
  final KeyedMutex _storageLock = KeyedMutex();
  final KeyedMutex _offlineGuardLock = KeyedMutex();
  SourceIdentity? _activeStorageSource;
  bool _hasWipedInitialStorage = false;
  int _activeOfflineGuardRefs = 0;
  bool _serviceWorkerClientInstalled = false;
  int _nextSession = 1;
  int _validFrom = 0;
  bool _backgrounded = false;
  bool _disposed = false;
  _LifecycleObserver? _observer;

  /// Currently open sessions (for resource-leak checks in tests).
  Set<InAppWebViewBrowserSession> get sessions => Set<InAppWebViewBrowserSession>.unmodifiable(_sessions);

  /// Current owner of shared WebView storage (for tests).
  @visibleForTesting
  SourceIdentity? get activeStorageSource => _activeStorageSource;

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

  Future<void> _wipeSharedStorageLocked({bool includeAndroidCache = false}) async {
    await _platformOps.deleteAllCookies();
    await _platformOps.wipeWebStorage();
    if (includeAndroidCache && defaultTargetPlatform == TargetPlatform.android) {
      await _platformOps.clearAllCache();
    }
  }

  /// Enforces exclusive single-source ownership across platforms (Android
  /// WebView and iOS `WKWebsiteDataStore.default()` both share global cookies
  /// and web storage across sessions) and wipes shared storage before
  /// switching to [source]. Caller MUST hold `_storageLock` (`'storage'`).
  Future<void> _switchStorageOwnerLocked(SourceIdentity source) async {
    var closedForeign = false;
    final List<InAppWebViewBrowserSession> foreign = _sessions
        .where((InAppWebViewBrowserSession s) => s.source != source)
        .toList();
    for (final s in foreign) {
      closedForeign = true;
      await s.closeWithReason(
        'Shared WebView storage switched to ${source.sourceId}',
        wipeStorage: false,
      );
    }
    if (_hasWipedInitialStorage && _activeStorageSource == source && !closedForeign) return;
    if (!_hasWipedInitialStorage || _activeStorageSource != null || closedForeign) {
      await _wipeSharedStorageLocked(includeAndroidCache: true);
      _hasWipedInitialStorage = true;
    }
    _activeStorageSource = source;
  }

  /// Runs [action] inside `_storageLock` after verifying that [source] still
  /// owns shared WebView storage (or claiming unowned storage when no other
  /// source has an open session). Rejects with [BrowserCancelled] if the port
  /// is disposed, [checkAlive] reports cancellation, or another source owns
  /// shared storage.
  @visibleForTesting
  Future<BrowserOutcome<T>> runWithOwnedStorage<T>(
    SourceIdentity source,
    Future<T> Function() action, {
    BrowserCancelled<T>? Function()? checkAlive,
  }) => _storageLock.run('storage', () async {
    if (_disposed) {
      return BrowserCancelled<T>('Browser port disposed');
    }
    final BrowserCancelled<T>? dead = checkAlive?.call();
    if (dead != null) return dead;
    if (_activeStorageSource != source) {
      if (_activeStorageSource != null) {
        return BrowserCancelled<T>(
          'Shared WebView storage is owned by ${_activeStorageSource!.sourceId}',
        );
      }
      if (_sessions.any((InAppWebViewBrowserSession s) => s.source != source)) {
        return BrowserCancelled<T>(
          'Shared WebView storage has active sessions for another source',
        );
      }
      if (!_hasWipedInitialStorage) {
        await _wipeSharedStorageLocked(includeAndroidCache: true);
        _hasWipedInitialStorage = true;
      }
      _activeStorageSource = source;
    }
    return BrowserCompleted<T>(await action());
  });

  Future<void> _wipeStorageOnSessionClose(SourceIdentity source) => _storageLock.run('storage', () async {
    if (_activeStorageSource != source) return;
    if (_sessions.any((InAppWebViewBrowserSession s) => s.source == source)) {
      return;
    }
    await _wipeSharedStorageLocked(includeAndroidCache: true);
    _hasWipedInitialStorage = true;
    _activeStorageSource = null;
  });

  /// Installs Android platform-layer offline blocking (ProxyController +
  /// ServiceWorkerController) when `offlineAllowedHosts` is configured.
  /// Fails closed if Android WebView lacks `PROXY_OVERRIDE`.
  Future<BrowserCapabilityUnavailable<BrowserSession>?> _acquireOfflineNetworkGuard() async {
    final Set<String>? offlineHosts = config.offlineAllowedHosts;
    if (offlineHosts == null || defaultTargetPlatform != TargetPlatform.android) {
      return null;
    }
    return _offlineGuardLock.run('offline', () async {
      if (_activeOfflineGuardRefs > 0) {
        _activeOfflineGuardRefs++;
        return null;
      }
      final bool proxySupported;
      try {
        proxySupported = await _platformOps.isWebViewFeatureSupported(WebViewFeature.PROXY_OVERRIDE);
      } on Object catch (e) {
        return BrowserCapabilityUnavailable<BrowserSession>(
          'openSession',
          'Failed to probe Android PROXY_OVERRIDE for offline enforcement: $e',
        );
      }
      if (!proxySupported) {
        return const BrowserCapabilityUnavailable<BrowserSession>(
          'openSession',
          'Android WebView lacks PROXY_OVERRIDE; cannot enforce offline allowlist for WebSockets and Service Workers',
        );
      }
      try {
        await _platformOps.setProxyOverride(
          InAppWebViewSettingsPolicy.androidOfflineProxySettings(offlineHosts),
        );
      } on Object catch (e) {
        return BrowserCapabilityUnavailable<BrowserSession>(
          'openSession',
          'Failed to apply Android offline proxy override: $e',
        );
      }
      try {
        final bool swSupported =
            await _platformOps.isWebViewFeatureSupported(WebViewFeature.SERVICE_WORKER_BASIC_USAGE) &&
            await _platformOps.isWebViewFeatureSupported(WebViewFeature.SERVICE_WORKER_SHOULD_INTERCEPT_REQUEST);
        if (swSupported) {
          await _platformOps.setServiceWorkerClient(
            ServiceWorkerClient(
              shouldInterceptRequest: (WebResourceRequest request) async {
                final Uri uri = request.url.uriValue;
                if (InAppWebViewSettingsPolicy.isHostAllowed(uri, offlineHosts)) return null;
                return WebResourceResponse(statusCode: 403, reasonPhrase: 'Offline');
              },
            ),
          );
          _serviceWorkerClientInstalled = true;
        }
      } on Object catch (e) {
        _log('Android ServiceWorkerController interception unavailable (proxy override remains active): $e');
      }
      _activeOfflineGuardRefs = 1;
      return null;
    });
  }

  Future<void> _releaseOfflineNetworkGuard() async {
    if (config.offlineAllowedHosts == null || defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    await _offlineGuardLock.run('offline', () async {
      if (_activeOfflineGuardRefs <= 0) return;
      _activeOfflineGuardRefs--;
      if (_activeOfflineGuardRefs > 0) return;
      if (_serviceWorkerClientInstalled) {
        _serviceWorkerClientInstalled = false;
        try {
          await _platformOps.setServiceWorkerClient(null);
        } on Object catch (e) {
          _log('Failed to clear Android ServiceWorkerClient: $e');
        }
      }
      try {
        await _platformOps.clearProxyOverride();
      } on Object catch (e) {
        _log('Failed to clear Android offline proxy override: $e');
      }
    });
  }

  @override
  Future<BrowserOutcome<void>> wipeAllSourceData() async {
    if (_disposed) {
      return const BrowserCancelled<void>('Browser port disposed');
    }
    try {
      return await _storageLock.run('storage', () async {
        if (_disposed) {
          return const BrowserCancelled<void>('Browser port disposed');
        }
        for (final InAppWebViewBrowserSession s in _sessions.toList()) {
          await s.closeWithReason(
            'Shared WebView storage wiped',
            wipeStorage: false,
          );
        }
        await _wipeSharedStorageLocked(includeAndroidCache: true);
        _hasWipedInitialStorage = true;
        _activeStorageSource = null;
        return const BrowserCompleted<void>(null);
      });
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
    final BrowserCapabilityUnavailable<BrowserSession>? offlineFailed = await _acquireOfflineNetworkGuard();
    if (offlineFailed != null) return offlineFailed;

    InAppWebViewBrowserSession? session;
    BrowserCancelled<BrowserSession>? cancelledLocked;
    try {
      await _storageLock.run('storage', () async {
        cancelledLocked = _checkAlive<BrowserSession>(request.generation, cancel);
        if (cancelledLocked != null) return;
        await _switchStorageOwnerLocked(request.source);
        final sessionId = 'wv-${_nextSession++}';
        session = InAppWebViewBrowserSession(
          _PortHostBridge(this),
          sessionId,
          request.source,
          request.generation,
          initialUserAgent: request.userAgent,
        );
        _sessions.add(session!);
      });
    } on Object catch (e) {
      await _releaseOfflineNetworkGuard();
      return BrowserCapabilityUnavailable<BrowserSession>(
        'openSession',
        'Failed to switch shared WebView storage: $e',
      );
    }
    if (cancelledLocked != null || session == null) {
      await _releaseOfflineNetworkGuard();
      return cancelledLocked ?? const BrowserCancelled<BrowserSession>('Session cancelled');
    }
    final InAppWebViewBrowserSession created = session!;
    final BrowserOutcome<void> started = await _platformOps.startSession(created, cancel);
    if (started is! BrowserCompleted<void>) {
      await created.close();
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
    if (created.isClosed) {
      return const BrowserCancelled<BrowserSession>('Session closed during startup');
    }
    final BrowserCancelled<BrowserSession>? postDead = _checkAlive<BrowserSession>(request.generation, cancel);
    if (postDead != null) {
      await created.close();
      return postDead;
    }
    return BrowserCompleted<BrowserSession>(created);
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
  void log(String message) => _port._log(message);

  @override
  Future<BrowserOutcome<T>> runWithOwnedStorage<T>(
    SourceIdentity source,
    Future<T> Function() action, {
    BrowserCancelled<T>? Function()? checkAlive,
  }) => _port.runWithOwnedStorage<T>(source, action, checkAlive: checkAlive);

  @override
  Future<List<BrowserCookie>> readCookies(Uri url) => _port._platformOps.readCookies(url);

  @override
  Future<void> writeCookie(Uri url, BrowserCookie cookie) => _port._platformOps.writeCookie(url, cookie);

  @override
  Future<void> wipeStorageOnSessionClose(SourceIdentity source) => _port._wipeStorageOnSessionClose(source);

  @override
  Future<void> awaitOverlayTeardown() => _port._platformOps.awaitOverlayTeardown();

  @override
  Future<void> releaseOfflineNetworkGuard() => _port._releaseOfflineNetworkGuard();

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
