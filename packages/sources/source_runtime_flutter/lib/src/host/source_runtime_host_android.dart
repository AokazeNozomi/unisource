import 'dart:io';

import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:path/path.dart' as p;
import 'package:source_runtime/source_runtime.dart';
import 'package:source_runtime_android/source_runtime_android.dart';
import 'package:source_runtime_flutter/src/browser/in_app_webview_browser_port.dart';
import 'package:source_runtime_flutter/src/host/source_runtime_host_io.dart';
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';

/// Starts the Android backend for [SourceRuntimeHost].
Future<SourceOutcome<SourceRuntimeHost>> startAndroidSourceRuntimeHost(
  SourceRuntimeHostConfig config,
  Directory storageRoot,
  http.Client client, {
  required bool ownsClient,
  required TachiFetch tachiFetch,
  required void Function(String) log,
}) async {
  final SourceOutcome<AndroidAidokuBackend> aidokuBackend = AndroidAidokuBackend.register(
    AidokuSourceProvider(httpClient: config.aidokuSiteClient),
  );
  final SourceFailure? paperbackNativeFailure = AndroidPaperbackBackend.checkNativeLibrary();
  final SourceFailure? mangayomiNativeFailure = checkQuickJsNativeLibrary(runtimeName: 'Mangayomi');

  final gate = BackgroundGate();
  final SourceOutcome<AndroidAppForeground> fg = AndroidAppForeground.start();
  final AndroidAppForeground? foreground = fg.valueOrNull;
  if (foreground == null) {
    log('[lifecycle] unavailable: ${fg.failureOrNull!.message}');
  } else {
    foreground.addListener(gate.setBackgrounded);
    gate.setBackgrounded(foreground.isBackgrounded);
  }

  final InAppWebViewBrowserConfig browserConfig =
      config.browserConfig ??
      InAppWebViewBrowserConfig(
        allowInteraction: config.allowInteraction,
        navigatorKey: config.navigatorKey,
        onLog: log,
      );
  final browser = InAppWebViewBrowserPort(config: browserConfig);
  if (config.wipeBrowserOnStart) {
    await browser.wipeAllSourceData();
  }
  if (foreground != null) {
    foreground.addListener(browser.setBackgrounded);
    browser.setBackgrounded(foreground.isBackgrounded);
  } else if (config.bindBrowserToAppLifecycle) {
    browser.bindToAppLifecycle();
  }

  final SourceOutcome<SourceProvider> aidoku = switch (aidokuBackend) {
    SourceSuccess<AndroidAidokuBackend>(:final AndroidAidokuBackend value) => SourceSuccess<SourceProvider>(
      gate.provider(value.provider),
    ),
    SourceFailed<AndroidAidokuBackend>(:final SourceFailure failure) => SourceFailed<SourceProvider>(failure),
  };

  final PaperbackRuntimeLimits limits = config.paperbackLimits ?? await PaperbackRuntimeLimits.forCurrentDevice();
  log('[paperback] limits $limits');
  final SourceOutcome<SourceProvider> paperback = paperbackNativeFailure != null
      ? SourceFailed<SourceProvider>(paperbackNativeFailure)
      : SourceSuccess<SourceProvider>(
          gate.provider(
            PaperbackSourceProvider(
              client: client,
              siteClient: config.paperbackSiteClient,
              cache: ArtifactCache(Directory(p.join(storageRoot.path, 'paperback_artifacts'))),
              trust: config.effectivePaperbackTrust,
              browserPort: browser,
              interactionTimeout: config.interactionTimeout,
              limits: limits,
              onLog: log,
            ),
          ),
        );

  final SourceOutcome<SourceProvider> mangayomi = mangayomiNativeFailure != null
      ? SourceFailed<SourceProvider>(mangayomiNativeFailure)
      : SourceSuccess<SourceProvider>(
          gate.provider(
            MangayomiSourceProvider(
              client: client,
              siteClient: config.mangayomiConfig.siteClient,
              cache: ArtifactCache(Directory(p.join(storageRoot.path, 'mangayomi_artifacts'))),
              trust: config.mangayomiConfig.effectiveTrust,
              browserPort: browser,
              interactionTimeout: config.interactionTimeout,
              limits: config.mangayomiConfig.limits ?? limits,
              extractors: config.mangayomiConfig.extractors,
              hlsProxyResolver: config.mangayomiConfig.hlsProxyResolver,
              onLog: log,
              onSecret: config.redactor.addSecret,
            ),
          ),
        );

  final TachiArtifactPolicy tachiPolicy = config.tachiPolicy ?? const TachiArtifactPolicy(all: TachiArtifactKind.apk);
  final tachiBackend = AndroidTachiBackend(
    arguments: config.androidTachiArguments,
    handshakeDeadline: config.tachiHandshakeDeadline ?? androidTachiHandshakeDeadline,
  );

  SourceOutcome<TachiRuntimeScope> openTachiScope() {
    final ConversionRuntimeScope scope = tachiBackend.scope(
      onLog: log,
      redactor: config.redactor,
      gate: gate,
    );
    final runtime = TachiRuntime.cached(
      worker: scope.worker,
      cache: ArtifactCache(Directory(p.join(storageRoot.path, 'tachi_artifacts'))),
      fetch: tachiFetch,
      policy: tachiPolicy,
    );
    return SourceSuccess<TachiRuntimeScope>(TachiRuntimeScope(runtime: runtime, scope: scope));
  }

  return SourceSuccess<SourceRuntimeHost>(
    SourceRuntimeHost.create(
      () async {
        await browser.dispose();
        foreground?.dispose();
        if (ownsClient) client.close();
      },
      openTachiScope,
      () => paperbackNativeFailure,
      () => mangayomiNativeFailure,
      () => null,
      platform: SourceRuntimePlatform.android,
      config: config,
      client: client,
      tachiFetch: tachiFetch,
      tachiPolicy: tachiPolicy,
      aidoku: aidoku,
      paperback: paperback,
      mangayomi: mangayomi,
      paperbackLimits: limits,
      browserPort: browser,
      mobileBrowserPort: browser,
      browserUnavailable: null,
      redactor: config.redactor,
      backgroundGate: gate,
      androidAppForeground: foreground,
      androidAidoku: aidokuBackend.valueOrNull,
      androidTachiBackend: tachiBackend,
    ),
  );
}
