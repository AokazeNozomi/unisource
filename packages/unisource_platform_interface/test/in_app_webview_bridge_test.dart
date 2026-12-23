@TestOn('vm')
library;

import 'dart:convert';

import 'package:checks/checks.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_overlay.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_scripts.dart';

void main() {
  testWidgets('SessionOverlayHost preserves WebView child identity across visibility toggles and fires onDismiss', (
    WidgetTester tester,
  ) async {
    final visible = ValueNotifier<bool>(false);
    addTearDown(visible.dispose);
    var dismissed = 0;
    const webViewKey = ValueKey<String>('webview-child');

    await tester.pumpWidget(
      MaterialApp(
        home: Stack(
          children: <Widget>[
            SessionOverlayHost(
              visible: visible,
              onDismiss: () => dismissed++,
              webView: const SizedBox(key: webViewKey),
            ),
          ],
        ),
      ),
    );

    final Element initialElement = tester.element(find.byKey(webViewKey));
    expect(find.text('Browser verification'), findsNothing);

    visible.value = true;
    await tester.pump();

    expect(find.text('Browser verification'), findsOneWidget);
    // The WebView subtree must stay mounted (same Element) so active page state is never reset.
    check(identical(tester.element(find.byKey(webViewKey)), initialElement)).isTrue();

    await tester.tap(find.text('Close'));
    await tester.pump();
    check(dismissed).equals(1);
  });

  test(
    'InAppWebViewScriptBridge dispatches valid channel messages and drops malformed/cross-origin payloads',
    () async {
      final channels = BrowserChannelRegistry();
      final received = <String>[];
      final logs = <String>[];

      await channels.setHandler(
        'cfBridge',
        received.add,
        rebuildStartScripts: () async {},
        installScript: (_) => '',
        runInCurrentDocument: (_) async {},
      );

      InAppWebViewScriptBridge.dispatchBridgeMessage(
        jsonEncode(<String, Object?>{
          'name': 'cfBridge',
          'message': 'token-ok',
          'origin': 'https://example.test',
        }),
        channels: channels,
        documentUrl: Uri.parse('https://example.test/challenge'),
        onLog: logs.add,
      );
      // Cross-origin frame message must be dropped.
      InAppWebViewScriptBridge.dispatchBridgeMessage(
        jsonEncode(<String, Object?>{
          'name': 'cfBridge',
          'message': 'evil-token',
          'origin': 'https://evil.test',
        }),
        channels: channels,
        documentUrl: Uri.parse('https://example.test/challenge'),
        onLog: logs.add,
      );
      // Missing origin must be dropped with an explicit unreadable-origin log.
      InAppWebViewScriptBridge.dispatchBridgeMessage(
        jsonEncode(<String, Object?>{
          'name': 'cfBridge',
          'message': 'no-origin-token',
        }),
        channels: channels,
        documentUrl: Uri.parse('https://example.test/challenge'),
        onLog: logs.add,
      );
      // Malformed JSON must be dropped without throwing or delivering.
      InAppWebViewScriptBridge.dispatchBridgeMessage(
        '{not-json',
        channels: channels,
        documentUrl: Uri.parse('https://example.test/challenge'),
        onLog: logs.add,
      );

      check(received).deepEquals(<String>['token-ok']);
      check(logs).deepEquals(<String>[
        'dropped a "cfBridge" message: frame origin https://evil.test, document https://example.test/challenge',
        'dropped a "cfBridge" message: unreadable document or frame origin',
      ]);
    },
  );

  test('InAppWebViewSettingsPolicy disables file/content access and channelScript drops non-strings', () {
    final InAppWebViewSettings settings = InAppWebViewSettingsPolicy.build(
      offlineAllowedHosts: const <String>{'127.0.0.1', 'localhost'},
      inspectable: false,
      initialUserAgent: 'CustomUA/1.0',
    );
    check(settings.allowFileAccess).equals(false);
    check(settings.allowContentAccess).equals(false);
    check(settings.useShouldOverrideUrlLoading).equals(true);
    check(settings.useShouldInterceptRequest).equals(true);
    check(settings.userAgent).equals('CustomUA/1.0');

    final String script = InAppWebViewScriptBridge.channelScript(bridgeName: 'bridge', channelName: 'cf');
    check(script).contains("if (typeof msg !== 'string') return;");
  });
}
