import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:unisource_runner/unisource_runner.dart'
    show BrowserCookie, CancellationToken, ReplayMissException, hostRequestTimeout;

/// Callback invoked when a Mangayomi HTTP response hits a Cloudflare challenge.
typedef MangayomiCloudflareSolver = Future<CloudflareSolveResult> Function(
  String url,
  Map<String, String> headers,
  List<BrowserCookie> cookies,
  CancellationToken cancel,
);

/// Default user-agent string used when a source does not specify one.
const String mangayomiDefaultUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// Session-scoped HTTP client backing both Mangayomi JS (`Client`) and Dart
/// (`Client`) extensions as well as all built-in video extractors and EPUB
/// fetchers.
///
/// Enforces `http`/`https` schemes, bounded response body reads, redirect
/// limits, per-session cookie persistence (never shared across packages),
/// capture replay miss propagation, and optional Cloudflare challenge retry
/// through `BrowserPort`.
final class MangayomiHttp {
  MangayomiHttp(
    this.client, {
    this.defaultTimeout = hostRequestTimeout,
    this.defaultMaxBodyBytes = 64 * 1024 * 1024,
    this.cloudflareSolver,
  });

  final http.Client client;
  final Duration defaultTimeout;
  final int defaultMaxBodyBytes;
  final MangayomiCloudflareSolver? cloudflareSolver;

  /// Requests that missed a committed capture in replay mode.
  final List<String> captureMisses = <String>[];

  /// Session-scoped cookies keyed by `host|name`.
  final Map<String, BrowserCookie> _cookies = <String, BrowserCookie>{};
  String? _solvedUserAgent;

  static const int maxAllowedRedirects = 20;

  static const Object _cloudflareGuardZoneKey = Object();

  /// Runs [body] with [onBeforeSolve] invoked synchronously before any
  /// Cloudflare challenge solve triggered inside [body].
  static Future<T> runWithCloudflareGuard<T>(
    void Function() onBeforeSolve,
    Future<T> Function() body,
  ) => runZoned(
    body,
    zoneValues: <Object?, Object?>{_cloudflareGuardZoneKey: onBeforeSolve},
  );

  static int _clampMaxRedirects(Object? raw, {int fallback = 5}) {
    if (raw is! num || !raw.isFinite) return fallback;
    if (raw <= 0) return 0;
    if (raw >= maxAllowedRedirects) return maxAllowedRedirects;
    return raw.toInt().clamp(0, maxAllowedRedirects);
  }

  /// Executes one HTTP request and returns Mangayomi's response map shape
  /// (`body`, `bodyBytes`, `headers`, `statusCode`, `isRedirect`,
  /// `persistentConnection`, `reasonPhrase`, `request`).
  Future<Map<String, Object?>> exchange({
    required String method,
    required String url,
    Map<String, String>? headers,
    Object? body,
    Map<String, Object?>? reqCopyWith,
    int? maxBodyBytes,
    CancellationToken? cancel,
  }) async {
    final int limit = maxBodyBytes ?? defaultMaxBodyBytes;
    final bool followRedirects = reqCopyWith?['followRedirects'] as bool? ?? true;
    final int maxRedirects = _clampMaxRedirects(reqCopyWith?['maxRedirects']);
    final String upperMethod = method.toUpperCase();

    _HttpResult result = await _sendFollowingRedirects(
      method: upperMethod,
      url: url,
      headers: headers,
      body: body,
      followRedirects: followRedirects,
      maxRedirects: maxRedirects,
      maxBodyBytes: limit,
      cancel: cancel,
    );

    if (CloudflareChallengeSolver.isChallengeResponse(
      statusCode: result.statusCode,
      headers: result.headers,
      bodySnippet: result.bodySnippet,
    )) {
      final MangayomiCloudflareSolver? solver = cloudflareSolver;
      if (solver == null) {
        throw const HostCallError(
          '[interaction-required] Cloudflare challenge encountered and no browser port is configured',
        );
      }
      final Object? zoneGuard = Zone.current[_cloudflareGuardZoneKey];
      if (zoneGuard is void Function()) {
        zoneGuard();
      }
      final solverHeaders = Map<String, String>.of(result.effectiveHeaders);
      if (!_sameOrigin(_parseAllowedUri(url), result.finalUrl)) {
        solverHeaders.removeWhere((String k, String _) {
          final String lower = k.toLowerCase();
          return lower == 'authorization' || lower == 'cookie';
        });
      }
      final CloudflareSolveResult solved = await solver(
        result.finalUrl.toString(),
        solverHeaders,
        _cookiesFor(result.finalUrl),
        cancel ?? CancellationToken.none,
      );
      if (solved.userAgent != null && solved.userAgent!.isNotEmpty) {
        _solvedUserAgent = solved.userAgent;
      }
      for (final BrowserCookie cookie in solved.cookies) {
        _storeCookie(result.finalUrl.host, cookie);
      }
      result = await _sendFollowingRedirects(
        method: upperMethod,
        url: url,
        headers: headers,
        body: body,
        followRedirects: followRedirects,
        maxRedirects: maxRedirects,
        maxBodyBytes: limit,
        cancel: cancel,
      );
    }

    return result.toWireMap();
  }

  /// Convenience helper for host-side Dart callers (extractors, EPUB parser)
  /// returning a standard `package:http` [http.Response].
  Future<http.Response> sendResponse({
    required String method,
    required Uri url,
    Map<String, String>? headers,
    Object? body,
    Map<String, Object?>? reqCopyWith,
    int? maxBodyBytes,
    CancellationToken? cancel,
  }) async {
    final Map<String, Object?> wire = await exchange(
      method: method,
      url: url.toString(),
      headers: headers,
      body: body,
      reqCopyWith: reqCopyWith,
      maxBodyBytes: maxBodyBytes,
      cancel: cancel,
    );
    final bytes = wire['bodyBytes']! as Uint8List;
    final respHeaders = <String, String>{
      for (final MapEntry<Object?, Object?> e in (wire['headers']! as Map<Object?, Object?>).entries)
        '${e.key}': '${e.value}',
    };
    final reqMap = wire['request']! as Map<Object?, Object?>;
    final Uri finalUri = Uri.parse(reqMap['url']! as String);
    final req = http.Request(method.toUpperCase(), finalUri);
    return http.Response.bytes(
      bytes,
      wire['statusCode']! as int,
      request: req,
      headers: respHeaders,
      isRedirect: wire['isRedirect'] == true,
      persistentConnection: wire['persistentConnection'] == true,
      reasonPhrase: wire['reasonPhrase'] as String?,
    );
  }

  Future<_HttpResult> _sendFollowingRedirects({
    required String method,
    required String url,
    required Map<String, String>? headers,
    required Object? body,
    required bool followRedirects,
    required int maxRedirects,
    required int maxBodyBytes,
    CancellationToken? cancel,
  }) async {
    Uri currentUri = _parseAllowedUri(url);
    var currentMethod = method;
    var currentBody = body;
    final Map<String, String>? currentHeaders = headers == null ? null : Map<String, String>.of(headers);
    var redirects = 0;

    while (true) {
      if (cancel != null && cancel.isCancelled) {
        throw HostCallError(
          '[cancelled] ${cancel.reason ?? 'Request cancelled'}',
          details: <String, Object?>{'url': currentUri.toString()},
        );
      }
      final http.Request req = _buildRequest(currentMethod, currentUri, currentHeaders, currentBody);
      req.followRedirects = false;
      final http.StreamedResponse streamed;
      final Uint8List responseBytes;
      try {
        final Future<http.StreamedResponse> sendFuture = client.send(req).timeout(defaultTimeout);
        if (cancel == null) {
          streamed = await sendFuture;
        } else {
          final http.StreamedResponse? res = await Future.any<http.StreamedResponse?>(<Future<http.StreamedResponse?>>[
            sendFuture,
            cancel.whenCancelled.then((_) => null),
          ]);
          if (cancel.isCancelled || res == null) {
            unawaited(
              sendFuture.then(
                (http.StreamedResponse s) => s.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel(),
                onError: (Object _, StackTrace _) {},
              ),
            );
            throw HostCallError(
              '[cancelled] ${cancel.reason ?? 'Request cancelled'}',
              details: <String, Object?>{'url': currentUri.toString()},
            );
          }
          streamed = res;
        }
        responseBytes = await readBoundedBody(
          streamed,
          maxBodyBytes,
          url: currentUri.toString(),
          timeout: defaultTimeout,
          cancel: cancel,
        );
      } on ReplayMissException catch (e) {
        captureMisses.add(e.requestKey);
        throw HostCallError(
          '[capture-miss] No committed capture for ${e.requestKey}',
          details: <String, Object?>{'url': currentUri.toString()},
        );
      } on TimeoutException {
        throw HostCallError(
          'Request timed out after ${defaultTimeout.inMilliseconds} ms',
          details: <String, Object?>{'url': currentUri.toString(), 'method': currentMethod},
        );
      } on HostCallError {
        rethrow;
      } on Object catch (e) {
        throw HostCallError(
          'Request failed: $e',
          details: <String, Object?>{'url': currentUri.toString(), 'method': currentMethod},
        );
      }

      _captureSetCookies(currentUri.host, streamed.headersSplitValues['set-cookie'] ?? const <String>[]);
      final String? location = streamed.headers['location'];
      final bool isRedirect =
          streamed.statusCode >= 300 && streamed.statusCode < 400 && location != null && location.isNotEmpty;

      if (followRedirects && isRedirect && redirects < maxRedirects) {
        redirects++;
        final Uri nextUri = _parseAllowedUri(currentUri.resolve(location).toString());
        if (!_sameOrigin(currentUri, nextUri) && currentHeaders != null) {
          currentHeaders.removeWhere((String k, String _) {
            final String lower = k.toLowerCase();
            return lower == 'authorization' || lower == 'cookie';
          });
        }
        currentUri = nextUri;
        if (streamed.statusCode == 301 || streamed.statusCode == 302 || streamed.statusCode == 303) {
          if (currentMethod != 'GET' && currentMethod != 'HEAD') {
            currentMethod = 'GET';
            currentBody = null;
            currentHeaders?.removeWhere((String k, String _) {
              final String lower = k.toLowerCase();
              return lower == 'content-type' || lower == 'content-length';
            });
          }
        }
        continue;
      }

      final normalizedHeaders = <String, String>{
        for (final MapEntry<String, String> e in streamed.headers.entries) e.key.toLowerCase(): e.value,
      };
      return _HttpResult(
        finalUrl: currentUri,
        method: currentMethod,
        requestHeaders: req.headers,
        effectiveHeaders: currentHeaders == null ? const <String, String>{} : Map<String, String>.of(currentHeaders),
        contentLength: req.contentLength,
        followRedirects: followRedirects,
        maxRedirects: maxRedirects,
        statusCode: streamed.statusCode,
        headers: normalizedHeaders,
        bodyBytes: responseBytes,
        isRedirect: isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
      );
    }
  }

  Uri _parseAllowedUri(String raw) {
    final Uri uri;
    try {
      uri = Uri.parse(raw);
    } on FormatException catch (e) {
      throw HostCallError('Invalid URL: ${e.message}', details: <String, Object?>{'url': raw});
    }
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      throw HostCallError(
        '[capability-unavailable] Only http and https URLs are allowed',
        details: <String, Object?>{'url': raw},
      );
    }
    return uri;
  }

  http.Request _buildRequest(String method, Uri uri, Map<String, String>? headers, Object? body) {
    final req = http.Request(method, uri);
    var hasUserAgent = false;
    var hasCookie = false;
    String? contentType;
    if (headers != null) {
      headers.forEach((String k, String v) {
        req.headers[k] = v;
        final String lower = k.toLowerCase();
        if (lower == 'user-agent') hasUserAgent = true;
        if (lower == 'cookie') hasCookie = true;
        if (lower == 'content-type') contentType = v;
      });
    }
    if (!hasUserAgent) {
      req.headers['User-Agent'] = _solvedUserAgent ?? mangayomiDefaultUserAgent;
    }
    final List<BrowserCookie> matching = _cookiesFor(uri);
    if (matching.isNotEmpty) {
      final String cookieHeader = matching.map((BrowserCookie c) => '${c.name}=${c.value}').join('; ');
      if (hasCookie) {
        final String existingKey = req.headers.keys.firstWhere((String k) => k.toLowerCase() == 'cookie');
        final String existing = req.headers[existingKey] ?? '';
        req.headers[existingKey] = existing.isEmpty ? cookieHeader : '$existing; $cookieHeader';
      } else {
        req.headers['Cookie'] = cookieHeader;
      }
    }
    if (body != null) {
      if (contentType != null && contentType!.toLowerCase().contains('application/json')) {
        req.body = body is String ? body : jsonEncode(body);
      } else if (body is String) {
        req.body = body;
      } else if (body is Uint8List) {
        req.bodyBytes = body;
      } else if (body is List<int>) {
        req.bodyBytes = body;
      } else if (body is Map<Object?, Object?>) {
        req.bodyFields = <String, String>{
          for (final MapEntry<Object?, Object?> e in body.entries) '${e.key}': '${e.value ?? ''}',
        };
      } else {
        req.body = '$body';
      }
    }
    return req;
  }

  void _captureSetCookies(String host, List<String> rawHeaders) {
    final DateTime now = DateTime.now().toUtc();
    for (final header in rawHeaders) {
      final List<String> parts = header.split(';');
      if (parts.isEmpty) continue;
      final int eq = parts.first.indexOf('=');
      if (eq <= 0) continue;
      final String name = parts.first.substring(0, eq).trim();
      final String value = parts.first.substring(eq + 1).trim();
      String? domain;
      String? path;
      DateTime? expires;
      int? maxAgeSeconds;
      var secure = false;
      var httpOnly = false;
      for (final String attr in parts.skip(1)) {
        final String trimmed = attr.trim();
        final int idx = trimmed.indexOf('=');
        final String key = (idx < 0 ? trimmed : trimmed.substring(0, idx)).trim().toLowerCase();
        final String val = idx < 0 ? '' : trimmed.substring(idx + 1).trim();
        switch (key) {
          case 'domain':
            if (val.isNotEmpty) domain = val;
          case 'path':
            if (val.isNotEmpty) path = val;
          case 'expires':
            if (val.isNotEmpty) {
              try {
                expires = HttpDate.parse(val).toUtc();
              } on Object {
                // Ignore unparseable Expires per RFC 6265.
              }
            }
          case 'max-age':
            final int? parsed = int.tryParse(val);
            if (parsed != null) maxAgeSeconds = parsed;
          case 'secure':
            secure = true;
          case 'httponly':
            httpOnly = true;
        }
      }
      if (domain != null && !_isAllowedCookieDomain(host, domain)) {
        continue;
      }
      // RFC 6265: Max-Age takes precedence over Expires.
      final DateTime? effectiveExpires = maxAgeSeconds != null
          ? (maxAgeSeconds <= 0
                ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
                : now.add(Duration(seconds: maxAgeSeconds)))
          : expires;
      _storeCookie(
        host,
        BrowserCookie(
          name: name,
          value: value,
          domain: domain ?? host,
          path: path ?? '/',
          expires: effectiveExpires,
          secure: secure,
          httpOnly: httpOnly,
        ),
        now: now,
      );
    }
  }

  void _storeCookie(String fallbackHost, BrowserCookie cookie, {DateTime? now}) {
    final DateTime current = (now ?? DateTime.now()).toUtc();
    final String? rawDomain = cookie.domain?.trim();
    final String effectiveDomain;
    if (rawDomain != null && rawDomain.isNotEmpty) {
      if (!_isAllowedCookieDomain(fallbackHost, rawDomain)) {
        return;
      }
      effectiveDomain = rawDomain.replaceFirst(RegExp(r'^\.'), '').toLowerCase();
    } else {
      final String normalizedFallback = fallbackHost.trim().toLowerCase();
      if (normalizedFallback.isEmpty) return;
      effectiveDomain = normalizedFallback;
    }
    final key = '$effectiveDomain|${cookie.name}';
    final DateTime? expires = cookie.expires;
    if (expires != null && !expires.toUtc().isAfter(current)) {
      _cookies.remove(key);
      return;
    }
    _cookies[key] = BrowserCookie(
      name: cookie.name,
      value: cookie.value,
      domain: effectiveDomain,
      path: cookie.path ?? '/',
      expires: expires,
      secure: cookie.secure,
      httpOnly: cookie.httpOnly,
    );
  }

  List<BrowserCookie> _cookiesFor(Uri uri) {
    final DateTime now = DateTime.now().toUtc();
    final expiredKeys = <String>[];
    final matched = <BrowserCookie>[];
    for (final MapEntry<String, BrowserCookie> entry in _cookies.entries) {
      final BrowserCookie cookie = entry.value;
      final DateTime? expires = cookie.expires;
      if (expires != null && !expires.toUtc().isAfter(now)) {
        expiredKeys.add(entry.key);
        continue;
      }
      if (cookie.matchesUrl(uri)) matched.add(cookie);
    }
    expiredKeys.forEach(_cookies.remove);
    return matched;
  }

  static bool _sameOrigin(Uri a, Uri b) {
    int portOf(Uri u) => u.hasPort ? u.port : (u.scheme.toLowerCase() == 'https' ? 443 : 80);
    return a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
        a.host.toLowerCase() == b.host.toLowerCase() &&
        portOf(a) == portOf(b);
  }

  static bool _isAllowedCookieDomain(String requestHost, String rawDomain) {
    final String host = requestHost.toLowerCase();
    final String domain = rawDomain.trim().replaceFirst(RegExp(r'^\.'), '').toLowerCase();
    if (domain.isEmpty) return false;
    if (host == domain) return true;
    // Reject single-label domains (e.g. "com") when setting cookies for a subdomain.
    if (!domain.contains('.')) return false;
    return host.endsWith('.$domain');
  }

  /// Clears session cookies and solved user agent.
  void clearSessionState() {
    _cookies.clear();
    _solvedUserAgent = null;
  }
}

final class _HttpResult {
  const _HttpResult({
    required this.finalUrl,
    required this.method,
    required this.requestHeaders,
    required this.effectiveHeaders,
    required this.contentLength,
    required this.followRedirects,
    required this.maxRedirects,
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
    required this.isRedirect,
    required this.persistentConnection,
    required this.reasonPhrase,
  });

  final Uri finalUrl;
  final String method;
  final Map<String, String> requestHeaders;
  final Map<String, String> effectiveHeaders;
  final int contentLength;
  final bool followRedirects;
  final int maxRedirects;
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;
  final bool isRedirect;
  final bool persistentConnection;
  final String? reasonPhrase;

  String get bodyText => utf8.decode(bodyBytes, allowMalformed: true);

  String get bodySnippet {
    final int len = bodyBytes.length < 4096 ? bodyBytes.length : 4096;
    return utf8.decode(bodyBytes.sublist(0, len), allowMalformed: true);
  }

  Map<String, Object?> toWireMap() => <String, Object?>{
    'body': bodyText,
    'bodyBytes': bodyBytes,
    'headers': headers,
    'isRedirect': isRedirect,
    'persistentConnection': persistentConnection,
    'reasonPhrase': reasonPhrase,
    'statusCode': statusCode,
    'request': <String, Object?>{
      'contentLength': contentLength,
      'finalized': true,
      'followRedirects': followRedirects,
      'headers': requestHeaders,
      'maxRedirects': maxRedirects,
      'method': method,
      'persistentConnection': persistentConnection,
      'url': finalUrl.toString(),
    },
  };
}
