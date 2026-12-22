import 'dart:io';

import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:path/path.dart' as p;
import 'package:source_runtime/source_runtime.dart';
import 'package:source_runtime_flutter/src/browser/in_app_webview_browser_port.dart';
import 'package:source_runtime_flutter/src/host/source_runtime_host_io.dart';
import 'package:source_runtime_ios/source_runtime_ios.dart';
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';

/// Starts the iOS backend for [SourceRuntimeHost].
Future<SourceOutcome<SourceRuntimeHost>> startIosSourceRuntimeHost(
  SourceRuntimeHostConfig config,
  Directory storageRoot,
  http.Client client, {
  required bool ownsClient,
  required TachiFetch tachiFetch,
  required void Function(String) log,
}) async {
  final SourceOutcome<IosAidokuBackend> aidokuBackend = IosAidokuBackend.register(
    AidokuSourceProvider(httpClient: config.aidokuSiteClient),
  );
  final InAppWebViewBrowserConfig browserConfig =
      config.browserConfig ??
      InAppWebViewBrowserConfig(
        allowInteraction: config.allowInteraction,
        navigatorKey: config.navigatorKey,
        onLog: log,
      );
  final browser = InAppWebViewBrowserPort(config: browserConfig);
  if (config.bindBrowserToAppLifecycle) {
    aidokuBackend.valueOrNull?.bindToAppLifecycle();
    browser.bindToAppLifecycle();
  }

  final SourceOutcome<SourceProvider> aidoku = switch (aidokuBackend) {
    SourceSuccess<IosAidokuBackend>(:final IosAidokuBackend value) => SourceSuccess<SourceProvider>(value.provider),
    SourceFailed<IosAidokuBackend>(:final SourceFailure failure) => SourceFailed<SourceProvider>(failure),
  };

  final PaperbackRuntimeLimits limits = config.paperbackLimits ?? await PaperbackRuntimeLimits.forCurrentDevice();
  log('[paperback] limits $limits');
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

  SourceOutcome<IosJvmRuntime> jvm;
  try {
    final bundle = BundledRuntime.prepare();
    final temp = Directory(p.join(storageRoot.path, 'jvm-tmp'))..createSync(recursive: true);
    jvm = SourceSuccess<IosJvmRuntime>(
      await IosJvmRuntime.start(
        javaHome: bundle.javaHome,
        options: bundle.productionOptions(tempDirectory: temp.path),
      ),
    );
  } on Object catch (e) {
    jvm = SourceFailed<IosJvmRuntime>(
      RuntimeUnavailableFailure(config.redactor.redact('The embedded JVM did not start: $e')),
    );
  }

  final TachiArtifactPolicy tachiPolicy = config.tachiPolicy ?? const TachiArtifactPolicy();

  SourceOutcome<TachiRuntimeScope> openTachiScope() {
    switch (jvm) {
      case SourceFailed<IosJvmRuntime>(:final SourceFailure failure):
        return SourceFailed<TachiRuntimeScope>(failure);
      case SourceSuccess<IosJvmRuntime>(:final IosJvmRuntime value):
        final backend = IosTachiBackend(
          runtime: value,
          config: IosTachiConfig(
            limits: config.iosTachiSupervisorLimits,
            operationDeadline: config.iosTachiOperationDeadline,
            stateRoot: Directory(p.join(storageRoot.path, 'tachi_state'))..createSync(recursive: true),
            replay: config.tachiReplay,
            replayHang: config.tachiReplayHang,
          ),
        );
        TachiRuntime? tachiRuntime;
        final ConversionRuntimeScope scope = backend.scope(
          onLog: log,
          redactor: config.redactor,
          browserPort: browser,
          resolveBrowserSource: (String? packageId, String sourceId) =>
              tachiRuntime?.browserIdentity(packageId, sourceId),
        );
        tachiRuntime = TachiRuntime.cached(
          worker: scope.worker,
          cache: ArtifactCache(Directory(p.join(storageRoot.path, 'tachi_artifacts'))),
          fetch: tachiFetch,
          policy: tachiPolicy,
          hostCompatibility: iosTachiHostCompatibility,
        );
        return SourceSuccess<TachiRuntimeScope>(TachiRuntimeScope(runtime: tachiRuntime, scope: scope));
    }
  }

  return SourceSuccess<SourceRuntimeHost>(
    SourceRuntimeHost.create(
      () async {
        aidokuBackend.valueOrNull?.dispose();
        await browser.dispose();
        if (ownsClient) client.close();
      },
      openTachiScope,
      () => null,
      () => null,
      () => jvm.failureOrNull,
      platform: SourceRuntimePlatform.ios,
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
      iosAidoku: aidokuBackend.valueOrNull,
      iosJvm: jvm.valueOrNull,
    ),
  );
}
