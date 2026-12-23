/// Shared `dart:io` helpers for federated platform implementations
/// (`unisource_android`, `unisource_ios`, `unisource_desktop`).
library;

import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart' show probeJsRuntimeLimitsForCurrentDevice;
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:path/path.dart' as p;
import 'package:unisource_platform_interface/in_app_webview.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Prepared host resources (storage root, HTTP client, logger, Tachi fetcher).
final class PreparedHostResources {
  const PreparedHostResources({
    required this.storageRoot,
    required this.client,
    required this.ownsClient,
    required this.tachiFetch,
    required this.log,
  });

  final Directory storageRoot;
  final http.Client client;
  final bool ownsClient;
  final TachiFetch tachiFetch;
  final void Function(String line) log;

  void closeIfOwned() {
    if (ownsClient) client.close();
  }
}

/// Runs [start] with prepared host resources, closing an internally created
/// [http.Client] if [start] throws before returning a host.
Future<SourceOutcome<T>> withPreparedHostResources<T>(
  SourceRuntimeHostConfig config,
  Future<SourceOutcome<T>> Function(PreparedHostResources resources) start,
) async {
  final storageRoot = Directory(config.storageDirectoryPath);
  await storageRoot.create(recursive: true);
  final http.Client client = config.client ?? http.Client();
  final ownsClient = config.client == null;
  void log(String line) => config.onLog?.call(config.redactor.redact(line));
  final TachiFetch tachiFetch = config.tachiFetch ?? defaultTachiHttpFetch(client);
  final resources = PreparedHostResources(
    storageRoot: storageRoot,
    client: client,
    ownsClient: ownsClient,
    tachiFetch: tachiFetch,
    log: log,
  );
  try {
    final SourceOutcome<T> result = await start(resources);
    if (result is SourceFailed<T>) {
      resources.closeIfOwned();
    }
    return result;
  } on Object {
    resources.closeIfOwned();
    rethrow;
  }
}

/// Default HTTP fetcher for Tachi artifacts.
TachiFetch defaultTachiHttpFetch(http.Client client) => (Uri url) async {
  final http.Response response = await client.get(url);
  if (response.statusCode != 200) {
    throw HttpException('HTTP ${response.statusCode}', uri: url);
  }
  return response.bodyBytes;
};

/// Creates and optionally wipes a mobile [InAppWebViewBrowserPort].
Future<InAppWebViewBrowserPort> createMobileBrowserPort(
  SourceRuntimeHostConfig config, {
  required void Function(String line) log,
}) async {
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
  return browser;
}

/// Constructed Paperback + Mangayomi providers and probed QuickJS limits.
final class JsSourceProviders {
  const JsSourceProviders({
    required this.limits,
    required this.paperback,
    required this.mangayomi,
  });

  final JsRuntimeLimits limits;
  final SourceOutcome<SourceProvider> paperback;
  final SourceOutcome<SourceProvider> mangayomi;
}

/// Shared Paperback + Mangayomi provider assembly across desktop & mobile hosts.
Future<JsSourceProviders> createJsSourceProviders({
  required SourceRuntimeHostConfig config,
  required Directory storageRoot,
  required http.Client client,
  required BrowserPort? browserPort,
  required void Function(String line) log,
  BackgroundGate? gate,
  SourceFailure? paperbackFailure,
  SourceFailure? mangayomiFailure,
}) async {
  final JsRuntimeLimits limits = config.paperbackLimits ?? await probeJsRuntimeLimitsForCurrentDevice();
  log('[paperback] limits $limits');

  SourceProvider wrap(SourceProvider provider) => gate == null ? provider : gate.provider(provider);

  final SourceOutcome<SourceProvider> paperback = paperbackFailure != null
      ? SourceFailed<SourceProvider>(paperbackFailure)
      : SourceSuccess<SourceProvider>(
          wrap(
            PaperbackSourceProvider(
              client: client,
              siteClient: config.paperbackSiteClient,
              cache: ArtifactCache(Directory(p.join(storageRoot.path, 'paperback_artifacts'))),
              trust: config.effectivePaperbackTrust,
              browserPort: browserPort,
              interactionTimeout: config.interactionTimeout,
              limits: limits,
              onLog: log,
            ),
          ),
        );

  final MangayomiExtractorRegistry? extractors = config.mangayomiConfig.extractors is MangayomiExtractorRegistry
      ? config.mangayomiConfig.extractors! as MangayomiExtractorRegistry
      : null;

  final SourceOutcome<SourceProvider> mangayomi = mangayomiFailure != null
      ? SourceFailed<SourceProvider>(mangayomiFailure)
      : SourceSuccess<SourceProvider>(
          wrap(
            MangayomiSourceProvider(
              client: client,
              siteClient: config.mangayomiConfig.siteClient,
              cache: ArtifactCache(Directory(p.join(storageRoot.path, 'mangayomi_artifacts'))),
              trust: config.mangayomiConfig.effectiveTrust,
              browserPort: browserPort,
              interactionTimeout: config.interactionTimeout,
              limits: config.mangayomiConfig.limits ?? limits,
              extractors: extractors,
              hlsProxyResolver: config.mangayomiConfig.hlsProxyResolver,
              onLog: log,
              onSecret: config.redactor.addSecret,
            ),
          ),
        );

  return JsSourceProviders(limits: limits, paperback: paperback, mangayomi: mangayomi);
}
