import 'dart:io';

import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:desktop_webview/desktop_webview.dart';
import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:path/path.dart' as p;
import 'package:source_runtime/source_runtime.dart';
import 'package:source_runtime_flutter/src/host/source_runtime_host_io.dart';
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';

/// Starts the desktop (Windows, macOS, Linux) backend for [SourceRuntimeHost].
Future<SourceOutcome<SourceRuntimeHost>> startDesktopSourceRuntimeHost(
  SourceRuntimeHostConfig config,
  Directory storageRoot,
  http.Client client, {
  required bool ownsClient,
  required TachiFetch tachiFetch,
  required void Function(String) log,
}) async {
  final String? envRoot = Platform.environment[desktopDevelopmentRootVariable];
  final Directory? devRoot = config.developmentRootPath != null
      ? Directory(config.developmentRootPath!)
      : (envRoot != null && envRoot.isNotEmpty ? Directory(p.normalize(p.absolute(envRoot))) : null);

  final File? webviewManifest = locateWebViewHelperManifest(
    explicit: config.webviewManifestPath,
    developmentRoot: devRoot,
  );
  final (DesktopBrowserPort? browser, String? browserErr) = createDesktopBrowserPort(
    interactive: config.allowInteraction,
    dataRoot: Directory(p.join(storageRoot.path, 'webview')),
    manifest: webviewManifest,
    offline: config.browserOffline,
    onLog: log,
    startupTimeout: config.browserStartupTimeout,
    shutdownGrace: config.browserShutdownGrace,
    wipeRetry: config.browserWipeRetry,
  );
  final SourceFailure? browserUnavailable = browserErr == null ? null : RuntimeUnavailableFailure(browserErr);
  if (browserUnavailable != null) {
    log('[desktop_webview] ${browserUnavailable.message}');
  }

  final PaperbackRuntimeLimits limits = config.paperbackLimits ?? await PaperbackRuntimeLimits.forCurrentDevice();
  log('[paperback] limits $limits');
  final TachiArtifactPolicy tachiPolicy = config.tachiPolicy ?? const TachiArtifactPolicy();

  final aidoku = SourceSuccess<SourceProvider>(AidokuSourceProvider(httpClient: config.aidokuSiteClient));
  final paperback = SourceSuccess<SourceProvider>(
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
  );
  final mangayomi = SourceSuccess<SourceProvider>(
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
  );

  SourceOutcome<TachiWorkerLocation> locateTachi() {
    final String? manifestPath = config.tachiManifestPath ?? packagedTachiManifest();
    return TachiWorkerLocation.resolve(
      manifestPath: manifestPath,
      handshakeDeadline: config.tachiHandshakeDeadline,
      developmentRoot: devRoot,
    );
  }

  SourceOutcome<TachiRuntimeScope> openTachiScope() {
    switch (locateTachi()) {
      case SourceFailed<TachiWorkerLocation>(:final SourceFailure failure):
        return SourceFailed<TachiRuntimeScope>(failure);
      case SourceSuccess<TachiWorkerLocation>(value: final TachiWorkerLocation location):
        final stateDir = Directory(p.join(storageRoot.path, 'tachi_state'))..createSync(recursive: true);
        final ({TachiRuntime runtime, ConversionRuntimeScope scope}) opened = location.openScope(
          cacheDirectory: Directory(p.join(storageRoot.path, 'tachi_artifacts')),
          fetch: tachiFetch,
          policy: tachiPolicy,
          stateDirectory: stateDir.path,
          replay: config.tachiReplay,
          onLog: log,
          redactor: config.redactor,
          browserPort: browser,
          interactionTimeout: config.interactionTimeout,
          interactiveChallenges: config.allowInteraction,
        );
        return SourceSuccess<TachiRuntimeScope>(TachiRuntimeScope(runtime: opened.runtime, scope: opened.scope));
    }
  }

  return SourceSuccess<SourceRuntimeHost>(
    SourceRuntimeHost.create(
      () async {
        await browser?.dispose();
        if (ownsClient) client.close();
      },
      openTachiScope,
      () => null,
      () => null,
      () => locateTachi().failureOrNull,
      platform: SourceRuntimePlatform.desktop,
      config: config,
      client: client,
      tachiFetch: tachiFetch,
      tachiPolicy: tachiPolicy,
      aidoku: aidoku,
      paperback: paperback,
      mangayomi: mangayomi,
      paperbackLimits: limits,
      browserPort: browser,
      browserUnavailable: browserUnavailable,
      redactor: config.redactor,
    ),
  );
}
