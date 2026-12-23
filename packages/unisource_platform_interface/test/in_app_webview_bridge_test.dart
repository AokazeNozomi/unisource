@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_browser_port.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_overlay.dart';
import 'package:unisource_platform_interface/src/browser/in_app_webview_scripts.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';

SourceIdentity _source(String id) => SourceIdentity(
  ecosystem: 'test',
  packageId: 'test.pkg',
  sourceId: id,
  artifact: const ArtifactBinding(sha256: '00', kind: 'test', version: '1'),
);

final class _FakePlatformOps extends InAppWebViewPlatformOps {
  _FakePlatformOps({
    Set<WebViewFeature>? supportedFeatures,
    this.wipeDelay = Duration.zero,
    this.useRealOverlayTeardown = false,
    this.onStartSession,
    this.startSessionHandler,
  }) : supportedFeatures =
           supportedFeatures ??
           <WebViewFeature>{
             WebViewFeature.PROXY_OVERRIDE,
             WebViewFeature.SERVICE_WORKER_BASIC_USAGE,
             WebViewFeature.SERVICE_WORKER_SHOULD_INTERCEPT_REQUEST,
           };

  final Set<WebViewFeature> supportedFeatures;
  final Duration wipeDelay;
  final bool useRealOverlayTeardown;
  final Future<void> Function(InAppWebViewBrowserSession session)? onStartSession;
  final Future<BrowserOutcome<void>> Function(
    InAppWebViewBrowserSession session,
    CancellationToken? cancel,
  )?
  startSessionHandler;

  final List<String> events = <String>[];
  final List<ProxySettings> appliedProxies = <ProxySettings>[];
  final List<BrowserCookie> storedCookies = <BrowserCookie>[];
  ServiceWorkerClient? installedSwClient;
  bool failNextDeleteAllCookies = false;
  int clearProxyCount = 0;
  int wipeCount = 0;
  int inFlightWipes = 0;
  int maxConcurrentWipes = 0;
  int inFlightStorageOps = 0;
  int maxConcurrentStorageOps = 0;
  Completer<void>? deleteAllCookiesEntered;
  Completer<void>? deleteAllCookiesGate;
  Completer<void>? writeCookieEntered;
  Completer<void>? writeCookieGate;
  Completer<void>? readCookiesEntered;
  Completer<void>? readCookiesGate;
  Completer<void>? overlayTeardownEntered;
  Completer<void>? overlayTeardownGate;

  void _enterStorageOp() {
    inFlightStorageOps++;
    if (inFlightStorageOps > maxConcurrentStorageOps) {
      maxConcurrentStorageOps = inFlightStorageOps;
    }
  }

  void _exitStorageOp() {
    inFlightStorageOps--;
  }

  @override
  Future<void> deleteAllCookies() async {
    _enterStorageOp();
    inFlightWipes++;
    if (inFlightWipes > maxConcurrentWipes) maxConcurrentWipes = inFlightWipes;
    events.add('deleteAllCookies:start');
    try {
      final Completer<void>? entered = deleteAllCookiesEntered;
      if (entered != null && !entered.isCompleted) entered.complete();
      final Completer<void>? gate = deleteAllCookiesGate;
      if (gate != null) await gate.future;
      if (failNextDeleteAllCookies) {
        failNextDeleteAllCookies = false;
        throw StateError('simulated wipe failure');
      }
      wipeCount++;
      if (wipeDelay > Duration.zero) await Future<void>.delayed(wipeDelay);
      storedCookies.clear();
      events.add('deleteAllCookies:end');
    } finally {
      inFlightWipes--;
      _exitStorageOp();
    }
  }

  @override
  Future<List<BrowserCookie>> readCookies(Uri url) async {
    _enterStorageOp();
    events.add('readCookies:start');
    try {
      final Completer<void>? entered = readCookiesEntered;
      if (entered != null && !entered.isCompleted) entered.complete();
      final Completer<void>? gate = readCookiesGate;
      if (gate != null) await gate.future;
      events.add('readCookies:end');
      return List<BrowserCookie>.of(storedCookies);
    } finally {
      _exitStorageOp();
    }
  }

  @override
  Future<void> writeCookie(Uri url, BrowserCookie cookie) async {
    _enterStorageOp();
    events.add('writeCookie:start:${cookie.name}');
    try {
      final Completer<void>? entered = writeCookieEntered;
      if (entered != null && !entered.isCompleted) entered.complete();
      final Completer<void>? gate = writeCookieGate;
      if (gate != null) await gate.future;
      storedCookies.add(cookie);
      events.add('writeCookie:end:${cookie.name}');
    } finally {
      _exitStorageOp();
    }
  }

  @override
  Future<void> wipeWebStorage() async {
    _enterStorageOp();
    events.add('wipeWebStorage');
    _exitStorageOp();
  }

  @override
  Future<void> clearAllCache() async {
    _enterStorageOp();
    events.add('clearAllCache');
    _exitStorageOp();
  }

  @override
  Future<bool> isWebViewFeatureSupported(WebViewFeature feature) async => supportedFeatures.contains(feature);

  @override
  Future<void> setProxyOverride(ProxySettings settings) async {
    appliedProxies.add(settings);
    events.add('setProxyOverride');
  }

  @override
  Future<void> clearProxyOverride() async {
    clearProxyCount++;
    events.add('clearProxyOverride');
  }

  @override
  Future<void> setServiceWorkerClient(ServiceWorkerClient? client) async {
    installedSwClient = client;
    events.add(client == null ? 'clearServiceWorkerClient' : 'setServiceWorkerClient');
  }

  @override
  Future<BrowserOutcome<void>> startSession(
    InAppWebViewBrowserSession session,
    CancellationToken? cancel,
  ) async {
    events.add('startSession:${session.source.sourceId}');
    if (startSessionHandler != null) {
      return startSessionHandler!(session, cancel);
    }
    if (onStartSession != null) {
      await onStartSession!(session);
    }
    return const BrowserCompleted<void>(null);
  }

  @override
  Future<void> awaitOverlayTeardown() async {
    events.add('awaitOverlayTeardown:start');
    final Completer<void>? entered = overlayTeardownEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    final Completer<void>? gate = overlayTeardownGate;
    if (gate != null) await gate.future;
    if (useRealOverlayTeardown) {
      await super.awaitOverlayTeardown();
    }
    events.add('awaitOverlayTeardown:end');
  }
}

final class _FakeWebViewController implements InAppWebViewController {
  _FakeWebViewController(
    this.label,
    this.events, {
    this.throwOnStopLoading = false,
    this.hangOnLoadUrl = false,
  });

  final String label;
  final List<String> events;
  final bool throwOnStopLoading;
  final bool hangOnLoadUrl;

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required Function callback,
  }) {}

  @override
  Future<void> stopLoading() async {
    events.add('stopLoading:$label');
    if (throwOnStopLoading) {
      throw StateError('stopLoading failed');
    }
  }

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    WebUri? allowingReadAccessTo,
    // ignore: deprecated_member_use
    Uri? iosAllowingReadAccessTo,
  }) async {
    events.add('loadUrl:$label:${urlRequest.url}');
    if (hangOnLoadUrl) {
      await Completer<void>().future;
    }
  }

  @override
  Future<void> pause() async {
    events.add('pause:$label');
  }

  @override
  Future<void> pauseTimers() async {
    events.add('pauseTimers:$label');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _DisposeTracker extends StatefulWidget {
  const _DisposeTracker({required this.onDispose});

  final VoidCallback onDispose;

  @override
  State<_DisposeTracker> createState() => _DisposeTrackerState();
}

final class _DisposeTrackerState extends State<_DisposeTracker> {
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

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

  test('InAppWebViewSettingsPolicy disables file/content access and channelScript hardens bridge', () {
    final InAppWebViewSettings settings = InAppWebViewSettingsPolicy.build(
      offlineAllowedHosts: const <String>{'127.0.0.1', 'localhost'},
      inspectable: false,
      initialUserAgent: 'CustomUA/1.0',
    );
    check(settings.allowFileAccess).equals(false);
    check(settings.allowContentAccess).equals(false);
    check(settings.incognito).equals(false);
    check(settings.javaScriptHandlersForMainFrameOnly).equals(true);
    check(settings.javaScriptBridgeForMainFrameOnly).equals(true);
    check(settings.pluginScriptsForMainFrameOnly).equals(true);
    check(settings.useShouldOverrideUrlLoading).equals(true);
    check(settings.useShouldInterceptRequest).equals(true);
    check(settings.userAgent).equals('CustomUA/1.0');

    final UserScript userScript = InAppWebViewScriptBridge.channelUserScript(
      groupName: 'mbc-ch-cf',
      bridgeName: 'secret_bridge_name',
      channelName: 'cf',
    );
    check(userScript.forMainFrameOnly).equals(true);
    check(userScript.injectionTime).equals(UserScriptInjectionTime.AT_DOCUMENT_START);
    check(userScript.groupName).equals('mbc-ch-cf');

    final String script = userScript.source;
    check(script).contains('if (window !== window.top) return;');
    check(script).contains('fiaw.callHandler.bind(fiaw)');
    check(script).contains("if (typeof msg !== 'string') return;");
    // Envelope serialization must never call prototype-reachable JSON.stringify.
    check(script).not((Subject<String> it) => it.contains('JSON'));
    for (var c = 0; c < 0x20; c++) {
      final String hex = c.toRadixString(16).padLeft(4, '0');
      check(script).contains('\\\\u$hex');
    }
  });

  test('InAppWebViewSettingsPolicy disables incognito and restricts JS bridge to main frame on iOS and Android', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    for (final platform in const <TargetPlatform>[TargetPlatform.iOS, TargetPlatform.android]) {
      debugDefaultTargetPlatformOverride = platform;
      final InAppWebViewSettings settings = InAppWebViewSettingsPolicy.build(
        offlineAllowedHosts: null,
        inspectable: false,
      );
      check(settings.incognito).equals(false);
      check(settings.javaScriptHandlersForMainFrameOnly).equals(true);
      check(settings.javaScriptBridgeForMainFrameOnly).equals(true);
      check(settings.pluginScriptsForMainFrameOnly).equals(true);
    }
  });

  for (final platform in const <TargetPlatform>[TargetPlatform.android, TargetPlatform.iOS]) {
    test(
      '${platform.name} cross-source openSession closes prior source sessions and wipes storage under lock',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final ops = _FakePlatformOps(wipeDelay: const Duration(milliseconds: 20));
        final port = InAppWebViewBrowserPort(platformOps: ops);
        addTearDown(port.dispose);

        final BrowserOutcome<BrowserSession> firstOutcome = await port.openSession(
          BrowserSessionRequest(source: _source('source-a'), generation: 1),
        );
        check(firstOutcome).isA<BrowserCompleted<BrowserSession>>();
        final sessionA = firstOutcome.valueOrNull! as InAppWebViewBrowserSession;
        check(port.activeStorageSource).equals(_source('source-a'));
        check(sessionA.isClosed).isFalse();

        final BrowserOutcome<BrowserSession> secondOutcome = await port.openSession(
          BrowserSessionRequest(source: _source('source-b'), generation: 1),
        );
        check(secondOutcome).isA<BrowserCompleted<BrowserSession>>();
        final sessionB = secondOutcome.valueOrNull! as InAppWebViewBrowserSession;

        // Source A's session must be closed and shared storage wiped before Source B starts.
        check(sessionA.isClosed).isTrue();
        check(sessionB.isClosed).isFalse();
        check(port.activeStorageSource).equals(_source('source-b'));
        check(port.sessions).deepEquals(<InAppWebViewBrowserSession>{sessionB});

        final int startAIdx = ops.events.indexOf('startSession:source-a');
        final int wipeIdx = ops.events.indexOf('deleteAllCookies:end', startAIdx);
        final int startBIdx = ops.events.indexOf('startSession:source-b');
        check(startAIdx).isGreaterThan(-1);
        check(wipeIdx).isGreaterThan(startAIdx);
        check(startBIdx).isGreaterThan(wipeIdx);

        // Concurrent wipeAllSourceData and closeWithReason serialize on _storageLock without overlapping.
        await Future.wait(<Future<Object?>>[
          port.wipeAllSourceData(),
          sessionB.closeWithReason('done'),
        ]);
        check(ops.maxConcurrentWipes).equals(1);
        check(port.activeStorageSource).isNull();
      },
    );
  }

  test('Closing sibling session A1 while A2 is open preserves storage until A2 closes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final ops = _FakePlatformOps();
    final port = InAppWebViewBrowserPort(platformOps: ops);
    addTearDown(port.dispose);

    final BrowserOutcome<BrowserSession> outcomeA1 = await port.openSession(
      BrowserSessionRequest(source: _source('source-a'), generation: 1),
    );
    final BrowserOutcome<BrowserSession> outcomeA2 = await port.openSession(
      BrowserSessionRequest(source: _source('source-a'), generation: 1),
    );
    final sessionA1 = outcomeA1.valueOrNull! as InAppWebViewBrowserSession;
    final sessionA2 = outcomeA2.valueOrNull! as InAppWebViewBrowserSession;

    final Uri url = Uri.parse('https://example.test/');
    check(
      await sessionA2.setCookie(url, const BrowserCookie(name: 'sid', value: 'keep-me')),
    ).isA<BrowserCompleted<void>>();
    // Only the initial startup wipe ran on first openSession; opening sibling A2 did not wipe again.
    check(ops.wipeCount).equals(1);

    // Closing A1 while sibling A2 is still open must NOT wipe A2's storage.
    check(await sessionA1.close()).isA<BrowserCompleted<void>>();
    check(ops.wipeCount).equals(1);
    check(port.activeStorageSource).equals(_source('source-a'));
    check(port.sessions).deepEquals(<InAppWebViewBrowserSession>{sessionA2});
    final BrowserOutcome<List<BrowserCookie>> cookiesWhileA2Open = await sessionA2.getCookies(url);
    check(cookiesWhileA2Open)
        .isA<BrowserCompleted<List<BrowserCookie>>>()
        .has((BrowserCompleted<List<BrowserCookie>> o) => o.value.map((BrowserCookie c) => c.name).toList(), 'names')
        .deepEquals(<String>['sid']);

    // Closing the last session of Source A wipes storage and clears ownership.
    check(await sessionA2.close()).isA<BrowserCompleted<void>>();
    check(ops.wipeCount).equals(2);
    check(port.activeStorageSource).isNull();
    check(ops.storedCookies).isEmpty();
  });

  test('Closing session A after Source B takes ownership does not wipe Source B storage', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final ops = _FakePlatformOps();
    final port = InAppWebViewBrowserPort(platformOps: ops);
    addTearDown(port.dispose);

    final Uri url = Uri.parse('https://example.test/');
    final BrowserOutcome<BrowserSession> outcomeA = await port.openSession(
      BrowserSessionRequest(source: _source('source-a'), generation: 1),
    );
    final sessionA = outcomeA.valueOrNull! as InAppWebViewBrowserSession;

    // Hold _storageLock via an in-flight setCookie on session A so we can deterministically
    // queue openSession(sourceB) AHEAD of sessionA.close()'s wipeStorageOnSessionClose(sourceA).
    ops
      ..writeCookieEntered = Completer<void>()
      ..writeCookieGate = Completer<void>();
    final Future<BrowserOutcome<void>> setAFuture = sessionA.setCookie(
      url,
      const BrowserCookie(name: 'a_cookie', value: '1'),
    );
    await ops.writeCookieEntered!.future;

    // Queue Source B's openSession first on _storageLock.
    final Future<BrowserOutcome<BrowserSession>> openBFuture = port.openSession(
      BrowserSessionRequest(source: _source('source-b'), generation: 1),
    );
    await Future<void>.delayed(Duration.zero);

    // Begin closing session A while _storageLock is still held: session A removes itself
    // from _sessions and queues wipeStorageOnSessionClose(sourceA) BEHIND openSession(sourceB).
    final Future<BrowserOutcome<void>> closeAFuture = sessionA.close();
    await Future<void>.delayed(Duration.zero);

    // Release _storageLock: Source B takes ownership and wipes Source A's storage ONCE,
    // then session A's queued wipeStorageOnSessionClose(sourceA) runs and MUST NOT wipe Source B.
    ops.writeCookieGate!.complete();
    await setAFuture;
    final BrowserOutcome<BrowserSession> outcomeB = await openBFuture;
    check(outcomeB).isA<BrowserCompleted<BrowserSession>>();
    final sessionB = outcomeB.valueOrNull! as InAppWebViewBrowserSession;
    check(await closeAFuture).isA<BrowserCompleted<void>>();

    // Initial wipe for Source A + single switch wipe for Source B; queued close of A must NOT wipe Source B.
    check(ops.wipeCount).equals(2);
    check(port.activeStorageSource).equals(_source('source-b'));
    check(sessionB.isClosed).isFalse();

    // Source B can still store and read its own cookies undisturbed.
    ops
      ..writeCookieEntered = null
      ..writeCookieGate = null;
    check(
      await sessionB.setCookie(url, const BrowserCookie(name: 'b_token', value: 'secret-b')),
    ).isA<BrowserCompleted<void>>();
    final BrowserOutcome<List<BrowserCookie>> bCookies = await sessionB.getCookies(url);
    check(bCookies)
        .isA<BrowserCompleted<List<BrowserCookie>>>()
        .has((BrowserCompleted<List<BrowserCookie>> o) => o.value.map((BrowserCookie c) => c.name).toList(), 'names')
        .deepEquals(<String>['b_token']);
  });

  test('setCookie and getCookies serialize under _storageLock and reject after ownership moves', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final ops = _FakePlatformOps();
    final port = InAppWebViewBrowserPort(platformOps: ops);
    addTearDown(port.dispose);

    final Uri url = Uri.parse('https://example.test/');
    final BrowserOutcome<BrowserSession> outcomeA = await port.openSession(
      BrowserSessionRequest(source: _source('source-a'), generation: 1),
    );
    final sessionA = outcomeA.valueOrNull! as InAppWebViewBrowserSession;

    // 1. In-flight setCookie holds _storageLock so concurrent openSession(sourceB) cannot interleave.
    ops
      ..writeCookieEntered = Completer<void>()
      ..writeCookieGate = Completer<void>();
    final Future<BrowserOutcome<void>> setAFuture = sessionA.setCookie(
      url,
      const BrowserCookie(name: 'a_cookie', value: '1'),
    );
    await ops.writeCookieEntered!.future;

    final Future<BrowserOutcome<BrowserSession>> openBFuture = port.openSession(
      BrowserSessionRequest(source: _source('source-b'), generation: 1),
    );
    // Yield microtasks so openSession(sourceB) is queued behind _storageLock.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    // Only the initial wipe for Source A has happened so far.
    check(ops.wipeCount).equals(1);

    ops.writeCookieGate!.complete();
    check(await setAFuture).isA<BrowserCompleted<void>>();
    final BrowserOutcome<BrowserSession> outcomeB = await openBFuture;
    check(outcomeB).isA<BrowserCompleted<BrowserSession>>();
    final sessionB = outcomeB.valueOrNull! as InAppWebViewBrowserSession;

    final int writeEndIdx = ops.events.indexOf('writeCookie:end:a_cookie');
    final int wipeStartIdx = ops.events.indexOf('deleteAllCookies:start', writeEndIdx);
    check(writeEndIdx).isGreaterThan(-1);
    check(wipeStartIdx).isGreaterThan(writeEndIdx);
    check(ops.maxConcurrentStorageOps).equals(1);
    check(ops.storedCookies).isEmpty();

    // 2. In-flight getCookies also serializes with wipeAllSourceData under _storageLock.
    ops
      ..writeCookieEntered = null
      ..writeCookieGate = null
      ..readCookiesEntered = Completer<void>()
      ..readCookiesGate = Completer<void>();
    check(
      await sessionB.setCookie(url, const BrowserCookie(name: 'b_cookie', value: '2')),
    ).isA<BrowserCompleted<void>>();

    final Future<BrowserOutcome<List<BrowserCookie>>> getBFuture = sessionB.getCookies(url);
    await ops.readCookiesEntered!.future;

    final Future<BrowserOutcome<void>> wipeFuture = port.wipeAllSourceData();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    check(ops.storedCookies.length).equals(1);

    ops.readCookiesGate!.complete();
    final BrowserOutcome<List<BrowserCookie>> readResult = await getBFuture;
    check(readResult)
        .isA<BrowserCompleted<List<BrowserCookie>>>()
        .has((BrowserCompleted<List<BrowserCookie>> o) => o.value.map((BrowserCookie c) => c.name).toList(), 'names')
        .deepEquals(<String>['b_cookie']);
    check(await wipeFuture).isA<BrowserCompleted<void>>();
    check(ops.maxConcurrentStorageOps).equals(1);
    check(sessionB.isClosed).isTrue();

    // 3. Queued setCookie/getCookies behind openSession(sourceC) reject without touching platform cookies.
    ops
      ..readCookiesEntered = null
      ..readCookiesGate = null;
    final BrowserOutcome<BrowserSession> outcomeB2 = await port.openSession(
      BrowserSessionRequest(source: _source('source-b'), generation: 1),
    );
    check(outcomeB2).isA<BrowserCompleted<BrowserSession>>();
    final sessionB2 = outcomeB2.valueOrNull! as InAppWebViewBrowserSession;

    ops
      ..writeCookieEntered = Completer<void>()
      ..writeCookieGate = Completer<void>();
    final Future<BrowserOutcome<void>> holdLockWrite = sessionB2.setCookie(
      url,
      const BrowserCookie(name: 'hold_b', value: '1'),
    );
    await ops.writeCookieEntered!.future;

    // While _storageLock is held, sessionB2 is still open; queue openSession(sourceC) ahead of sessionB2's cookie ops.
    final Future<BrowserOutcome<BrowserSession>> openCFuture = port.openSession(
      BrowserSessionRequest(source: _source('source-c'), generation: 1),
    );
    await Future<void>.delayed(Duration.zero);
    check(sessionB2.isClosed).isFalse();
    final Future<BrowserOutcome<void>> staleSetB = sessionB2.setCookie(
      url,
      const BrowserCookie(name: 'leaked_b', value: 'nope'),
    );
    final Future<BrowserOutcome<List<BrowserCookie>>> staleGetB = sessionB2.getCookies(url);

    ops.writeCookieGate!.complete();
    check(await holdLockWrite).isA<BrowserCompleted<void>>();
    check(await openCFuture).isA<BrowserCompleted<BrowserSession>>();
    check(await staleSetB).isA<BrowserCancelled<void>>();
    check(await staleGetB).isA<BrowserCancelled<List<BrowserCookie>>>();
    check(ops.storedCookies).isEmpty();
    check(port.activeStorageSource).equals(_source('source-c'));

    // 4. Direct ownership guard rejects a non-owner source even if checkAlive returns null.
    var ranAction = false;
    final BrowserOutcome<String> rejected = await port.runWithOwnedStorage<String>(
      _source('source-b'),
      () async {
        ranAction = true;
        return 'should-not-run';
      },
    );
    check(rejected).isA<BrowserCancelled<String>>();
    check(ranAction).isFalse();
  });

  test(
    'InAppWebViewBrowserSession double-close and post-close dismiss never throw on disposed ValueNotifier',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final ops = _FakePlatformOps();
      final port = InAppWebViewBrowserPort(platformOps: ops);
      addTearDown(port.dispose);

      final BrowserOutcome<BrowserSession> outcome = await port.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      final session = outcome.valueOrNull! as InAppWebViewBrowserSession;

      check(await session.close()).isA<BrowserCompleted<void>>();
      check(await session.close()).isA<BrowserCompleted<void>>();
      // Must not throw FlutterError ("ValueNotifier was used after being disposed").
      await session.debugUserDismiss();
      session.dismissInteraction(const BrowserCancelled<void>('after-close'));
      session.cancelAllOperations('after-close');
    },
  );

  test('Android offline allowlist installs ProxyController + ServiceWorkerController and restores on close', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final ops = _FakePlatformOps();
    final port = InAppWebViewBrowserPort(
      config: const InAppWebViewBrowserConfig(
        offlineAllowedHosts: <String>{'127.0.0.1', 'localhost', '::1'},
      ),
      platformOps: ops,
    );
    addTearDown(port.dispose);

    final BrowserOutcome<BrowserSession> outcome = await port.openSession(
      BrowserSessionRequest(source: _source('offline-a'), generation: 1),
    );
    check(outcome).isA<BrowserCompleted<BrowserSession>>();
    final session = outcome.valueOrNull! as InAppWebViewBrowserSession;

    check(ops.appliedProxies.length).equals(1);
    final ProxySettings proxy = ops.appliedProxies.single;
    check(proxy.proxyRules.map((ProxyRule r) => r.url).toList()).deepEquals(<String>['http://127.0.0.1:1']);
    check(proxy.bypassRules).unorderedEquals(<String>['127.0.0.1', 'localhost', '[::1]']);
    check(proxy.removeImplicitRules).equals(true);
    check(proxy.bypassSimpleHostnames).equals(false);

    // ServiceWorkerClient blocks disallowed hosts and allows allowlisted hosts.
    check(ops.installedSwClient).isNotNull();
    final WebResourceResponse? blocked = await ops.installedSwClient!.shouldInterceptRequest!(
      WebResourceRequest(url: WebUri('https://evil.example/sw.js')),
    );
    check(blocked).isNotNull();
    check(blocked!.statusCode).equals(403);
    final WebResourceResponse? allowed = await ops.installedSwClient!.shouldInterceptRequest!(
      WebResourceRequest(url: WebUri('http://127.0.0.1:8080/sw.js')),
    );
    check(allowed).isNull();

    // Closing the last offline session restores proxy override and clears ServiceWorkerClient.
    check(await session.close()).isA<BrowserCompleted<void>>();
    check(ops.clearProxyCount).equals(1);
    check(ops.installedSwClient).isNull();
  });

  test('Android offline allowlist fails closed when PROXY_OVERRIDE is unsupported', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final ops = _FakePlatformOps(supportedFeatures: const <WebViewFeature>{});
    final port = InAppWebViewBrowserPort(
      config: const InAppWebViewBrowserConfig(
        offlineAllowedHosts: <String>{'127.0.0.1'},
      ),
      platformOps: ops,
    );
    addTearDown(port.dispose);

    final BrowserOutcome<BrowserSession> outcome = await port.openSession(
      BrowserSessionRequest(source: _source('offline-unsupported'), generation: 1),
    );
    check(outcome)
        .isA<BrowserCapabilityUnavailable<BrowserSession>>()
        .has((BrowserCapabilityUnavailable<BrowserSession> o) => o.reason, 'reason')
        .contains('PROXY_OVERRIDE');
    check(port.sessions).isEmpty();
  });

  test('offlineHardeningScript guards WebSocket, EventSource, and navigator.serviceWorker', () {
    final UserScript script = InAppWebViewScriptBridge.offlineHardeningUserScript(
      const <String>{'127.0.0.1', 'localhost'},
    );
    check(script.injectionTime).equals(UserScriptInjectionTime.AT_DOCUMENT_START);
    check(script.forMainFrameOnly).equals(false);
    check(script.source).contains('WebSocket blocked by offline allowlist');
    check(script.source).contains('EventSource blocked by offline allowlist');
    check(script.source).contains('ServiceWorker blocked by offline allowlist');
    check(script.source).contains('serviceWorker');
  });

  test('BrowserHostOptions and SourceRuntimeHostConfig default wipeOnStart to true', () {
    const defaultOptions = BrowserHostOptions();
    check(defaultOptions.wipeOnStart).isTrue();

    final defaultConfig = SourceRuntimeHostConfig();
    check(defaultConfig.wipeBrowserOnStart).isTrue();
    check(defaultConfig.browser.wipeOnStart).isTrue();

    final optOutConfig = SourceRuntimeHostConfig(wipeBrowserOnStart: false);
    check(optOutConfig.wipeBrowserOnStart).isFalse();
    check(optOutConfig.browser.wipeOnStart).isFalse();
  });

  test(
    'InAppWebViewBrowserPort wipes stale persistent storage on first openSession and tracks initial wipe state',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      // 1. Fresh port without wipeAllSourceData() wipes before registering the first session.
      final ops1 = _FakePlatformOps()..storedCookies.add(const BrowserCookie(name: 'stale_crash_cookie', value: 'old'));
      final port1 = InAppWebViewBrowserPort(platformOps: ops1);
      addTearDown(port1.dispose);

      final BrowserOutcome<BrowserSession> first = await port1.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      check(first).isA<BrowserCompleted<BrowserSession>>();
      check(ops1.wipeCount).equals(1);
      check(ops1.storedCookies).isEmpty();
      final int initialWipeEnd = ops1.events.indexOf('deleteAllCookies:end');
      final int firstStart = ops1.events.indexOf('startSession:source-a');
      check(initialWipeEnd).isGreaterThan(-1);
      check(firstStart).isGreaterThan(initialWipeEnd);

      // A second session for the same source does not wipe again.
      final BrowserOutcome<BrowserSession> second = await port1.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      check(second).isA<BrowserCompleted<BrowserSession>>();
      check(ops1.wipeCount).equals(1);

      // 2. Explicit wipeAllSourceData() before first openSession marks initial storage clean.
      final ops2 = _FakePlatformOps();
      final port2 = InAppWebViewBrowserPort(platformOps: ops2);
      addTearDown(port2.dispose);

      check(await port2.wipeAllSourceData()).isA<BrowserCompleted<void>>();
      check(ops2.wipeCount).equals(1);

      final BrowserOutcome<BrowserSession> afterStartupWipe = await port2.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      check(afterStartupWipe).isA<BrowserCompleted<BrowserSession>>();
      check(ops2.wipeCount).equals(1);

      // 3. A failed initial wipe leaves storage uncleaned so the next openSession retries.
      final ops3 = _FakePlatformOps()..failNextDeleteAllCookies = true;
      final port3 = InAppWebViewBrowserPort(platformOps: ops3);
      addTearDown(port3.dispose);

      final BrowserOutcome<BrowserSession> failed = await port3.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      check(failed).isA<BrowserCapabilityUnavailable<BrowserSession>>();
      check(ops3.wipeCount).equals(0);
      check(port3.activeStorageSource).isNull();

      final BrowserOutcome<BrowserSession> retried = await port3.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      check(retried).isA<BrowserCompleted<BrowserSession>>();
      check(ops3.wipeCount).equals(1);
    },
  );

  for (final platform in const <TargetPlatform>[TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      '${platform.name} overlay session quiesces WebView and awaits overlay teardown before storage wipe',
      (WidgetTester tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const SizedBox.shrink(),
          ),
        );

        late final _FakePlatformOps ops;
        ops = _FakePlatformOps(
          useRealOverlayTeardown: true,
          onStartSession: (InAppWebViewBrowserSession session) async {
            final String label = session.source.sourceId;
            final entry = OverlayEntry(
              builder: (BuildContext context) => _DisposeTracker(
                onDispose: () => ops.events.add('overlay:disposed:$label'),
              ),
            );
            navKey.currentState!.overlay!.insert(entry);
            session.debugAttachWebView(
              controller: _FakeWebViewController(label, ops.events),
              overlayEntry: entry,
            );
          },
        );
        final port = InAppWebViewBrowserPort(
          config: InAppWebViewBrowserConfig(navigatorKey: navKey),
          platformOps: ops,
        );
        addTearDown(() async {
          final Future<void> disposing = port.dispose();
          await tester.pump();
          await disposing;
        });

        // Open Source A and pump so its overlay subtree mounts.
        final BrowserOutcome<BrowserSession> outcomeA = await port.openSession(
          BrowserSessionRequest(source: _source('source-a'), generation: 1),
        );
        check(outcomeA).isA<BrowserCompleted<BrowserSession>>();
        await tester.pump();
        check(ops.wipeCount).equals(1);

        // 1. Cross-source switch: openSession(source-b) must quiesce Source A and wait for
        // Source A's overlay widget to unmount BEFORE wiping shared storage.
        final int beforeSwitchLen = ops.events.length;
        ops.overlayTeardownEntered = Completer<void>();
        final Future<BrowserOutcome<BrowserSession>> openBFuture = port.openSession(
          BrowserSessionRequest(source: _source('source-b'), generation: 1),
        );
        await ops.overlayTeardownEntered!.future;

        // While awaiting the frame pump, Source A is quiesced but not yet wiped.
        check(ops.wipeCount).equals(1);
        check(ops.events.sublist(beforeSwitchLen)).not(
          (Subject<List<String>> it) => it.contains('deleteAllCookies:start'),
        );

        // Pumping the frame disposes Source A's overlay widget and unblocks the storage wipe.
        await tester.pump();
        final BrowserOutcome<BrowserSession> outcomeB = await openBFuture;
        check(outcomeB).isA<BrowserCompleted<BrowserSession>>();
        final sessionB = outcomeB.valueOrNull! as InAppWebViewBrowserSession;
        await tester.pump();
        check(ops.wipeCount).equals(2);

        final List<String> switchEvents = ops.events.sublist(beforeSwitchLen);
        final int stopA = switchEvents.indexOf('stopLoading:source-a');
        final int blankA = switchEvents.indexOf('loadUrl:source-a:about:blank');
        final int disposedA = switchEvents.indexOf('overlay:disposed:source-a');
        final int teardownEndA = switchEvents.indexOf('awaitOverlayTeardown:end');
        final int wipeStartA = switchEvents.indexOf('deleteAllCookies:start');
        final int startB = switchEvents.indexOf('startSession:source-b');

        check(stopA).isGreaterThan(-1);
        check(blankA).isGreaterThan(stopA);
        if (platform == TargetPlatform.android) {
          final int pauseA = switchEvents.indexOf('pause:source-a');
          check(pauseA).isGreaterThan(blankA);
          check(disposedA).isGreaterThan(pauseA);
        } else {
          check(disposedA).isGreaterThan(blankA);
        }
        check(teardownEndA).isGreaterThan(disposedA);
        check(wipeStartA).isGreaterThan(teardownEndA);
        check(startB).isGreaterThan(wipeStartA);
        // Never call pauseTimers() (process-global on Android; alert()-based on iOS).
        check(switchEvents).not((Subject<List<String>> it) => it.contains('pauseTimers:source-a'));

        // 2. Direct close: sessionB.close() must also quiesce and await overlay teardown
        // before _wipeStorageOnSessionClose runs.
        final int beforeCloseLen = ops.events.length;
        ops.overlayTeardownEntered = Completer<void>();
        final Future<BrowserOutcome<void>> closeBFuture = sessionB.close();
        await ops.overlayTeardownEntered!.future;

        check(ops.wipeCount).equals(2);
        check(ops.events.sublist(beforeCloseLen)).not(
          (Subject<List<String>> it) => it.contains('deleteAllCookies:start'),
        );

        await tester.pump();
        check(await closeBFuture).isA<BrowserCompleted<void>>();
        check(ops.wipeCount).equals(3);

        final List<String> closeEvents = ops.events.sublist(beforeCloseLen);
        final int stopB = closeEvents.indexOf('stopLoading:source-b');
        final int blankB = closeEvents.indexOf('loadUrl:source-b:about:blank');
        final int disposedB = closeEvents.indexOf('overlay:disposed:source-b');
        final int teardownEndB = closeEvents.indexOf('awaitOverlayTeardown:end');
        final int wipeStartB = closeEvents.indexOf('deleteAllCookies:start');

        check(stopB).isGreaterThan(-1);
        check(blankB).isGreaterThan(stopB);
        if (platform == TargetPlatform.android) {
          final int pauseB = closeEvents.indexOf('pause:source-b');
          check(pauseB).isGreaterThan(blankB);
          check(disposedB).isGreaterThan(pauseB);
        } else {
          check(disposedB).isGreaterThan(blankB);
        }
        check(teardownEndB).isGreaterThan(disposedB);
        check(wipeStartB).isGreaterThan(teardownEndB);
      },
    );
  }

  test('closeWithReason bounds unresponsive WebView quiesce calls and still wipes storage', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    late final _FakePlatformOps ops;
    ops = _FakePlatformOps(
      onStartSession: (InAppWebViewBrowserSession session) async {
        session.debugAttachWebView(
          controller: _FakeWebViewController(
            session.source.sourceId,
            ops.events,
            throwOnStopLoading: true,
            hangOnLoadUrl: true,
          ),
        );
      },
    );
    final port = InAppWebViewBrowserPort(platformOps: ops);
    addTearDown(port.dispose);

    final BrowserOutcome<BrowserSession> outcome = await port.openSession(
      BrowserSessionRequest(source: _source('hung-source'), generation: 1),
    );
    check(outcome).isA<BrowserCompleted<BrowserSession>>();
    final session = outcome.valueOrNull! as InAppWebViewBrowserSession;

    // Even with stopLoading throwing and loadUrl hanging, close completes via timeout and wipes storage.
    check(await session.close()).isA<BrowserCompleted<void>>();
    check(ops.wipeCount).equals(2);
    check(port.sessions).isEmpty();
    check(port.activeStorageSource).isNull();
  });

  for (final platform in const <TargetPlatform>[TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets(
      '${platform.name} wipeAllSourceData closes and quiesces active Source A sessions before wiping',
      (WidgetTester tester) async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);

        final navKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navKey,
            home: const SizedBox.shrink(),
          ),
        );

        late final _FakePlatformOps ops;
        ops = _FakePlatformOps(
          useRealOverlayTeardown: true,
          onStartSession: (InAppWebViewBrowserSession session) async {
            final String label = session.source.sourceId;
            final entry = OverlayEntry(
              builder: (BuildContext context) => _DisposeTracker(
                onDispose: () => ops.events.add('overlay:disposed:$label'),
              ),
            );
            navKey.currentState!.overlay!.insert(entry);
            session.debugAttachWebView(
              controller: _FakeWebViewController(label, ops.events),
              overlayEntry: entry,
            );
          },
        );
        final port = InAppWebViewBrowserPort(
          config: InAppWebViewBrowserConfig(navigatorKey: navKey),
          platformOps: ops,
        );
        addTearDown(() async {
          final Future<void> disposing = port.dispose();
          await tester.pump();
          await disposing;
        });

        final Uri url = Uri.parse('https://example.test/');
        final BrowserOutcome<BrowserSession> outcomeA = await port.openSession(
          BrowserSessionRequest(source: _source('source-a'), generation: 1),
        );
        check(outcomeA).isA<BrowserCompleted<BrowserSession>>();
        final sessionA = outcomeA.valueOrNull! as InAppWebViewBrowserSession;
        await tester.pump();
        check(
          await sessionA.setCookie(url, const BrowserCookie(name: 'a_secret', value: '1')),
        ).isA<BrowserCompleted<void>>();
        check(ops.wipeCount).equals(1);

        // wipeAllSourceData must quiesce and unmount Source A before wiping shared storage.
        final int beforeWipeLen = ops.events.length;
        ops.overlayTeardownEntered = Completer<void>();
        final Future<BrowserOutcome<void>> wipeFuture = port.wipeAllSourceData();
        await ops.overlayTeardownEntered!.future;

        check(ops.wipeCount).equals(1);
        check(ops.events.sublist(beforeWipeLen)).not(
          (Subject<List<String>> it) => it.contains('deleteAllCookies:start'),
        );

        await tester.pump();
        check(await wipeFuture).isA<BrowserCompleted<void>>();
        check(sessionA.isClosed).isTrue();
        check(port.sessions).isEmpty();
        check(port.activeStorageSource).isNull();
        check(ops.wipeCount).equals(2);
        check(ops.storedCookies).isEmpty();

        final List<String> wipeEvents = ops.events.sublist(beforeWipeLen);
        final int stopA = wipeEvents.indexOf('stopLoading:source-a');
        final int blankA = wipeEvents.indexOf('loadUrl:source-a:about:blank');
        final int disposedA = wipeEvents.indexOf('overlay:disposed:source-a');
        final int teardownEndA = wipeEvents.indexOf('awaitOverlayTeardown:end');
        final int wipeStart = wipeEvents.indexOf('deleteAllCookies:start');

        check(stopA).isGreaterThan(-1);
        check(blankA).isGreaterThan(stopA);
        if (platform == TargetPlatform.android) {
          final int pauseA = wipeEvents.indexOf('pause:source-a');
          check(pauseA).isGreaterThan(blankA);
          check(disposedA).isGreaterThan(pauseA);
        } else {
          check(disposedA).isGreaterThan(blankA);
        }
        check(teardownEndA).isGreaterThan(disposedA);
        check(wipeStart).isGreaterThan(teardownEndA);

        // Post-wipe attempts by Source A are rejected and cannot leak cookies to Source B.
        check(
          await sessionA.setCookie(url, const BrowserCookie(name: 'post_wipe_leak', value: 'bad')),
        ).isA<BrowserCancelled<void>>();
        check(ops.storedCookies).isEmpty();

        ops.overlayTeardownEntered = null;
        final BrowserOutcome<BrowserSession> outcomeB = await port.openSession(
          BrowserSessionRequest(source: _source('source-b'), generation: 1),
        );
        check(outcomeB).isA<BrowserCompleted<BrowserSession>>();
        final sessionB = outcomeB.valueOrNull! as InAppWebViewBrowserSession;
        await tester.pump();
        final BrowserOutcome<List<BrowserCookie>> cookiesB = await sessionB.getCookies(url);
        check(cookiesB)
            .isA<BrowserCompleted<List<BrowserCookie>>>()
            .has((BrowserCompleted<List<BrowserCookie>> o) => o.value, 'cookies')
            .isEmpty();
      },
    );
  }

  testWidgets(
    'Failed or cancelled openSession keeps session in _sessions until teardown completes so concurrent openSession(sourceB) awaits teardown before wiping',
    (WidgetTester tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final navKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: navKey,
          home: const SizedBox.shrink(),
        ),
      );

      late final _FakePlatformOps ops;
      ops = _FakePlatformOps(
        useRealOverlayTeardown: true,
        startSessionHandler: (InAppWebViewBrowserSession session, CancellationToken? cancel) async {
          final String label = session.source.sourceId;
          final entry = OverlayEntry(
            builder: (BuildContext context) => _DisposeTracker(
              onDispose: () => ops.events.add('overlay:disposed:$label'),
            ),
          );
          navKey.currentState!.overlay!.insert(entry);
          session.debugAttachWebView(
            controller: _FakeWebViewController(label, ops.events),
            overlayEntry: entry,
          );
          if (label == 'source-a') {
            return const BrowserCancelled<void>('startup cancelled');
          }
          return const BrowserCompleted<void>(null);
        },
      );
      final port = InAppWebViewBrowserPort(
        config: InAppWebViewBrowserConfig(navigatorKey: navKey),
        platformOps: ops,
      );
      addTearDown(() async {
        final Future<void> disposing = port.dispose();
        await tester.pump();
        await disposing;
      });

      ops
        ..overlayTeardownEntered = Completer<void>()
        ..overlayTeardownGate = Completer<void>();

      final Future<BrowserOutcome<BrowserSession>> openAFuture = port.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      await ops.overlayTeardownEntered!.future;

      // Source A failed startup and is mid-teardown; it MUST still be tracked in port.sessions.
      check(port.sessions.length).equals(1);
      check(port.sessions.single.source).equals(_source('source-a'));
      check(ops.wipeCount).equals(1);

      final int beforeOpenBLen = ops.events.length;
      final Future<BrowserOutcome<BrowserSession>> openBFuture = port.openSession(
        BrowserSessionRequest(source: _source('source-b'), generation: 1),
      );
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));

      // Concurrent openSession(source-b) must await Source A's teardown BEFORE wiping shared storage.
      check(ops.wipeCount).equals(1);
      check(ops.events.sublist(beforeOpenBLen)).not(
        (Subject<List<String>> it) => it.contains('deleteAllCookies:start'),
      );

      ops.overlayTeardownGate!.complete();
      await tester.pump();

      final BrowserOutcome<BrowserSession> outcomeA = await openAFuture;
      final BrowserOutcome<BrowserSession> outcomeB = await openBFuture;
      ops
        ..overlayTeardownEntered = null
        ..overlayTeardownGate = null;
      check(outcomeA).isA<BrowserCancelled<BrowserSession>>();
      check(outcomeB).isA<BrowserCompleted<BrowserSession>>();
      await tester.pump();

      check(port.activeStorageSource).equals(_source('source-b'));
      check(port.sessions.length).equals(1);
      check(port.sessions.single.source).equals(_source('source-b'));
      // Initial wipe for Source A + single switch wipe for Source B.
      check(ops.wipeCount).equals(2);

      final List<String> eventsAfterStartA = ops.events.sublist(ops.events.indexOf('startSession:source-a'));
      final int teardownEndA = eventsAfterStartA.indexOf('awaitOverlayTeardown:end');
      final int wipeStartB = eventsAfterStartA.indexOf('deleteAllCookies:start');
      final int startB = eventsAfterStartA.indexOf('startSession:source-b');
      check(teardownEndA).isGreaterThan(-1);
      check(wipeStartB).isGreaterThan(teardownEndA);
      check(startB).isGreaterThan(wipeStartB);
    },
  );

  test(
    'Concurrent close() calls await storage wipe, propagate wipe failure to all callers, and allow retry',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final ops = _FakePlatformOps();
      final port = InAppWebViewBrowserPort(platformOps: ops);
      addTearDown(port.dispose);

      // 1. Concurrent close() calls both wait for the shared wipe to complete on success.
      final BrowserOutcome<BrowserSession> outcomeA = await port.openSession(
        BrowserSessionRequest(source: _source('source-a'), generation: 1),
      );
      check(outcomeA).isA<BrowserCompleted<BrowserSession>>();
      final sessionA = outcomeA.valueOrNull! as InAppWebViewBrowserSession;
      check(ops.wipeCount).equals(1);

      ops
        ..deleteAllCookiesEntered = Completer<void>()
        ..deleteAllCookiesGate = Completer<void>();

      var closeA1Done = false;
      var closeA2Done = false;
      final Future<BrowserOutcome<void>> closeA1 = sessionA.close().whenComplete(() => closeA1Done = true);
      final Future<BrowserOutcome<void>> closeA2 = sessionA.close().whenComplete(() => closeA2Done = true);

      await ops.deleteAllCookiesEntered!.future;
      var closeA3Done = false;
      final Future<BrowserOutcome<void>> closeA3 = sessionA.close().whenComplete(() => closeA3Done = true);

      await Future<void>.delayed(const Duration(milliseconds: 10));
      check(closeA1Done).isFalse();
      check(closeA2Done).isFalse();
      check(closeA3Done).isFalse();

      ops.deleteAllCookiesGate!.complete();
      check(await closeA1).isA<BrowserCompleted<void>>();
      check(await closeA2).isA<BrowserCompleted<void>>();
      check(await closeA3).isA<BrowserCompleted<void>>();
      check(ops.wipeCount).equals(2);
      check(port.activeStorageSource).isNull();

      // 2. If the storage wipe fails, all concurrent close() callers receive BrowserCapabilityUnavailable
      //    and a subsequent retry re-attempts the wipe.
      ops
        ..deleteAllCookiesEntered = null
        ..deleteAllCookiesGate = null;
      final BrowserOutcome<BrowserSession> outcomeB = await port.openSession(
        BrowserSessionRequest(source: _source('source-b'), generation: 1),
      );
      check(outcomeB).isA<BrowserCompleted<BrowserSession>>();
      final sessionB = outcomeB.valueOrNull! as InAppWebViewBrowserSession;
      check(ops.wipeCount).equals(2);

      ops
        ..deleteAllCookiesEntered = Completer<void>()
        ..deleteAllCookiesGate = Completer<void>()
        ..failNextDeleteAllCookies = true;

      var failClose1Done = false;
      var failClose2Done = false;
      final Future<BrowserOutcome<void>> failClose1 = sessionB.close().whenComplete(() => failClose1Done = true);
      final Future<BrowserOutcome<void>> failClose2 = sessionB.close().whenComplete(() => failClose2Done = true);

      await ops.deleteAllCookiesEntered!.future;
      var failClose3Done = false;
      final Future<BrowserOutcome<void>> failClose3 = sessionB.close().whenComplete(() => failClose3Done = true);

      await Future<void>.delayed(const Duration(milliseconds: 10));
      check(failClose1Done).isFalse();
      check(failClose2Done).isFalse();
      check(failClose3Done).isFalse();

      ops.deleteAllCookiesGate!.complete();
      for (final call in <Future<BrowserOutcome<void>>>[
        failClose1,
        failClose2,
        failClose3,
      ]) {
        check(await call)
            .isA<BrowserCapabilityUnavailable<void>>()
            .has((BrowserCapabilityUnavailable<void> o) => o.reason, 'reason')
            .contains('Storage deletion not confirmed');
      }
      // Wipe failed, so wipeCount did not advance and storage ownership remains uncleared.
      check(ops.wipeCount).equals(2);
      check(port.activeStorageSource).equals(_source('source-b'));

      // Subsequent retry re-attempts the wipe and succeeds.
      ops
        ..deleteAllCookiesEntered = null
        ..deleteAllCookiesGate = null;
      check(await sessionB.close()).isA<BrowserCompleted<void>>();
      check(ops.wipeCount).equals(3);
      check(port.activeStorageSource).isNull();

      // After a successful wipe, a further close() returns the cached completion without wiping again.
      check(await sessionB.close()).isA<BrowserCompleted<void>>();
      check(ops.wipeCount).equals(3);
    },
  );
}
