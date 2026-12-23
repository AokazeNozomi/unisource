import 'dart:io';

import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:path/path.dart' as p;
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';
import 'package:unisource_platform_interface/io.dart';
import 'package:unisource_platform_interface/io_host_helpers.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';
import 'package:unisource_runner/unisource_runner.dart';
import 'package:unisource_webview/unisource_webview.dart';

/// Starts the desktop (Windows, macOS, Linux) backend for [SourceRuntimeHost].
Future<SourceOutcome<SourceRuntimeHost>> startDesktopSourceRuntimeHost(
  SourceRuntimeHostConfig config,
) => withPreparedHostResources<SourceRuntimeHost>(config, (PreparedHostResources resources) async {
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
    dataRoot: Directory(p.join(resources.storageRoot.path, 'webview')),
    manifest: webviewManifest,
    offline: config.browserOffline,
    onLog: resources.log,
    startupTimeout: config.browserStartupTimeout,
    shutdownGrace: config.browserShutdownGrace,
    wipeRetry: config.browserWipeRetry,
  );
  final SourceFailure? browserUnavailable = browserErr == null ? null : RuntimeUnavailableFailure(browserErr);
  if (browserUnavailable != null) {
    resources.log('[unisource_webview] ${browserUnavailable.message}');
  }

  final TachiArtifactPolicy tachiPolicy = config.tachiPolicy ?? const TachiArtifactPolicy();
  final aidoku = SourceSuccess<SourceProvider>(AidokuSourceProvider(httpClient: config.aidokuSiteClient));
  final JsSourceProviders jsProviders = await createJsSourceProviders(
    config: config,
    storageRoot: resources.storageRoot,
    client: resources.client,
    browserPort: browser,
    log: resources.log,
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
        final stateDir = Directory(p.join(resources.storageRoot.path, 'tachi_state'))..createSync(recursive: true);
        final ({TachiRuntime runtime, ConversionRuntimeScope scope}) opened = location.openScope(
          cacheDirectory: Directory(p.join(resources.storageRoot.path, 'tachi_artifacts')),
          fetch: resources.tachiFetch,
          policy: tachiPolicy,
          stateDirectory: stateDir.path,
          replay: config.tachiReplay,
          onLog: resources.log,
          redactor: config.redactor,
          browserPort: browser,
          interactionTimeout: config.interactionTimeout,
          interactiveChallenges: config.allowInteraction,
        );
        return SourceSuccess<TachiRuntimeScope>(IoTachiRuntimeScope(runtime: opened.runtime, scope: opened.scope));
    }
  }

  return SourceSuccess<SourceRuntimeHost>(
    SourceRuntimeHost.create(
      onClose: () async {
        await browser?.dispose();
        resources.closeIfOwned();
      },
      openTachiScope: openTachiScope,
      paperbackProbe: () => null,
      mangayomiProbe: () => null,
      tachiProbe: () => locateTachi().failureOrNull,
      platform: SourceRuntimePlatform.desktop,
      config: config,
      client: resources.client,
      tachiFetch: resources.tachiFetch,
      tachiPolicy: tachiPolicy,
      aidoku: aidoku,
      paperback: jsProviders.paperback,
      mangayomi: jsProviders.mangayomi,
      paperbackLimits: jsProviders.limits,
      browserPort: browser,
      browserUnavailable: browserUnavailable,
      redactor: config.redactor,
    ),
  );
});
