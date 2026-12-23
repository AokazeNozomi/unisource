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
      isInspectable: inspectable,
      userAgent: initialUserAgent ?? '',
      useShouldOverrideUrlLoading: true,
      useShouldInterceptRequest: offlineAllowedHosts != null,
      useOnNavigationResponse: isIOS,
      contentBlockers: blockers,
    );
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

  /// Generates the `AT_DOCUMENT_START` injection script that exposes
  /// `window.<channelName>.postMessage(...)` forwarding to [bridgeName].
  static String channelScript({required String bridgeName, required String channelName}) =>
      '''
(function(){
  var bridge = ${jsonEncode(bridgeName)};
  var ch = ${jsonEncode(channelName)};
  var stringify = JSON.stringify;
  var origin = String(window.location && window.location.origin || '');
  Object.defineProperty(window, ch, {
    configurable: true,
    value: Object.freeze({
      postMessage: function(msg) {
        if (typeof msg !== 'string') return;
        if (window.flutter_inappwebview && window.flutter_inappwebview.callHandler) {
          window.flutter_inappwebview.callHandler(bridge, stringify({
            name: ch,
            message: msg,
            origin: origin
          }));
        }
      }
    })
  });
})();
''';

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
