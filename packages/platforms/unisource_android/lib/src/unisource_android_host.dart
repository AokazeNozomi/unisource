import 'dart:io';

import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:path/path.dart' as p;
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';
import 'package:unisource_android/src/aidoku_backend.dart';
import 'package:unisource_android/src/app_foreground.dart';
import 'package:unisource_android/src/paperback_backend.dart';
import 'package:unisource_android/src/quickjs_native_library.dart';
import 'package:unisource_android/src/tachi_backend.dart';
import 'package:unisource_platform_interface/in_app_webview.dart';
import 'package:unisource_platform_interface/io.dart';
import 'package:unisource_platform_interface/io_host_helpers.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Starts the Android backend for [SourceRuntimeHost].
Future<SourceOutcome<SourceRuntimeHost>> startAndroidSourceRuntimeHost(
  SourceRuntimeHostConfig config,
) => withPreparedHostResources<SourceRuntimeHost>(config, (PreparedHostResources resources) async {
  final SourceOutcome<AndroidAidokuBackend> aidokuBackend = AndroidAidokuBackend.register(
    AidokuSourceProvider(httpClient: config.aidokuSiteClient),
  );
  final SourceFailure? paperbackNativeFailure = AndroidPaperbackBackend.checkNativeLibrary();
  final SourceFailure? mangayomiNativeFailure = checkQuickJsNativeLibrary(runtimeName: 'Mangayomi');

  final gate = BackgroundGate();
  final SourceOutcome<AndroidAppForeground> foregroundOutcome = AndroidAppForeground.start();
  final AndroidAppForeground? foreground = foregroundOutcome.valueOrNull;
  if (foreground == null) {
    resources.log('[lifecycle] unavailable: ${foregroundOutcome.failureOrNull!.message}');
  } else {
    foreground.addListener(gate.setBackgrounded);
    gate.setBackgrounded(foreground.isBackgrounded);
  }

  final InAppWebViewBrowserPort browser = await createMobileBrowserPort(config, log: resources.log);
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

  final JsSourceProviders jsProviders = await createJsSourceProviders(
    config: config,
    storageRoot: resources.storageRoot,
    client: resources.client,
    browserPort: browser,
    log: resources.log,
    gate: gate,
    paperbackFailure: paperbackNativeFailure,
    mangayomiFailure: mangayomiNativeFailure,
  );

  final TachiArtifactPolicy tachiPolicy = config.tachiPolicy ?? const TachiArtifactPolicy(all: TachiArtifactKind.apk);
  final tachiBackend = AndroidTachiBackend(
    arguments: config.androidTachiArguments,
    handshakeDeadline: config.tachiHandshakeDeadline ?? androidTachiHandshakeDeadline,
  );

  SourceOutcome<TachiRuntimeScope> openTachiScope() {
    final ConversionRuntimeScope scope = tachiBackend.scope(
      onLog: resources.log,
      redactor: config.redactor,
      gate: gate,
    );
    final runtime = TachiRuntime.cached(
      worker: scope.worker,
      cache: ArtifactCache(Directory(p.join(resources.storageRoot.path, 'tachi_artifacts'))),
      fetch: resources.tachiFetch,
      policy: tachiPolicy,
    );
    return SourceSuccess<TachiRuntimeScope>(IoTachiRuntimeScope(runtime: runtime, scope: scope));
  }

  return SourceSuccess<SourceRuntimeHost>(
    SourceRuntimeHost.create(
      onClose: () async {
        await browser.dispose();
        foreground?.dispose();
        resources.closeIfOwned();
      },
      openTachiScope: openTachiScope,
      paperbackProbe: () => paperbackNativeFailure,
      mangayomiProbe: () => mangayomiNativeFailure,
      tachiProbe: () => null,
      onSetBackgrounded: browser.setBackgrounded,
      onBindToAppLifecycle: browser.bindToAppLifecycle,
      platform: SourceRuntimePlatform.android,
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
