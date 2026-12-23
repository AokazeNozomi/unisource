import 'dart:async';
import 'dart:collection';

import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_host_support/src/browser/in_app_webview_cookies.dart';
import 'package:unisource_host_support/src/browser/in_app_webview_navigation.dart';
import 'package:unisource_host_support/src/browser/in_app_webview_overlay.dart';
import 'package:unisource_host_support/src/browser/in_app_webview_scripts.dart';
import 'package:unisource_host_support/src/browser/in_app_webview_teardown.dart';

/// Internal host bridge between `InAppWebViewBrowserPort` and its sessions.
abstract interface class InAppWebViewPortHost {
  bool get allowInteraction;
  bool get inspectable;
  Set<String>? get offlineAllowedHosts;
  GlobalKey<NavigatorState>? get navigatorKey;
  int get validFrom;
  bool get isBackgrounded;

  void log(String message);
  Future<BrowserOutcome<T>> runWithOwnedStorage<T>(
    SourceIdentity source,
    Future<T> Function() action, {
    BrowserCancelled<T>? Function()? checkAlive,
  });
  Future<List<BrowserCookie>> readCookies(Uri url);
  Future<void> writeCookie(Uri url, BrowserCookie cookie);
  Future<void> wipeStorageOnSessionClose(SourceIdentity source);
  Future<void> awaitOverlayTeardown();
  Future<void> releaseOfflineNetworkGuard();
  void removeSession(InAppWebViewBrowserSession session);
}

/// One WebView session hosted by `InAppWebViewBrowserPort`.
final class InAppWebViewBrowserSession implements BrowserSession {
  InAppWebViewBrowserSession(
    this._host,
    this.id,
    this.source,
    this.generation, {
    this.initialUserAgent,
  });

  final InAppWebViewPortHost _host;
  final String? initialUserAgent;

  @override
  final String id;

  @override
  final SourceIdentity source;

  @override
  final int generation;

  final BrowserOpTracker _ops = BrowserOpTracker();
  final BrowserChannelRegistry _channels = BrowserChannelRegistry();
  final String _bridgeName = BrowserMessageChannel.randomBridgeName();
  final Completer<InAppWebViewController> _ready = Completer<InAppWebViewController>();
  final ValueNotifier<bool> _visible = ValueNotifier<bool>(false);
  final InAppWebViewStorageWiper _storageWiper = InAppWebViewStorageWiper();
  late final InAppWebViewNavigationController _navigation = InAppWebViewNavigationController(
    ops: _ops,
    offlineAllowedHosts: () => _host.offlineAllowedHosts,
    controller: () => _controller,
  );
  bool _visibleDisposed = false;

  OverlayEntry? _overlayEntry;
  HeadlessInAppWebView? _headless;
  InAppWebViewController? _controller;
  Future<void>? _teardownFuture;
  BrowserPendingOp<void>? _interaction;
  String? _closedReason;

  bool get isClosed => _closedReason != null;

  /// In-flight operations tracked on this session.
  int get pendingOperations => _ops.pendingCount;

  /// Whether [showForInteraction] is currently presenting the WebView.
  bool get isShowingInteraction => !isClosed && _interaction != null && !_interaction!.isSettled;

  /// Simulates the user dismissing the visible interaction view (tests).
  @visibleForTesting
  Future<void> debugUserDismiss() async {
    dismissInteraction(const BrowserCompleted<void>(null));
  }

  /// Attaches a controller and/or overlay entry without instantiating a native
  /// platform view (for VM unit/widget tests).
  @visibleForTesting
  void debugAttachWebView({
    InAppWebViewController? controller,
    OverlayEntry? overlayEntry,
  }) {
    if (overlayEntry != null) _overlayEntry = overlayEntry;
    if (controller != null) onWebViewCreated(controller);
  }

  Future<BrowserOutcome<void>> startSession(CancellationToken? cancel) async {
    final BrowserPendingOp<void> op = _ops.track<void>('openSession', cancel);
    final Set<String>? offlineHosts = _host.offlineAllowedHosts;
    final UnmodifiableListView<UserScript>? initialUserScripts = offlineHosts == null
        ? null
        : UnmodifiableListView<UserScript>(<UserScript>[
            InAppWebViewScriptBridge.offlineHardeningUserScript(offlineHosts),
          ]);
    final InAppWebViewSettings settings = InAppWebViewSettingsPolicy.build(
      offlineAllowedHosts: offlineHosts,
      inspectable: _host.inspectable,
      initialUserAgent: initialUserAgent,
    );
    final OverlayState? overlay = _host.allowInteraction ? _host.navigatorKey?.currentState?.overlay : null;
    try {
      if (overlay != null) {
        final entry = OverlayEntry(
          builder: (BuildContext context) => SessionOverlayHost(
            visible: _visible,
            onDismiss: () => dismissInteraction(const BrowserCompleted<void>(null)),
            webView: InAppWebView(
              initialSettings: settings,
              initialUserScripts: initialUserScripts,
              onWebViewCreated: onWebViewCreated,
              shouldOverrideUrlLoading: onShouldOverrideUrlLoading,
              shouldInterceptRequest: onShouldInterceptRequest,
              onNavigationResponse: onNavigationResponse,
              onLoadStart: onLoadStart,
              onLoadStop: onLoadStop,
              onReceivedError: onReceivedError,
              onReceivedHttpError: onReceivedHttpError,
            ),
          ),
        );
        _overlayEntry = entry;
        overlay.insert(entry);
      } else {
        final headless = HeadlessInAppWebView(
          initialSettings: settings,
          initialUserScripts: initialUserScripts,
          onWebViewCreated: onWebViewCreated,
          shouldOverrideUrlLoading: onShouldOverrideUrlLoading,
          shouldInterceptRequest: onShouldInterceptRequest,
          onNavigationResponse: onNavigationResponse,
          onLoadStart: onLoadStart,
          onLoadStop: onLoadStop,
          onReceivedError: onReceivedError,
          onReceivedHttpError: onReceivedHttpError,
        );
        _headless = headless;
        await headless.run();
      }
      unawaited(
        _ready.future.then((_) {
          op.settle(const BrowserCompleted<void>(null));
        }),
      );
    } on Object catch (e) {
      op.settle(
        BrowserCapabilityUnavailable<void>(
          'openSession',
          'Failed to create WebView session: $e',
        ),
      );
    }
    return op.future;
  }

  void onWebViewCreated(InAppWebViewController controller) {
    if (isClosed) {
      unawaited(quiesceInAppWebViewController(controller, sessionId: id, log: _host.log));
      return;
    }
    _controller = controller;
    controller.addJavaScriptHandler(
      handlerName: _bridgeName,
      callback: (List<dynamic> args) {
        if (isClosed || args.isEmpty || generation < _host.validFrom || _host.isBackgrounded) {
          return null;
        }
        final Object? raw = args.first;
        if (raw is String) {
          InAppWebViewScriptBridge.dispatchBridgeMessage(
            raw,
            channels: _channels,
            documentUrl: _navigation.topUrl,
            onLog: _host.log,
          );
        }
        return null;
      },
    );
    if (!_ready.isCompleted) _ready.complete(controller);
  }

  Future<NavigationActionPolicy?> onShouldOverrideUrlLoading(
    InAppWebViewController controller,
    NavigationAction action,
  ) => _navigation.onShouldOverrideUrlLoading(controller, action);

  Future<NavigationResponseAction?> onNavigationResponse(
    InAppWebViewController controller,
    NavigationResponse navigationResponse,
  ) => _navigation.onNavigationResponse(controller, navigationResponse);

  Future<WebResourceResponse?> onShouldInterceptRequest(
    InAppWebViewController controller,
    WebResourceRequest request,
  ) => _navigation.onShouldInterceptRequest(controller, request);

  void onLoadStart(InAppWebViewController controller, WebUri? url) => _navigation.onLoadStart(controller, url);

  void onLoadStop(InAppWebViewController controller, WebUri? url) => _navigation.onLoadStop(controller, url);

  void onReceivedError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceError error,
  ) => _navigation.onReceivedError(controller, request, error);

  void onReceivedHttpError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceResponse errorResponse,
  ) => _navigation.onReceivedHttpError(controller, request, errorResponse);

  BrowserCancelled<T>? checkAlive<T>(CancellationToken? cancel) {
    if (_host.isBackgrounded) return BrowserCancelled<T>('app-backgrounded');
    return BrowserOpTracker.checkAlive<T>(
      closedReason: _closedReason,
      generation: generation,
      validFrom: _host.validFrom,
      cancel: cancel,
    );
  }

  InAppWebViewPendingNav beginNavigation(
    Uri url,
    CancellationToken? cancel,
    String opName, {
    bool isLoadData = false,
  }) => _navigation.beginNavigation(url, cancel, opName, isLoadData: isLoadData);

  @override
  Future<BrowserOutcome<BrowserPage>> loadUrl(
    Uri url, {
    Map<String, String> headers = const <String, String>{},
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<BrowserPage>? dead = checkAlive<BrowserPage>(cancel);
    if (dead != null) return dead;
    final BrowserCapabilityUnavailable<BrowserPage>? refused = BrowserUrlPolicy.checkNavigation<BrowserPage>(
      url,
      'loadUrl',
    );
    if (refused != null) return refused;
    if (!InAppWebViewSettingsPolicy.isHostAllowed(url, _host.offlineAllowedHosts)) {
      return BrowserNavigationFailed<BrowserPage>(url, 'Blocked by offline allowlist');
    }
    final InAppWebViewPendingNav nav = beginNavigation(url, cancel, 'loadUrl');
    try {
      final BrowserOutcome<void> outcome = await _host.runWithOwnedStorage<void>(
        source,
        () => _controller!.loadUrl(
          urlRequest: URLRequest(
            url: WebUri.uri(url),
            headers: headers.isEmpty ? null : headers,
          ),
        ),
        checkAlive: () => _checkOpAlive<void>(nav.op, cancel),
      );
      if (outcome is BrowserCancelled<void>) {
        nav.op.cancel(outcome.reason);
      }
    } on Object catch (e) {
      nav.op.settle(BrowserNavigationFailed<BrowserPage>(url, '$e'));
    }
    return nav.op.future;
  }

  @override
  Future<BrowserOutcome<BrowserPage>> loadData(
    String html, {
    required Uri baseUrl,
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<BrowserPage>? dead = checkAlive<BrowserPage>(cancel);
    if (dead != null) return dead;
    final BrowserCapabilityUnavailable<BrowserPage>? refused = BrowserUrlPolicy.checkBaseUrl<BrowserPage>(
      baseUrl,
      'loadData',
    );
    if (refused != null) return refused;
    final InAppWebViewPendingNav nav = beginNavigation(baseUrl, cancel, 'loadData', isLoadData: true);
    try {
      final BrowserOutcome<void> outcome = await _host.runWithOwnedStorage<void>(
        source,
        () => _controller!.loadData(
          data: html,
          baseUrl: WebUri.uri(baseUrl),
          historyUrl: WebUri.uri(baseUrl),
        ),
        checkAlive: () => _checkOpAlive<void>(nav.op, cancel),
      );
      if (outcome is BrowserCancelled<void>) {
        nav.op.cancel(outcome.reason);
      }
    } on Object catch (e) {
      nav.op.settle(BrowserNavigationFailed<BrowserPage>(baseUrl, '$e'));
    }
    return nav.op.future;
  }

  @override
  Future<BrowserOutcome<String>> evaluate(
    String script, {
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<String>? dead = checkAlive<String>(cancel);
    if (dead != null) return dead;
    final BrowserPendingOp<String> op = _ops.track<String>('evaluate', cancel);
    unawaited(() async {
      try {
        final CallAsyncJavaScriptResult? res = await _controller!.callAsyncJavaScript(
          functionBody: InAppWebViewScriptBridge.evaluateBody,
          arguments: <String, dynamic>{'s': script},
        );
        if (!op.isSettled) op.settle(InAppWebViewScriptBridge.decodeEvaluationResult(res));
      } on Object catch (e) {
        op.settle(BrowserScriptError<String>('$e'));
      }
    }());
    return op.future;
  }

  @override
  Future<BrowserOutcome<void>> setMessageHandler(
    String name,
    void Function(String message)? handler,
  ) async {
    final BrowserCancelled<void>? dead = checkAlive<void>(null);
    if (dead != null) return dead;
    final InAppWebViewController controller = _controller!;
    final groupName = 'mbc-ch-$name';
    try {
      return await _channels.setHandler(
        name,
        handler,
        rebuildStartScripts: () async {
          await controller.removeUserScriptsByGroupName(groupName: groupName);
          if (handler != null) {
            await controller.addUserScript(
              userScript: InAppWebViewScriptBridge.channelUserScript(
                groupName: groupName,
                bridgeName: _bridgeName,
                channelName: name,
              ),
            );
          }
        },
        installScript: (Iterable<String> names) => names
            .map((String ch) => InAppWebViewScriptBridge.channelScript(bridgeName: _bridgeName, channelName: ch))
            .join('\n'),
        runInCurrentDocument: (String js) async {
          await controller.evaluateJavascript(source: js);
        },
      );
    } on Object catch (e) {
      return BrowserCapabilityUnavailable<void>(
        'setMessageHandler',
        'Failed to configure message channel "$name": $e',
      );
    }
  }

  BrowserCancelled<T>? _checkOpAlive<T>(BrowserPendingOp<Object?> op, CancellationToken? cancel) {
    final BrowserCancelled<T>? dead = checkAlive<T>(cancel);
    if (dead != null) return dead;
    if (op.isSettled) return BrowserCancelled<T>('Operation cancelled');
    return null;
  }

  @override
  Future<BrowserOutcome<List<BrowserCookie>>> getCookies(
    Uri url, {
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<List<BrowserCookie>>? dead = checkAlive<List<BrowserCookie>>(cancel);
    if (dead != null) return dead;
    final BrowserCapabilityUnavailable<List<BrowserCookie>>? refused =
        BrowserUrlPolicy.checkBaseUrl<List<BrowserCookie>>(url, 'getCookies');
    if (refused != null) return refused;
    final BrowserPendingOp<List<BrowserCookie>> op = _ops.track<List<BrowserCookie>>('getCookies', cancel);
    unawaited(() async {
      try {
        final BrowserOutcome<List<BrowserCookie>> outcome = await _host.runWithOwnedStorage<List<BrowserCookie>>(
          source,
          () => _host.readCookies(url),
          checkAlive: () => _checkOpAlive<List<BrowserCookie>>(op, cancel),
        );
        op.settle(outcome);
      } on Object catch (e) {
        op.settle(
          BrowserCapabilityUnavailable<List<BrowserCookie>>(
            'getCookies',
            'Failed to read cookies: $e',
          ),
        );
      }
    }());
    return op.future;
  }

  @override
  Future<BrowserOutcome<void>> setCookie(
    Uri url,
    BrowserCookie cookie, {
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<void>? dead = checkAlive<void>(cancel);
    if (dead != null) return dead;
    final BrowserCapabilityUnavailable<void>? refused = BrowserUrlPolicy.checkBaseUrl<void>(url, 'setCookie');
    if (refused != null) return refused;
    final BrowserCapabilityUnavailable<void>? invalid = validateBrowserCookie(cookie);
    if (invalid != null) return invalid;
    final BrowserPendingOp<void> op = _ops.track<void>('setCookie', cancel);
    unawaited(() async {
      try {
        final BrowserOutcome<void> outcome = await _host.runWithOwnedStorage<void>(
          source,
          () => _host.writeCookie(url, cookie),
          checkAlive: () => _checkOpAlive<void>(op, cancel),
        );
        op.settle(outcome);
      } on Object catch (e) {
        op.settle(
          BrowserCapabilityUnavailable<void>(
            'setCookie',
            'Failed to set cookie: $e',
          ),
        );
      }
    }());
    return op.future;
  }

  @override
  Future<BrowserOutcome<void>> setUserAgent(
    String userAgent, {
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<void>? dead = checkAlive<void>(cancel);
    if (dead != null) return dead;
    final BrowserPendingOp<void> op = _ops.track<void>('setUserAgent', cancel);
    unawaited(() async {
      try {
        await _controller!.setSettings(
          settings: InAppWebViewSettingsPolicy.build(
            offlineAllowedHosts: _host.offlineAllowedHosts,
            inspectable: _host.inspectable,
            initialUserAgent: userAgent,
          ),
        );
        op.settle(const BrowserCompleted<void>(null));
      } on Object catch (e) {
        op.settle(
          BrowserCapabilityUnavailable<void>(
            'setUserAgent',
            'Failed to set user agent: $e',
          ),
        );
      }
    }());
    return op.future;
  }

  @override
  Future<BrowserOutcome<void>> showForInteraction({
    required Duration timeout,
    CancellationToken? cancel,
  }) async {
    final BrowserCancelled<void>? dead = checkAlive<void>(cancel);
    if (dead != null) return dead;
    if (!_host.allowInteraction) {
      return const BrowserInteractionRequired<void>('Browser interaction is disabled for this run');
    }
    if (_overlayEntry == null) {
      return const BrowserInteractionRequired<void>(
        'No Flutter overlay is mounted to present browser interaction',
      );
    }
    if (isShowingInteraction) {
      return const BrowserCapabilityUnavailable<void>(
        'showForInteraction',
        'An interaction is already showing',
      );
    }
    final BrowserPendingOp<void> interaction = _interaction = BrowserPendingOp<void>(
      'showForInteraction',
      onCancel: () => _setVisible(false),
    )..bindCancellation(cancel);
    _setVisible(true);
    final timer = Timer(timeout, () {
      if (interaction.needInteraction('Interaction timed out after $timeout')) {
        _setVisible(false);
      }
    });
    try {
      return await interaction.future;
    } finally {
      timer.cancel();
      _setVisible(false);
    }
  }

  void _setVisible(bool value) {
    if (!_visibleDisposed) _visible.value = value;
  }

  void _disposeVisible() {
    if (_visibleDisposed) return;
    _visibleDisposed = true;
    _visible.dispose();
  }

  void dismissInteraction(BrowserOutcome<void> outcome) {
    _setVisible(false);
    _interaction?.settle(outcome);
  }

  void cancelAllOperations(String reason) {
    _ops.cancelAll(reason);
    dismissInteraction(BrowserCancelled<void>(reason));
  }

  Future<void> _teardown(String reason) async {
    try {
      cancelAllOperations(reason);
      _channels.clear();
      final InAppWebViewController? controller = _controller;
      if (controller != null) {
        await quiesceInAppWebViewController(controller, sessionId: id, log: _host.log);
      }
      final OverlayEntry? overlayEntry = _overlayEntry;
      _overlayEntry = null;
      if (overlayEntry != null) {
        try {
          overlayEntry.remove();
        } on Object catch (e) {
          _host.log('remove overlay $id failed: $e');
        }
      }
      final HeadlessInAppWebView? headless = _headless;
      _headless = null;
      if (headless != null) {
        try {
          await headless.dispose();
        } on Object catch (e) {
          _host.log('dispose headless $id failed: $e');
        }
      }
      _disposeVisible();
      _controller = null;
      if (overlayEntry != null) {
        try {
          await _host.awaitOverlayTeardown();
        } on Object catch (e) {
          _host.log('await overlay teardown for $id failed: $e');
        }
      }
    } finally {
      _host.removeSession(this);
      try {
        await _host.releaseOfflineNetworkGuard();
      } on Object catch (e) {
        _host.log('release offline guard for $id failed: $e');
      }
    }
  }

  Future<BrowserOutcome<void>> closeWithReason(
    String reason, {
    bool wipeStorage = true,
  }) async {
    Future<void>? teardown = _teardownFuture;
    if (teardown == null) {
      _closedReason = reason;
      teardown = _teardownFuture = _teardown(reason);
    }
    await teardown;
    if (!wipeStorage) {
      return const BrowserCompleted<void>(null);
    }
    return _storageWiper.ensureWiped(() => _host.wipeStorageOnSessionClose(source));
  }

  @override
  Future<BrowserOutcome<void>> close() => closeWithReason('Session closed');
}
