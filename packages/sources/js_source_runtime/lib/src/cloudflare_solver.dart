import 'dart:async';
import 'dart:convert';

import 'package:unisource_api/unisource_api.dart';

/// Default wait for an automatic Cloudflare JS challenge to clear before
/// showing the page for visible user interaction.
const Duration defaultCloudflareAutoSolveWait = Duration(seconds: 8);

/// A failed browser step during challenge solving or WebView evaluation.
final class BrowserStepException implements Exception {
  const BrowserStepException(this.failure);

  final SourceFailure failure;

  @override
  String toString() => 'BrowserStepException($failure)';
}

/// Result of solving a Cloudflare challenge in a [BrowserPort] session.
final class CloudflareSolveResult {
  const CloudflareSolveResult({required this.cookies, this.userAgent});

  final List<BrowserCookie> cookies;
  final String? userAgent;

  Map<String, Object?> toJson() => <String, Object?>{
    'userAgent': userAgent,
    'cookies': <Object?>[for (final BrowserCookie c in cookies) c.toJson()],
  };
}

/// Solves a Cloudflare browser challenge over a [BrowserPort] session:
/// loads a URL, polls for automatic clearance up to a wait bound, and
/// escalates to [showBrowserInteraction] (with optional deadline pause/resume)
/// when a visible challenge remains.
final class CloudflareChallengeSolver {
  const CloudflareChallengeSolver(
    this.port, {
    required this.source,
    this.interactionTimeout,
    this.generation = 1,
    this.pauseDeadline,
    this.resumeDeadline,
  });

  final BrowserPort port;
  final SourceIdentity source;
  final Duration? interactionTimeout;
  final int generation;
  final void Function()? pauseDeadline;
  final void Function()? resumeDeadline;

  /// Whether an HTTP status + response headers/body indicates a Cloudflare
  /// browser challenge page.
  static bool isChallengeResponse({
    required int statusCode,
    required Map<String, String> headers,
    String? bodySnippet,
  }) {
    if (statusCode != 403 && statusCode != 503 && statusCode != 429) return false;
    String lookupHeader(String lowerName) {
      for (final MapEntry<String, String> entry in headers.entries) {
        if (entry.key.toLowerCase() == lowerName) return entry.value;
      }
      return '';
    }

    final String server = lookupHeader('server').toLowerCase();
    final String cfMitigated = lookupHeader('cf-mitigated').toLowerCase();
    if (cfMitigated == 'challenge') return true;
    final String body = bodySnippet ?? '';
    if (server.contains('cloudflare') &&
        RegExp(
          'just a moment|attention required|challenge-platform|cf-chl|_cf_chl_opt',
          caseSensitive: false,
        ).hasMatch(body)) {
      return true;
    }
    return false;
  }

  /// Opens a scoped browser session, loads [url], waits for challenge clearance
  /// (showing the window if needed), and returns the resulting cookies and
  /// browser user agent.
  Future<CloudflareSolveResult> solve({
    required String url,
    Map<String, String> headers = const <String, String>{},
    String? userAgent,
    List<BrowserCookie> cookies = const <BrowserCookie>[],
    Duration autoSolveWait = defaultCloudflareAutoSolveWait,
    Duration pollInterval = const Duration(milliseconds: 500),
    CancellationToken? cancel,
  }) async {
    final CancellationToken token = cancel ?? CancellationToken.none;
    final Uri? target = Uri.tryParse(url);
    if (target == null || !BrowserUrlPolicy.isNavigable(target) || BrowserUrlPolicy.isAboutBlank(target)) {
      throw BrowserStepException(
        CapabilityUnavailableFailure(
          'host.browser.load',
          'The Cloudflare bypass needs an http(s) URL, got "$url"',
        ),
      );
    }
    final BrowserSession session = unwrapBrowserOutcome(
      await port.openSession(
        BrowserSessionRequest(source: source, generation: generation, userAgent: userAgent),
        cancel: token,
      ),
    );
    try {
      for (final cookie in cookies) {
        unwrapBrowserOutcome(await session.setCookie(target, cookie, cancel: token));
      }
      unwrapBrowserOutcome(await session.loadUrl(target, headers: headers, cancel: token));
      _PageState state = await _pageState(session, token);
      final waited = Stopwatch()..start();
      while (state.challenged && waited.elapsed < autoSolveWait) {
        await Future<void>.delayed(pollInterval);
        if (token.isCancelled) throw BrowserStepException(CancelledFailure(token.reason ?? 'cancelled'));
        state = await _pageState(session, token);
      }
      if (state.challenged) {
        final Duration? timeout = interactionTimeout;
        if (timeout == null) {
          throw const BrowserStepException(
            InteractionRequiredFailure('Visible browser interactions are disabled for this run'),
          );
        }
        pauseDeadline?.call();
        try {
          unwrapBrowserOutcome(await showBrowserInteraction(session, timeout: timeout, cancel: token));
        } finally {
          resumeDeadline?.call();
        }
        state = await _pageState(session, token);
        if (state.challenged) {
          throw BrowserStepException(
            InteractionRequiredFailure('The Cloudflare challenge at $target was not solved'),
          );
        }
      }
      final List<BrowserCookie> solvedCookies = unwrapBrowserOutcome(await session.getCookies(target, cancel: token));
      return CloudflareSolveResult(
        userAgent: state.userAgent ?? userAgent,
        cookies: solvedCookies,
      );
    } finally {
      await session.close();
    }
  }

  Future<_PageState> _pageState(BrowserSession session, CancellationToken cancel) async {
    final String raw = unwrapBrowserOutcome(await session.evaluate(_challengeProbe, cancel: cancel));
    final Object? decoded = tryDecodeBrowserJson(raw);
    if (decoded is! Map<String, Object?>) return const _PageState(challenged: true);
    return _PageState(challenged: decoded['challenged'] != false, userAgent: decoded['userAgent'] as String?);
  }

  static const String _challengeProbe = '''
(function () {
  var t = String(document.title || '');
  var h = document.documentElement ? String(document.documentElement.innerHTML) : '';
  return {
    challenged: /just a moment|attention required/i.test(t) || /challenge-platform|cf-chl|_cf_chl_opt/i.test(h),
    userAgent: String(navigator.userAgent)
  };
})()''';
}

/// Unwraps a [BrowserOutcome] or throws [BrowserStepException] carrying the
/// corresponding typed [SourceFailure].
T unwrapBrowserOutcome<T>(BrowserOutcome<T> outcome) => switch (outcome) {
  BrowserCompleted<T>(:final T value) => value,
  _ => throw BrowserStepException(sourceFailureForBrowserOutcome(outcome)),
};

/// Maps a non-completed [BrowserOutcome] to its typed [SourceFailure].
SourceFailure sourceFailureForBrowserOutcome(BrowserOutcome<Object?> outcome) => switch (outcome) {
  BrowserCancelled<Object?>(:final String reason) => CancelledFailure(reason),
  BrowserInteractionRequired<Object?>(:final String reason) => InteractionRequiredFailure(reason),
  BrowserCapabilityUnavailable<Object?>(:final String operation, :final String reason) => CapabilityUnavailableFailure(
    operation,
    reason,
  ),
  BrowserNavigationFailed<Object?>(:final Uri url, :final String reason) => SourceErrorFailure(
    'Navigation to $url failed: $reason',
  ),
  BrowserScriptError<Object?>(:final String message) => SourceErrorFailure(message),
  BrowserCompleted<Object?>() => throw StateError('unexpected completed outcome'),
};

/// Decodes a JSON value returned by [BrowserSession.evaluate], unwrapping at
/// most one layer of JSON-encoded string when the platform WebView
/// double-encodes it while preserving plain JSON strings.
Object? tryDecodeBrowserJson(String text) {
  final Object? first;
  try {
    first = jsonDecode(text);
  } on FormatException {
    return null;
  }
  if (first is String) {
    try {
      return jsonDecode(first);
    } on FormatException {
      return first;
    }
  }
  return first;
}

final class _PageState {
  const _PageState({required this.challenged, this.userAgent});

  final bool challenged;
  final String? userAgent;
}
