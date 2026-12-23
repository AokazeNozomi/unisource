import 'dart:async';
import 'dart:convert';

import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:unisource_api/unisource_api.dart';

/// Minimum allowed timeout for `evaluateJavascriptViaWebview`.
const Duration minWebViewTimeout = Duration(seconds: 1);

/// Maximum allowed timeout for `evaluateJavascriptViaWebview`.
const Duration maxWebViewTimeout = Duration(seconds: 60);

/// Default timeout (in seconds) when `evaluateJavascriptViaWebview` receives
/// a missing or non-finite duration.
const int defaultWebViewTimeoutSeconds = 30;

/// Validates finiteness and clamps a source-supplied WebView timeout (seconds)
/// into `[1, 60]`.
int clampWebViewTimeoutSeconds(Object? raw, {int fallback = defaultWebViewTimeoutSeconds}) {
  final int safeFallback = fallback.clamp(minWebViewTimeout.inSeconds, maxWebViewTimeout.inSeconds);
  if (raw is! num) return safeFallback;
  if (raw.isNaN) return safeFallback;
  if (raw == double.infinity) return maxWebViewTimeout.inSeconds;
  if (raw == double.negativeInfinity) return minWebViewTimeout.inSeconds;
  if (raw <= minWebViewTimeout.inSeconds) return minWebViewTimeout.inSeconds;
  if (raw >= maxWebViewTimeout.inSeconds) return maxWebViewTimeout.inSeconds;
  return raw.toInt().clamp(minWebViewTimeout.inSeconds, maxWebViewTimeout.inSeconds);
}

/// Clamps [requested] into `[minWebViewTimeout, ceiling]`, where `ceiling` is
/// capped by both [maxWebViewTimeout] and [interactionTimeout] (when set).
Duration clampWebViewTimeout(Duration requested, {Duration? interactionTimeout}) {
  Duration ceiling = maxWebViewTimeout;
  if (interactionTimeout != null && interactionTimeout > Duration.zero && interactionTimeout < ceiling) {
    ceiling = interactionTimeout;
  }
  if (requested < minWebViewTimeout) return minWebViewTimeout;
  if (requested > ceiling) return ceiling;
  return requested;
}

/// Runs Mangayomi's `evaluateJavascriptViaWebview(url, headers, scripts, time)`
/// and Cloudflare challenge resolution over a [BrowserPort].
final class MangayomiHostBrowser {
  const MangayomiHostBrowser({
    required this.evaluateViaWebView,
    required this.solveCloudflare,
  });

  factory MangayomiHostBrowser.overPort(
    BrowserPort port, {
    required SourceIdentity source,
    Duration? interactionTimeout,
    Duration cloudflareAutoSolveWait = defaultCloudflareAutoSolveWait,
    void Function()? pauseDeadline,
    void Function()? resumeDeadline,
  }) => MangayomiHostBrowser(
    evaluateViaWebView:
        (
          String url,
          Map<String, String> headers,
          List<String> scripts,
          Duration timeout,
          CancellationToken cancel,
        ) => _evaluateOverPort(
          port,
          source: source,
          url: url,
          headers: headers,
          scripts: scripts,
          timeout: timeout,
          interactionTimeout: interactionTimeout,
          cancel: cancel,
        ),
    solveCloudflare:
        (
          String url,
          Map<String, String> headers,
          List<BrowserCookie> cookies,
          CancellationToken cancel,
        ) =>
            CloudflareChallengeSolver(
              port,
              source: source,
              interactionTimeout: interactionTimeout,
              pauseDeadline: pauseDeadline,
              resumeDeadline: resumeDeadline,
            ).solve(
              url: url,
              headers: headers,
              cookies: cookies,
              autoSolveWait: cloudflareAutoSolveWait,
              cancel: cancel,
            ),
  );

  final Future<String> Function(
    String url,
    Map<String, String> headers,
    List<String> scripts,
    Duration timeout,
    CancellationToken cancel,
  )
  evaluateViaWebView;

  final Future<CloudflareSolveResult> Function(
    String url,
    Map<String, String> headers,
    List<BrowserCookie> cookies,
    CancellationToken cancel,
  )
  solveCloudflare;

  static Future<String> _evaluateOverPort(
    BrowserPort port, {
    required SourceIdentity source,
    required String url,
    required Map<String, String> headers,
    required List<String> scripts,
    required Duration timeout,
    required Duration? interactionTimeout,
    required CancellationToken cancel,
  }) async {
    final Duration effectiveTimeout = clampWebViewTimeout(timeout, interactionTimeout: interactionTimeout);
    final Uri? target = Uri.tryParse(url);
    if (target == null || !BrowserUrlPolicy.isNavigable(target) || BrowserUrlPolicy.isAboutBlank(target)) {
      throw BrowserStepException(
        CapabilityUnavailableFailure(
          'evaluateJavascriptViaWebview',
          'evaluateJavascriptViaWebview requires an http(s) URL, got "$url"',
        ),
      );
    }
    final BrowserSession session = unwrapBrowserOutcome(
      await port.openSession(
        BrowserSessionRequest(source: source, generation: 1, userAgent: headers['User-Agent'] ?? headers['user-agent']),
        cancel: cancel,
      ),
    );
    try {
      Future<String> run() async {
        unwrapBrowserOutcome(await session.loadUrl(target, headers: headers, cancel: cancel));
        var lastResult = '';
        for (final script in scripts) {
          final String raw = unwrapBrowserOutcome(await session.evaluate(script, cancel: cancel));
          final Object? decoded = _decodeStringOrRaw(raw);
          lastResult = decoded == null ? '' : (decoded is String ? decoded : jsonEncode(decoded));
        }
        return lastResult;
      }

      return await run().timeout(
        effectiveTimeout,
        onTimeout: () => throw BrowserStepException(
          TimeoutFailure('evaluateJavascriptViaWebview timed out after ${effectiveTimeout.inMilliseconds} ms'),
        ),
      );
    } finally {
      await session.close();
    }
  }

  static Object? _decodeStringOrRaw(String raw) {
    try {
      return jsonDecode(raw);
    } on FormatException {
      return raw;
    }
  }
}
