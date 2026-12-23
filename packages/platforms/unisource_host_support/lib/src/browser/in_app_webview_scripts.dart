import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:unisource_api/unisource_api.dart';

/// Builds `InAppWebViewSettings` and enforces offline allowlist host checks.
abstract final class InAppWebViewSettingsPolicy {
  static InAppWebViewSettings build({
    required Set<String>? offlineAllowedHosts,
    required bool inspectable,
    String? initialUserAgent,
  }) {
    final isIOS = defaultTargetPlatform == TargetPlatform.iOS;
    final blockers = <ContentBlocker>[
      // `ContentBlockerActionType.IGNORE_PREVIOUS_RULES` is iOS WKContentRuleList-only;
      // Android enforces `offlineAllowedHosts` in navigation/intercept callbacks.
      if (offlineAllowedHosts != null && isIOS) ...<ContentBlocker>[
        for (final String scheme in const <String>['https?', 'wss?'])
          ContentBlocker(
            trigger: ContentBlockerTrigger(urlFilter: '^$scheme://'),
            action: ContentBlockerAction(type: ContentBlockerActionType.BLOCK),
          ),
        for (final String host in offlineAllowedHosts)
          for (final String scheme in const <String>['https?', 'wss?']) ...<ContentBlocker>[
            ContentBlocker(
              trigger: ContentBlockerTrigger(
                urlFilter: '^$scheme://${RegExp.escape(host)}/',
              ),
              action: ContentBlockerAction(
                type: ContentBlockerActionType.IGNORE_PREVIOUS_RULES,
              ),
            ),
            ContentBlocker(
              trigger: ContentBlockerTrigger(
                urlFilter: '^$scheme://${RegExp.escape(host)}:[0-9]+/',
              ),
              action: ContentBlockerAction(
                type: ContentBlockerActionType.IGNORE_PREVIOUS_RULES,
              ),
            ),
          ],
      ],
    ];
    return InAppWebViewSettings(
      allowFileAccess: false,
      allowContentAccess: false,
      cacheEnabled: false,
      // Keep incognito disabled on all platforms (including iOS): on iOS,
      // `incognito: true` creates a per-WebView `WKWebsiteDataStore.nonPersistent()`
      // while `CookieManager.instance()` hardcodes `WKWebsiteDataStore.default()`,
      // breaking cookie bridging. Cross-source isolation is enforced instead via
      // exclusive single-source storage ownership and wipes under `_storageLock`.
      // ignore: avoid_redundant_argument_values
      incognito: false,
      isInspectable: inspectable,
      userAgent: initialUserAgent ?? '',
      useShouldOverrideUrlLoading: true,
      useShouldInterceptRequest: offlineAllowedHosts != null,
      useOnNavigationResponse: isIOS,
      javaScriptHandlersForMainFrameOnly: true,
      javaScriptBridgeForMainFrameOnly: true,
      pluginScriptsForMainFrameOnly: true,
      contentBlockers: blockers,
    );
  }

  /// Builds Android `ProxyController` settings that route all non-allowlisted
  /// traffic (including WebSockets and Service Worker fetches, which bypass
  /// `shouldInterceptRequest`) to a refusing loopback proxy without DIRECT
  /// fallback or implicit loopback bypasses.
  static ProxySettings androidOfflineProxySettings(Set<String> offlineAllowedHosts) {
    final bypassRules = <String>[
      for (final String raw in offlineAllowedHosts)
        if (raw.trim().isNotEmpty) _normalizeProxyBypassHost(raw.trim()),
    ];
    return ProxySettings(
      proxyRules: <ProxyRule>[ProxyRule(url: 'http://127.0.0.1:1')],
      bypassRules: bypassRules,
      removeImplicitRules: true,
      bypassSimpleHostnames: false,
    );
  }

  static String _normalizeProxyBypassHost(String host) {
    final String lower = host.toLowerCase();
    if (lower.contains(':') && !lower.startsWith('[')) {
      return '[$lower]';
    }
    return lower;
  }

  static bool isHostAllowed(Uri uri, Set<String>? offlineAllowedHosts) {
    if (offlineAllowedHosts == null) return true;
    final String scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https' && scheme != 'ws' && scheme != 'wss') {
      return true;
    }
    return offlineAllowedHosts.contains(uri.host.toLowerCase());
  }
}

/// JavaScript evaluation wrapper and message-channel script generator for
/// `InAppWebViewBrowserSession`.
abstract final class InAppWebViewScriptBridge {
  static const String offlineGuardGroupName = 'unisource-offline-guard';

  static final String _controlCharTable = jsonEncode(<String, String>{
    for (var c = 0; c < 0x20; c++) String.fromCharCode(c): '\\u${c.toRadixString(16).padLeft(4, '0')}',
  });

  static const String evaluateBody = '''
var v;
try { v = (0, eval)(s); v = await v; }
catch (e) {
  var m;
  try { m = (e !== null && typeof e === 'object' && 'message' in e) ? String(e.name) + ': ' + String(e.message) : String(e); }
  catch (x) { m = 'The script threw a value that cannot be converted to a string'; }
  return JSON.stringify({e: m});
}
var j;
try { j = JSON.stringify(v); } catch (x) { j = undefined; }
return JSON.stringify({ok: j === undefined ? 'null' : j});
''';

  /// Interprets the wire result returned by `callAsyncJavaScript(evaluateBody)`.
  static BrowserOutcome<String> decodeEvaluationResult(CallAsyncJavaScriptResult? res) {
    if (res == null) return const BrowserCompleted<String>('null');
    if (res.error != null) return BrowserScriptError<String>(res.error!);
    final Object? raw = res.value;
    if (raw is String) {
      final wire = jsonDecode(raw) as Map<String, Object?>;
      final Object? err = wire['e'];
      if (err is String) return BrowserScriptError<String>(err);
      return BrowserCompleted<String>(wire['ok'] as String? ?? 'null');
    }
    return BrowserCompleted<String>(jsonEncode(raw));
  }

  /// Creates the main-frame-only `AT_DOCUMENT_START` [UserScript] for a
  /// message channel.
  static UserScript channelUserScript({
    required String groupName,
    required String bridgeName,
    required String channelName,
  }) => UserScript(
    groupName: groupName,
    source: channelScript(bridgeName: bridgeName, channelName: channelName),
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    // Explicit for security: bridge script carries _bridgeName and must never run in iframes.
    // ignore: avoid_redundant_argument_values
    forMainFrameOnly: true,
  );

  /// Generates the `AT_DOCUMENT_START` injection script that exposes
  /// `window.<channelName>.postMessage(...)` forwarding to [bridgeName].
  ///
  /// Only executes in the top-level frame, captures the native handler eagerly
  /// before page scripts run, and serializes the message envelope without
  /// `JSON.stringify` or any prototype-reachable helper so page scripts cannot
  /// intercept [bridgeName] or tamper with serialization.
  static String channelScript({required String bridgeName, required String channelName}) =>
      '''
(function(){
  if (window !== window.top) return;
  var bridge = ${jsonEncode(bridgeName)};
  var ch = ${jsonEncode(channelName)};
  var fiaw = window.flutter_inappwebview;
  var call = fiaw && typeof fiaw.callHandler === 'function' ? fiaw.callHandler.bind(fiaw) : null;
  if (!call) return;
  var X = $_controlCharTable;
  function Q(s){var r='"',i=0,c;for(;i<s.length;i++){c=s[i];if(c==='"')r+='\\\\"';else if(c==='\\\\')r+='\\\\\\\\';else if(c<' ')r+=X[c];else r+=c;}return r+'"';}
  var origin = String(window.location && window.location.origin || '');
  Object.defineProperty(window, ch, {
    configurable: true,
    value: Object.freeze({
      postMessage: function(msg) {
        if (typeof msg !== 'string') return;
        call(bridge, '{"name":'+Q(ch)+',"message":'+Q(msg)+',"origin":'+Q(origin)+'}');
      }
    })
  });
})();
''';

  /// Creates an `AT_DOCUMENT_START` defense-in-depth [UserScript] that guards
  /// `WebSocket`, `EventSource`, and `navigator.serviceWorker` against
  /// non-allowlisted hosts in all frames. Contains no secrets.
  static UserScript offlineHardeningUserScript(Set<String> offlineAllowedHosts) => UserScript(
    groupName: offlineGuardGroupName,
    source: offlineHardeningScript(offlineAllowedHosts),
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    forMainFrameOnly: false,
  );

  /// JavaScript defense-in-depth guard installed in offline mode to block
  /// non-allowlisted `WebSocket` / `EventSource` connections and all Service
  /// Worker registrations.
  static String offlineHardeningScript(Set<String> offlineAllowedHosts) {
    final normalized = <String>[
      for (final String raw in offlineAllowedHosts)
        if (raw.trim().isNotEmpty) raw.trim().toLowerCase(),
    ]..sort();
    return '''
(function(){
  var allow = Object.create(null);
  var list = ${jsonEncode(normalized)};
  for (var i = 0; i < list.length; i++) {
    var h = list[i];
    allow[h] = true;
    if (h.length > 2 && h[0] === '[' && h[h.length - 1] === ']') {
      allow[h.slice(1, -1)] = true;
    }
  }
  var OrigURL = window.URL;
  var OrigTypeError = window.TypeError;
  var OrigPromise = window.Promise;
  var hasOwn = Object.prototype.hasOwnProperty;
  var defineProp = Object.defineProperty;
  var loc = window.location;
  function isAllowed(raw) {
    try {
      var u = new OrigURL(String(raw), loc && loc.href ? loc.href : 'about:blank');
      var scheme = String(u.protocol || '').toLowerCase();
      if (scheme !== 'http:' && scheme !== 'https:' && scheme !== 'ws:' && scheme !== 'wss:') {
        return true;
      }
      var host = String(u.hostname || '').toLowerCase();
      if (hasOwn.call(allow, host)) return true;
      if (host.length > 2 && host[0] === '[' && host[host.length - 1] === ']') {
        return hasOwn.call(allow, host.slice(1, -1));
      }
      return false;
    } catch (e) {
      return false;
    }
  }
  var OrigWS = window.WebSocket;
  if (typeof OrigWS === 'function') {
    var GuardedWS = function WebSocket(url, protocols) {
      if (!isAllowed(url)) {
        throw new OrigTypeError('WebSocket blocked by offline allowlist');
      }
      return arguments.length > 1 ? new OrigWS(url, protocols) : new OrigWS(url);
    };
    GuardedWS.prototype = OrigWS.prototype;
    GuardedWS.CONNECTING = OrigWS.CONNECTING;
    GuardedWS.OPEN = OrigWS.OPEN;
    GuardedWS.CLOSING = OrigWS.CLOSING;
    GuardedWS.CLOSED = OrigWS.CLOSED;
    try {
      defineProp(window, 'WebSocket', { value: GuardedWS, writable: false, configurable: false });
    } catch (e) {}
  }
  var OrigES = window.EventSource;
  if (typeof OrigES === 'function') {
    var GuardedES = function EventSource(url, init) {
      if (!isAllowed(url)) {
        throw new OrigTypeError('EventSource blocked by offline allowlist');
      }
      return arguments.length > 1 ? new OrigES(url, init) : new OrigES(url);
    };
    GuardedES.prototype = OrigES.prototype;
    GuardedES.CONNECTING = OrigES.CONNECTING;
    GuardedES.OPEN = OrigES.OPEN;
    GuardedES.CLOSED = OrigES.CLOSED;
    try {
      defineProp(window, 'EventSource', { value: GuardedES, writable: false, configurable: false });
    } catch (e) {}
  }
  if (typeof navigator !== 'undefined' && navigator && navigator.serviceWorker) {
    try {
      defineProp(navigator.serviceWorker, 'register', {
        value: function() {
          return OrigPromise.reject(new OrigTypeError('ServiceWorker blocked by offline allowlist'));
        },
        writable: false,
        configurable: false
      });
    } catch (e) {}
    try {
      defineProp(navigator, 'serviceWorker', {
        value: undefined,
        writable: false,
        configurable: false
      });
    } catch (e) {}
  }
})();
''';
  }

  /// Decodes a raw JSON payload emitted by the injected channel bridge and
  /// dispatches it through [channels]. Malformed payloads are silently dropped.
  static void dispatchBridgeMessage(
    String raw, {
    required BrowserChannelRegistry channels,
    required Uri? documentUrl,
    required void Function(String message) onLog,
  }) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, Object?>) return;
      final frameOrigin = decoded['origin'] as String?;
      channels.dispatch(
        channel: decoded['name'],
        message: decoded['message'],
        documentUrl: documentUrl,
        frameOrigin: frameOrigin == null ? null : Uri.tryParse(frameOrigin),
        onLog: onLog,
      );
    } on FormatException {
      // Malformed page message; drop.
    }
  }
}
