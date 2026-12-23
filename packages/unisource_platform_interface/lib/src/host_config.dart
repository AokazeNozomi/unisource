import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/src/browser_config.dart';

/// Platform family hosting a `SourceRuntimeHost`.
enum SourceRuntimePlatform { android, ios, desktop, web }

/// Optional Mangayomi-specific host configuration for [SourceRuntimeHostConfig].
final class MangayomiHostConfig {
  const MangayomiHostConfig({
    this.siteClient,
    this.trust,
    this.limits,
    this.extractors,
    this.hlsProxyResolver,
  });

  final http.Client? siteClient;
  final RepositoryTrustCheck? trust;
  final JsRuntimeLimits? limits;
  final Object? extractors;
  final Future<String> Function(String url, Map<String, String> headers)? hlsProxyResolver;

  RepositoryTrustCheck get effectiveTrust => trust ?? (Uri repository, String fingerprint) async => null;
}

/// Browser-specific options for [SourceRuntimeHostConfig].
@immutable
final class BrowserHostOptions {
  const BrowserHostOptions({
    this.mobileConfig,
    this.wipeOnStart = false,
    this.bindToAppLifecycle = true,
    this.startupTimeout = const Duration(seconds: 60),
    this.shutdownGrace = const Duration(seconds: 10),
    this.wipeRetry = const Duration(seconds: 120),
    this.offline = false,
    this.webviewManifestPath,
  });

  final InAppWebViewBrowserConfig? mobileConfig;
  final bool wipeOnStart;
  final bool bindToAppLifecycle;
  final Duration startupTimeout;
  final Duration shutdownGrace;
  final Duration wipeRetry;
  final bool offline;
  final String? webviewManifestPath;
}

/// Tachi-specific options for [SourceRuntimeHostConfig].
@immutable
final class TachiHostOptions {
  const TachiHostOptions({
    this.manifestPath,
    this.fetch,
    this.policy,
    this.workerArguments = const <String>[],
    this.handshakeDeadline,
    this.replay = const <String>[],
    this.replayHang = const <String>[],
    this.iosSupervisorLimits = defaultIosTachiSupervisorLimits,
    this.iosOperationDeadline,
  });

  static const SupervisorLimits defaultIosTachiSupervisorLimits = SupervisorLimits(
    maxConcurrentPackages: 2,
    operationDeadline: Duration(minutes: 2),
    cancelGrace: Duration(seconds: 5),
    interactionTimeout: Duration(minutes: 5),
    shutdownGrace: Duration(seconds: 10),
  );

  final String? manifestPath;
  final TachiFetch? fetch;
  final TachiArtifactPolicy? policy;
  final List<String> workerArguments;
  final Duration? handshakeDeadline;
  final List<String> replay;
  final List<String> replayHang;
  final SupervisorLimits iosSupervisorLimits;
  final Duration? iosOperationDeadline;
}

/// Configuration for starting a `SourceRuntimeHost` in a Flutter app.
///
/// Works uniformly across Android, iOS, Desktop, and Web; platform-specific
/// details are consumed by the active `UnisourcePlatform` implementation.
final class SourceRuntimeHostConfig {
  SourceRuntimeHostConfig({
    this.storageDirectoryPath = '',
    this.navigatorKey,
    this.interactionTimeout = const Duration(minutes: 5),
    this.allowInteraction = true,
    this.developmentRootPath,
    this.client,
    this.aidokuSiteClient,
    this.paperbackSiteClient,
    this.mangayomiConfig = const MangayomiHostConfig(),
    this.paperbackTrust,
    this.paperbackLimits,
    this.onLog,
    Redactor? redactor,
    BrowserHostOptions? browserOptions,
    TachiHostOptions? tachiOptions,
    String? tachiManifestPath,
    String? webviewManifestPath,
    TachiFetch? tachiFetch,
    TachiArtifactPolicy? tachiPolicy,
    List<String>? tachiWorkerArguments,
    Duration? tachiHandshakeDeadline,
    List<String>? tachiReplay,
    List<String>? tachiReplayHang,
    SupervisorLimits? iosTachiSupervisorLimits,
    Duration? iosTachiOperationDeadline,
    InAppWebViewBrowserConfig? browserConfig,
    bool? wipeBrowserOnStart,
    bool? bindBrowserToAppLifecycle,
    Duration? browserStartupTimeout,
    Duration? browserShutdownGrace,
    Duration? browserWipeRetry,
    bool? browserOffline,
  }) : redactor = redactor ?? Redactor(),
       browser =
           browserOptions ??
           BrowserHostOptions(
             mobileConfig: browserConfig,
             wipeOnStart: wipeBrowserOnStart ?? false,
             bindToAppLifecycle: bindBrowserToAppLifecycle ?? true,
             startupTimeout: browserStartupTimeout ?? const Duration(seconds: 60),
             shutdownGrace: browserShutdownGrace ?? const Duration(seconds: 10),
             wipeRetry: browserWipeRetry ?? const Duration(seconds: 120),
             offline: browserOffline ?? false,
             webviewManifestPath: webviewManifestPath,
           ),
       tachi =
           tachiOptions ??
           TachiHostOptions(
             manifestPath: tachiManifestPath,
             fetch: tachiFetch,
             policy: tachiPolicy,
             workerArguments: tachiWorkerArguments ?? const <String>[],
             handshakeDeadline: tachiHandshakeDeadline,
             replay: tachiReplay ?? const <String>[],
             replayHang: tachiReplayHang ?? const <String>[],
             iosSupervisorLimits: iosTachiSupervisorLimits ?? TachiHostOptions.defaultIosTachiSupervisorLimits,
             iosOperationDeadline: iosTachiOperationDeadline,
           );

  final String storageDirectoryPath;
  final GlobalKey<NavigatorState>? navigatorKey;
  final Duration interactionTimeout;
  final bool allowInteraction;
  final String? developmentRootPath;
  final http.Client? client;
  final http.Client? aidokuSiteClient;
  final http.Client? paperbackSiteClient;
  final MangayomiHostConfig mangayomiConfig;
  final RepositoryTrustCheck? paperbackTrust;
  final JsRuntimeLimits? paperbackLimits;
  final BrowserHostOptions browser;
  final TachiHostOptions tachi;
  final void Function(String line)? onLog;
  final Redactor redactor;

  String? get tachiManifestPath => tachi.manifestPath;
  String? get webviewManifestPath => browser.webviewManifestPath;
  TachiFetch? get tachiFetch => tachi.fetch;
  TachiArtifactPolicy? get tachiPolicy => tachi.policy;
  List<String> get tachiWorkerArguments => tachi.workerArguments;
  Duration? get tachiHandshakeDeadline => tachi.handshakeDeadline;
  List<String> get tachiReplay => tachi.replay;
  List<String> get tachiReplayHang => tachi.replayHang;
  SupervisorLimits get iosTachiSupervisorLimits => tachi.iosSupervisorLimits;
  Duration? get iosTachiOperationDeadline => tachi.iosOperationDeadline;
  InAppWebViewBrowserConfig? get browserConfig => browser.mobileConfig;
  bool get wipeBrowserOnStart => browser.wipeOnStart;
  bool get bindBrowserToAppLifecycle => browser.bindToAppLifecycle;
  Duration get browserStartupTimeout => browser.startupTimeout;
  Duration get browserShutdownGrace => browser.shutdownGrace;
  Duration get browserWipeRetry => browser.wipeRetry;
  bool get browserOffline => browser.offline;

  /// Effective Paperback trust check (admits user-selected repositories when
  /// [paperbackTrust] is omitted).
  RepositoryTrustCheck get effectivePaperbackTrust =>
      paperbackTrust ?? (Uri repository, String fingerprint) async => null;

  /// Effective Android Tachi worker arguments: [tachiWorkerArguments], plus
  /// `--interactive-challenges <ms>` when [allowInteraction] is enabled.
  List<String> get androidTachiArguments => <String>[
    ...tachi.workerArguments,
    if (allowInteraction) ...<String>[
      '--interactive-challenges',
      '${interactionTimeout.inMilliseconds}',
    ],
  ];
}
