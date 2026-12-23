import 'dart:io';

import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:path/path.dart' as p;
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';
import 'package:unisource_ios/src/aidoku_backend.dart';
import 'package:unisource_ios/src/ios_jvm_runtime.dart';
import 'package:unisource_ios/src/tachi_backend.dart';
import 'package:unisource_platform_interface/in_app_webview.dart';
import 'package:unisource_platform_interface/io.dart';
import 'package:unisource_platform_interface/io_host_helpers.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Starts the iOS backend for [SourceRuntimeHost].
Future<SourceOutcome<SourceRuntimeHost>> startIosSourceRuntimeHost(
  SourceRuntimeHostConfig config,
) => withPreparedHostResources<SourceRuntimeHost>(config, (PreparedHostResources resources) async {
  final gate = BackgroundGate();
  final SourceOutcome<IosAidokuBackend> aidokuBackend = IosAidokuBackend.register(
    AidokuSourceProvider(httpClient: config.aidokuSiteClient),
  );
  final InAppWebViewBrowserPort browser = await createMobileBrowserPort(config, log: resources.log);
  if (config.bindBrowserToAppLifecycle) {
    aidokuBackend.valueOrNull?.bindToAppLifecycle();
    browser.bindToAppLifecycle();
  }

  final SourceOutcome<SourceProvider> aidoku = switch (aidokuBackend) {
    SourceSuccess<IosAidokuBackend>(:final IosAidokuBackend value) => SourceSuccess<SourceProvider>(
      gate.provider(value.provider),
    ),
    SourceFailed<IosAidokuBackend>(:final SourceFailure failure) => SourceFailed<SourceProvider>(failure),
  };

  final JsSourceProviders jsProviders = await createJsSourceProviders(
    config: config,
    storageRoot: resources.storageRoot,
    client: resources.client,
    browserPort: browser,
    log: resources.log,
    gate: gate,
  );

  SourceOutcome<IosJvmRuntime> jvm;
  try {
    final bundle = BundledRuntime.prepare();
    final temp = Directory(p.join(resources.storageRoot.path, 'jvm-tmp'));
    await temp.create(recursive: true);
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
        final stateRoot = Directory(p.join(resources.storageRoot.path, 'tachi_state'))..createSync(recursive: true);
        final backend = IosTachiBackend(
          runtime: value,
          config: IosTachiConfig(
            limits: config.iosTachiSupervisorLimits,
            operationDeadline: config.iosTachiOperationDeadline,
            stateRoot: stateRoot,
            replay: config.tachiReplay,
            replayHang: config.tachiReplayHang,
          ),
        );
        TachiRuntime? tachiRuntime;
        final ConversionRuntimeScope scope = backend.scope(
          onLog: resources.log,
          redactor: config.redactor,
          browserPort: browser,
          gate: gate,
          resolveBrowserSource: (String? packageId, String sourceId) =>
              tachiRuntime?.browserIdentity(packageId, sourceId),
        );
        tachiRuntime = TachiRuntime.cached(
          worker: scope.worker,
          cache: ArtifactCache(Directory(p.join(resources.storageRoot.path, 'tachi_artifacts'))),
          fetch: resources.tachiFetch,
          policy: tachiPolicy,
          hostCompatibility: iosTachiHostCompatibility,
        );
        return SourceSuccess<TachiRuntimeScope>(IoTachiRuntimeScope(runtime: tachiRuntime, scope: scope));
    }
  }

  return SourceSuccess<SourceRuntimeHost>(
    SourceRuntimeHost.create(
      onClose: () async {
        aidokuBackend.valueOrNull?.dispose();
        await browser.dispose();
        resources.closeIfOwned();
      },
      openTachiScope: openTachiScope,
      paperbackProbe: () => null,
      mangayomiProbe: () => null,
      tachiProbe: () => jvm.failureOrNull,
      onSetBackgrounded: (bool backgrounded) {
        aidokuBackend.valueOrNull?.setBackgrounded(backgrounded);
        browser.setBackgrounded(backgrounded);
      },
      onBindToAppLifecycle: () {
        aidokuBackend.valueOrNull?.bindToAppLifecycle();
        browser.bindToAppLifecycle();
      },
      platform: SourceRuntimePlatform.ios,
      config: config,
      client: resources.client,
      tachiFetch: resources.tachiFetch,
      tachiPolicy: tachiPolicy,
      aidoku: aidoku,
      paperback: jsProviders.paperback,
      mangayomi: jsProviders.mangayomi,
      paperbackLimits: jsProviders.limits,
      browserPort: browser,
      browserUnavailable: null,
      redactor: config.redactor,
      backgroundGate: gate,
    ),
  );
});
