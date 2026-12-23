import 'dart:async';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_host_support/src/browser/in_app_webview_scripts.dart';

/// Tracks an in-flight main-frame navigation for [InAppWebViewNavigationController].
final class InAppWebViewPendingNav {
  InAppWebViewPendingNav(this.op, this.target, {this.isLoadData = false});

  final BrowserPendingOp<BrowserPage> op;
  final Uri target;
  final bool isLoadData;
  Uri? refused;
  int? httpStatus;
}

/// Manages main-frame navigation state, offline host enforcement, and WebView
/// load callbacks for one `InAppWebViewBrowserSession`.
final class InAppWebViewNavigationController {
  InAppWebViewNavigationController({
    required this.ops,
    required this.offlineAllowedHosts,
    required this.controller,
  });

  final BrowserOpTracker ops;
  final Set<String>? Function() offlineAllowedHosts;
  final InAppWebViewController? Function() controller;

  InAppWebViewPendingNav? _nav;
  Uri? _topUrl;

  /// Current top-level document URL observed from load callbacks.
  Uri? get topUrl => _topUrl;

  InAppWebViewPendingNav beginNavigation(
    Uri url,
    CancellationToken? cancel,
    String opName, {
    bool isLoadData = false,
  }) {
    _nav?.op.cancel('Superseded by a new load');
    final BrowserPendingOp<BrowserPage> op = ops.track<BrowserPage>(
      opName,
      cancel,
      onCancel: () => unawaited(controller()?.stopLoading()),
    );
    final nav = InAppWebViewPendingNav(op, url, isLoadData: isLoadData);
    _nav = nav;
    unawaited(
      op.future.whenComplete(() {
        if (identical(_nav, nav)) _nav = null;
      }),
    );
    return nav;
  }

  Future<NavigationActionPolicy?> onShouldOverrideUrlLoading(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    final Uri? uri = action.request.url?.uriValue;
    if (uri == null) return NavigationActionPolicy.CANCEL;
    if (!BrowserUrlPolicy.isNavigable(uri)) {
      if (action.isForMainFrame) _nav?.refused = uri;
      return NavigationActionPolicy.CANCEL;
    }
    final InAppWebViewPendingNav? nav = _nav;
    if (action.isForMainFrame && nav != null && nav.isLoadData && uri == nav.target) {
      return NavigationActionPolicy.ALLOW;
    }
    if (!InAppWebViewSettingsPolicy.isHostAllowed(uri, offlineAllowedHosts())) {
      if (action.isForMainFrame) {
        _nav?.op.settle(BrowserNavigationFailed<BrowserPage>(uri, 'Blocked by offline allowlist'));
      }
      return NavigationActionPolicy.CANCEL;
    }
    return NavigationActionPolicy.ALLOW;
  }

  Future<NavigationResponseAction?> onNavigationResponse(
    InAppWebViewController controller,
    NavigationResponse navigationResponse,
  ) async {
    if (navigationResponse.isForMainFrame) {
      _nav?.httpStatus = navigationResponse.response?.statusCode;
    }
    return NavigationResponseAction.ALLOW;
  }

  Future<WebResourceResponse?> onShouldInterceptRequest(
    InAppWebViewController controller,
    WebResourceRequest request,
  ) async {
    final Uri uri = request.url.uriValue;
    if (InAppWebViewSettingsPolicy.isHostAllowed(uri, offlineAllowedHosts())) return null;
    return WebResourceResponse(statusCode: 403, reasonPhrase: 'Offline');
  }

  void onLoadStart(InAppWebViewController controller, WebUri? url) {
    final Uri? uri = url?.uriValue;
    if (uri != null) _topUrl = uri;
  }

  void onLoadStop(InAppWebViewController controller, WebUri? url) {
    final Uri? uri = url?.uriValue;
    if (uri != null) _topUrl = uri;
    final InAppWebViewPendingNav? nav = _nav;
    if (nav == null || nav.op.isSettled) return;
    final Uri? refused = nav.refused;
    if (refused != null) {
      nav.op.settle(
        BrowserCapabilityUnavailable<BrowserPage>(
          'navigation',
          'Navigation to $refused refused (only http, https, about:blank)',
        ),
      );
      return;
    }
    nav.op.settle(
      BrowserCompleted<BrowserPage>(
        BrowserPage(finalUrl: uri ?? nav.target, statusCode: nav.httpStatus),
      ),
    );
  }

  void onReceivedError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceError error,
  ) {
    if (request.isForMainFrame != true) return;
    final InAppWebViewPendingNav? nav = _nav;
    if (nav == null || nav.op.isSettled) return;
    final Uri? refused = nav.refused;
    if (refused != null) {
      nav.op.settle(
        BrowserCapabilityUnavailable<BrowserPage>(
          'navigation',
          'Navigation to $refused refused (only http, https, about:blank)',
        ),
      );
      return;
    }
    final Uri failingUrl = request.url.uriValue;
    if (error.type == WebResourceErrorType.NO_PERMISSIONS_TO_READ_FILE ||
        (!nav.isLoadData && !BrowserUrlPolicy.isNavigable(failingUrl))) {
      nav.op.settle(
        const BrowserCapabilityUnavailable<BrowserPage>(
          'navigation',
          'WebView refused a local or disallowed scheme target (only http, https, about:blank)',
        ),
      );
      return;
    }
    nav.op.settle(BrowserNavigationFailed<BrowserPage>(failingUrl, error.description));
  }

  void onReceivedHttpError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceResponse errorResponse,
  ) {
    if (request.isForMainFrame == true) {
      _nav?.httpStatus = errorResponse.statusCode;
    }
  }
}
