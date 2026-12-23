import 'package:flutter/widgets.dart';

/// Configuration of mobile `InAppWebViewBrowserPort`.
@immutable
final class InAppWebViewBrowserConfig {
  const InAppWebViewBrowserConfig({
    this.allowInteraction = true,
    this.navigatorKey,
    this.offlineAllowedHosts,
    this.inspectable = false,
    this.onLog,
  });

  /// Whether `BrowserSession.showForInteraction` may present the WebView to
  /// the user. `false` for unattended runs.
  final bool allowInteraction;

  /// Root navigator key whose [Overlay] hosts visible interaction views.
  /// When `null` (or unmounted), sessions fall back to headless WebViews.
  final GlobalKey<NavigatorState>? navigatorKey;

  /// Replay/test mode: when non-null, only requests to these hosts are
  /// permitted; all other http(s) requests are blocked.
  final Set<String>? offlineAllowedHosts;

  /// Enables remote WebView inspection in debug builds.
  final bool inspectable;

  /// Diagnostic sink (redacted by the composition root).
  final void Function(String line)? onLog;
}
