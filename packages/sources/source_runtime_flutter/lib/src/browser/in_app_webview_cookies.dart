import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:source_runtime/source_contracts.dart';

final RegExp _invalidCookieToken = RegExp(r'[\r\n;]');

/// Reads all cookies for [url] from `CookieManager` whose domain matches
/// `url.host`.
Future<List<BrowserCookie>> readInAppWebViewCookies(Uri url) async {
  final List<Cookie> raw = await CookieManager.instance().getCookies(
    url: WebUri.uri(url),
  );
  return <BrowserCookie>[
    for (final Cookie c in raw)
      if (cookieDomainMatchesHost(url.host, c.domain))
        BrowserCookie(
          name: c.name,
          value: c.value?.toString() ?? '',
          domain: c.domain,
          path: c.path,
          expires: c.expiresDate == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  c.expiresDate!,
                  isUtc: true,
                ),
          secure: c.isSecure ?? false,
          httpOnly: c.isHttpOnly ?? false,
        ),
  ];
}

/// Validates [cookie] fields against CRLF / semicolon injection, returning a
/// typed failure if invalid or `null` when valid.
BrowserCapabilityUnavailable<void>? validateBrowserCookie(BrowserCookie cookie) {
  for (final field in <String?>[
    cookie.name,
    cookie.value,
    cookie.domain,
    cookie.path,
  ]) {
    if (field != null && _invalidCookieToken.hasMatch(field)) {
      return const BrowserCapabilityUnavailable<void>(
        'setCookie',
        'Cookie attribute contains a disallowed control character or semicolon',
      );
    }
  }
  return null;
}

/// Writes [cookie] for [url] into `CookieManager`.
Future<void> writeInAppWebViewCookie(Uri url, BrowserCookie cookie) => CookieManager.instance().setCookie(
  url: WebUri.uri(url),
  name: cookie.name,
  value: cookie.value,
  domain: cookie.domain,
  path: cookie.path ?? '/',
  expiresDate: cookie.expires?.toUtc().millisecondsSinceEpoch,
  isSecure: cookie.secure,
  isHttpOnly: cookie.httpOnly,
);

/// Returns whether a cookie's [rawDomain] applies to [host].
bool cookieDomainMatchesHost(String host, String? rawDomain) {
  if (rawDomain == null || rawDomain.isEmpty) return true;
  final String h = host.toLowerCase();
  final String d = rawDomain.startsWith('.') ? rawDomain.substring(1).toLowerCase() : rawDomain.toLowerCase();
  return h == d || h.endsWith('.$d');
}
