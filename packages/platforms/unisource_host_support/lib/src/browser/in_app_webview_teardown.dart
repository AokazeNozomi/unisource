import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unisource_api/unisource_api.dart';

const Duration _quiesceStepTimeout = Duration(milliseconds: 250);

/// Quiesces an [InAppWebViewController] before disposal so in-flight loads,
/// timers, and JS execution stop promptly without disturbing sibling WebViews.
Future<void> quiesceInAppWebViewController(
  InAppWebViewController controller, {
  required String sessionId,
  required void Function(String message) log,
}) async {
  Future<void> runStep(String label, Future<void> Function() step) async {
    try {
      await step().timeout(_quiesceStepTimeout);
    } on Object catch (e) {
      log('quiesce $label for $sessionId failed: $e');
    }
  }

  await runStep('stopLoading', controller.stopLoading);
  await runStep(
    'about:blank',
    () => controller.loadUrl(urlRequest: URLRequest(url: WebUri('about:blank'))),
  );
  if (defaultTargetPlatform == TargetPlatform.android) {
    // Use per-WebView WebView.onPause() rather than WebView.pauseTimers(),
    // which is process-global on Android and would freeze sibling or future
    // WebViews, and avoid iOS pauseTimers(), which runs alert() and holds
    // WKUIDelegate completion handlers across teardown.
    await runStep('pause', controller.pause);
  }
}

/// Coordinates idempotent storage wiping on session close, allowing retries if
/// a previous attempt failed to confirm deletion.
final class InAppWebViewStorageWiper {
  Future<BrowserOutcome<void>>? _wipeFuture;

  Future<BrowserOutcome<void>> ensureWiped(Future<void> Function() wipe) {
    final Future<BrowserOutcome<void>>? existing = _wipeFuture;
    if (existing != null) return existing;
    final completer = Completer<BrowserOutcome<void>>();
    final Future<BrowserOutcome<void>> attempt = completer.future;
    _wipeFuture = attempt;
    unawaited(() async {
      try {
        await wipe();
        completer.complete(const BrowserCompleted<void>(null));
      } on Object catch (e) {
        if (identical(_wipeFuture, attempt)) {
          _wipeFuture = null;
        }
        completer.complete(
          BrowserCapabilityUnavailable<void>(
            'close',
            'Storage deletion not confirmed: $e',
          ),
        );
      }
    }());
    return attempt;
  }
}
