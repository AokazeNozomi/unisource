import 'dart:async';
import 'dart:convert';

import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:unisource_api/unisource_api.dart';

/// A failed browser step; [failure] is reported as the operation's failure.
final class PaperbackBrowserException implements Exception {
  const PaperbackBrowserException(this.failure);

  final SourceFailure failure;

  @override
  String toString() => 'PaperbackBrowserException($failure)';
}

/// The context of one Paperback `executeInWebView` call.
final class WebViewExecution {
  const WebViewExecution({
    required this.html,
    required this.baseUrl,
    required this.inject,
    this.userAgent,
    this.cookies = const <BrowserCookie>[],
  });

  factory WebViewExecution.fromJs(Map<String, Object?> json) => WebViewExecution(
    html: json['html'] as String? ?? '',
    baseUrl: json['baseUrl'] as String? ?? '',
    inject: json['inject'] as String? ?? '',
    userAgent: json['userAgent'] as String?,
    cookies: <BrowserCookie>[
      for (final Object? c in json['cookies'] as List<Object?>? ?? const <Object?>[])
        if (c is Map<String, Object?> && c['name'] is String && c['value'] is String)
          BrowserCookie(
            name: c['name']! as String,
            value: c['value']! as String,
            domain: c['domain'] as String?,
            path: c['path'] as String?,
            expires: c['expires'] is String ? DateTime.tryParse(c['expires']! as String) : null,
            secure: c['secure'] == true,
            httpOnly: c['httpOnly'] == true,
          ),
    ],
  );

  final String html;
  final String baseUrl;

  /// A function body; its (possibly asynchronous) return value is the result.
  final String inject;
  final String? userAgent;
  final List<BrowserCookie> cookies;
}

/// A Paperback 0.8 `getCloudflareBypassRequestAsync()` request, as the host
/// adapter hands it over.
final class CloudflareBypass {
  const CloudflareBypass({
    required this.url,
    this.headers = const <String, String>{},
    this.userAgent,
    this.cookies = const <BrowserCookie>[],
  });

  factory CloudflareBypass.fromJs(Map<String, Object?> json) => CloudflareBypass(
    url: json['url'] as String? ?? '',
    headers: <String, String>{
      for (final MapEntry<String, Object?> h
          in (json['headers'] as Map<String, Object?>? ?? const <String, Object?>{}).entries)
        if (h.value != null) h.key: '${h.value}',
    },
    userAgent: json['userAgent'] as String?,
    cookies: WebViewExecution.fromJs(<String, Object?>{'cookies': json['cookies']}).cookies,
  );

  final String url;
  final Map<String, String> headers;
  final String? userAgent;
  final List<BrowserCookie> cookies;
}

/// Runs Paperback `executeInWebView` (0.9) and `getCloudflareBypassRequestAsync`
/// (0.8) directly over a [BrowserPort].
final class PaperbackBrowser {
  PaperbackBrowser(
    this.port, {
    required this.source,
    required this.resultTimeout,
    this.interactionTimeout,
    this.generation = 1,
    this.pauseDeadline,
    this.resumeDeadline,
  });

  final BrowserPort port;
  final SourceIdentity source;
  final Duration resultTimeout;
  final Duration? interactionTimeout;
  final int generation;
  final void Function()? pauseDeadline;
  final void Function()? resumeDeadline;

  static const String resultChannel = '__pbResult';

  Future<Map<String, Object?>> execute(WebViewExecution context, CancellationToken cancel) async {
    final Uri? base = Uri.tryParse(context.baseUrl);
    if (base == null || !BrowserUrlPolicy.isAllowedBaseUrl(base)) {
      throw PaperbackBrowserException(
        CapabilityUnavailableFailure(
          'host.browser.loadData',
          'executeInWebView needs an http(s) baseUrl, got "${context.baseUrl}"',
        ),
      );
    }
    final BrowserSession session = _unwrap(
      await port.openSession(
        BrowserSessionRequest(source: source, generation: generation, userAgent: context.userAgent),
        cancel: cancel,
      ),
    );
    try {
      for (final BrowserCookie cookie in context.cookies) {
        _unwrap(await session.setCookie(base, cookie, cancel: cancel));
      }
      final result = Completer<String>();
      _unwrap(
        await session.setMessageHandler(resultChannel, (String message) {
          if (!result.isCompleted) result.complete(message);
        }),
      );
      _unwrap(await session.loadData(context.html, baseUrl: base, cancel: cancel));
      unawaited(
        session
            .evaluate(_runner(context.inject), cancel: cancel)
            .then(
              (BrowserOutcome<String> outcome) {
                if (result.isCompleted) return;
                switch (outcome) {
                  case BrowserCompleted<String>(:final String value):
                    final Object? settled = tryDecodeBrowserJson(value);
                    if (settled is Map<String, Object?> &&
                        (settled.containsKey('ok') || settled.containsKey('error'))) {
                      result.complete(jsonEncode(settled));
                    }
                  case BrowserScriptError<String>(:final String message):
                    result.completeError(
                      PaperbackBrowserException(SourceErrorFailure('executeInWebView script threw: $message')),
                    );
                  default:
                    result.completeError(PaperbackBrowserException(sourceFailureForBrowserOutcome(outcome)));
                }
              },
              onError: (Object e, StackTrace st) {
                if (!result.isCompleted) result.completeError(e, st);
              },
            ),
      );
      final String message =
          await Future.any(<Future<String>>[
            result.future,
            cancel.whenCancelled.then<String>(
              (_) => throw PaperbackBrowserException(CancelledFailure(cancel.reason ?? 'cancelled')),
            ),
          ]).timeout(
            resultTimeout,
            onTimeout: () => throw PaperbackBrowserException(
              TimeoutFailure('executeInWebView produced no result within ${resultTimeout.inMilliseconds} ms'),
            ),
          );
      final Object? decoded = jsonDecode(message);
      if (decoded is! Map<String, Object?>) {
        throw const PaperbackBrowserException(SourceErrorFailure('executeInWebView returned a malformed result'));
      }
      if (decoded['error'] != null) {
        throw PaperbackBrowserException(SourceErrorFailure('executeInWebView script threw: ${decoded['error']}'));
      }
      final List<BrowserCookie> cookies = _unwrap(await session.getCookies(base, cancel: cancel));
      return <String, Object?>{
        'result': decoded['ok'],
        'cookies': <Object?>[for (final BrowserCookie c in cookies) c.toJson()],
      };
    } finally {
      await session.close();
    }
  }

  Future<Map<String, Object?>> bypassCloudflare(
    CloudflareBypass request,
    CancellationToken cancel, {
    required Duration autoSolveWait,
    Duration pollInterval = const Duration(milliseconds: 500),
  }) async {
    final solver = CloudflareChallengeSolver(
      port,
      source: source,
      interactionTimeout: interactionTimeout,
      generation: generation,
      pauseDeadline: pauseDeadline,
      resumeDeadline: resumeDeadline,
    );
    try {
      final CloudflareSolveResult solved = await solver.solve(
        url: request.url,
        headers: request.headers,
        userAgent: request.userAgent,
        cookies: request.cookies,
        autoSolveWait: autoSolveWait,
        pollInterval: pollInterval,
        cancel: cancel,
      );
      return solved.toJson();
    } on BrowserStepException catch (e) {
      throw PaperbackBrowserException(e.failure);
    }
  }

  static T _unwrap<T>(BrowserOutcome<T> outcome) {
    try {
      return unwrapBrowserOutcome(outcome);
    } on BrowserStepException catch (e) {
      throw PaperbackBrowserException(e.failure);
    }
  }

  static String _runner(String inject) =>
      '''
(function () {
  const post = (v) => { try { window.$resultChannel.postMessage(JSON.stringify(v)); } catch (_) {} };
  return Promise.resolve()
    .then(async () => { const r = await (async function () {
$inject
    })(); return { ok: r === undefined ? null : r }; })
    .catch((e) => ({ error: String((e && e.message) || e) }))
    .then((v) => { post(v); return v; });
})()''';
}
