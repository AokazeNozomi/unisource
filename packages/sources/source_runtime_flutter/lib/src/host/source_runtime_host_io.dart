import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:source_runtime/source_runtime.dart';
import 'package:source_runtime_android/source_runtime_android.dart';
import 'package:source_runtime_flutter/src/browser/in_app_webview_browser_port.dart';
import 'package:source_runtime_flutter/src/host/source_runtime_host_android.dart';
import 'package:source_runtime_flutter/src/host/source_runtime_host_desktop.dart';
import 'package:source_runtime_flutter/src/host/source_runtime_host_ios.dart';
import 'package:source_runtime_ios/source_runtime_ios.dart';
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';

/// Platform family hosting a [SourceRuntimeHost].
enum SourceRuntimePlatform { android, ios, desktop, web }

/// A live [TachiRuntime] paired with its owning [ConversionRuntimeScope].
///
/// Returned by [SourceRuntimeHost.openTachiScope] for callers (such as
/// conversion pipelines) that manage one Tachi worker scope per job rather
/// than a single host-lifetime runtime.
final class TachiRuntimeScope {
  const TachiRuntimeScope({required this.runtime, required this.scope});

  /// The opened Tachi runtime backed by [scope].
  final TachiRuntime runtime;

  /// The worker scope owning [runtime]; close it when the job ends.
  final ConversionRuntimeScope scope;

  /// Closes the underlying worker scope.
  Future<void> close() => scope.close();
}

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
  final MangayomiTrustCheck? trust;
  final JsRuntimeLimits? limits;
  final MangayomiExtractorRegistry? extractors;
  final MangayomiHlsProxyUrlResolver? hlsProxyResolver;

  MangayomiTrustCheck get effectiveTrust => trust ?? (Uri repository, String fingerprint) async => null;
}

/// Configuration for starting a [SourceRuntimeHost] in a Flutter app.
///
/// Designed for both this app and 3rd-party Flutter apps (e.g. manga readers)
/// that want to run Aidoku, Mangayomi, Paperback, and Tachiyomi/Mihon
/// extensions without wiring each platform backend by hand.
final class SourceRuntimeHostConfig {
  SourceRuntimeHostConfig({
    required this.storageDirectoryPath,
    this.navigatorKey,
    this.interactionTimeout = const Duration(minutes: 5),
    this.allowInteraction = true,
    this.developmentRootPath,
    this.tachiManifestPath,
    this.webviewManifestPath,
    this.client,
    this.aidokuSiteClient,
    this.paperbackSiteClient,
    this.mangayomiConfig = const MangayomiHostConfig(),
    this.tachiFetch,
    this.paperbackTrust,
    this.tachiPolicy,
    this.tachiWorkerArguments = const <String>[],
    this.tachiHandshakeDeadline,
    this.tachiReplay = const <String>[],
    this.tachiReplayHang = const <String>[],
    this.paperbackLimits,
    this.iosTachiSupervisorLimits = const SupervisorLimits(
      maxConcurrentPackages: 2,
      operationDeadline: Duration(minutes: 2),
      cancelGrace: Duration(seconds: 5),
      interactionTimeout: Duration(minutes: 5),
      shutdownGrace: Duration(seconds: 10),
    ),
    this.iosTachiOperationDeadline,
    this.browserConfig,
    this.wipeBrowserOnStart = false,
    this.bindBrowserToAppLifecycle = true,
    this.browserStartupTimeout = const Duration(seconds: 60),
    this.browserShutdownGrace = const Duration(seconds: 10),
    this.browserWipeRetry = const Duration(seconds: 120),
    this.browserOffline = false,
    this.onLog,
    Redactor? redactor,
  }) : redactor = redactor ?? Redactor();

  final String storageDirectoryPath;
  final GlobalKey<NavigatorState>? navigatorKey;
  final Duration interactionTimeout;
  final bool allowInteraction;
  final String? developmentRootPath;
  final String? tachiManifestPath;
  final String? webviewManifestPath;
  final http.Client? client;
  final http.Client? aidokuSiteClient;
  final http.Client? paperbackSiteClient;
  final MangayomiHostConfig mangayomiConfig;
  final TachiFetch? tachiFetch;
  final PaperbackTrustCheck? paperbackTrust;
  final TachiArtifactPolicy? tachiPolicy;
  final List<String> tachiWorkerArguments;
  final Duration? tachiHandshakeDeadline;
  final List<String> tachiReplay;
  final List<String> tachiReplayHang;
  final PaperbackRuntimeLimits? paperbackLimits;
  final SupervisorLimits iosTachiSupervisorLimits;
  final Duration? iosTachiOperationDeadline;
  final InAppWebViewBrowserConfig? browserConfig;
  final bool wipeBrowserOnStart;
  final bool bindBrowserToAppLifecycle;
  final Duration browserStartupTimeout;
  final Duration browserShutdownGrace;
  final Duration browserWipeRetry;
  final bool browserOffline;
  final void Function(String line)? onLog;
  final Redactor redactor;

  /// Effective Paperback trust check (admits user-selected repositories when
  /// [paperbackTrust] is omitted).
  PaperbackTrustCheck get effectivePaperbackTrust =>
      paperbackTrust ?? (Uri repository, String fingerprint) async => null;

  /// Effective Android Tachi worker arguments: [tachiWorkerArguments], plus
  /// `--interactive-challenges <ms>` when [allowInteraction] is enabled.
  List<String> get androidTachiArguments => <String>[
    ...tachiWorkerArguments,
    if (allowInteraction) ...<String>[
      '--interactive-challenges',
      '${interactionTimeout.inMilliseconds}',
    ],
  ];
}

/// Unified Flutter entry point for running Aidoku, Mangayomi, Paperback, and
/// Tachiyomi/Mihon manga extensions across Android, iOS, and Desktop.
final class SourceRuntimeHost {
  SourceRuntimeHost.create(
    this._onClose,
    this._openTachiScope,
    this._paperbackProbe,
    this._mangayomiProbe,
    this._tachiProbe, {
    required this.platform,
    required this.config,
    required this.client,
    required this.tachiFetch,
    required this.tachiPolicy,
    required this.aidoku,
    required this.paperback,
    required this.mangayomi,
    required this.paperbackLimits,
    required this.browserPort,
    required this.browserUnavailable,
    required this.redactor,
    this.mobileBrowserPort,
    this.backgroundGate,
    this.androidAppForeground,
    this.androidAidoku,
    this.androidTachiBackend,
    this.iosAidoku,
    this.iosJvm,
  });

  final SourceRuntimePlatform platform;
  final SourceRuntimeHostConfig config;
  final http.Client client;
  final TachiFetch tachiFetch;
  final TachiArtifactPolicy tachiPolicy;
  final SourceOutcome<SourceProvider> aidoku;
  final SourceOutcome<SourceProvider> paperback;
  final SourceOutcome<SourceProvider> mangayomi;
  final PaperbackRuntimeLimits paperbackLimits;
  final BrowserPort? browserPort;
  final InAppWebViewBrowserPort? mobileBrowserPort;
  final SourceFailure? browserUnavailable;
  final Redactor redactor;
  final BackgroundGate? backgroundGate;
  final AndroidAppForeground? androidAppForeground;
  final AndroidAidokuBackend? androidAidoku;
  final AndroidTachiBackend? androidTachiBackend;
  final IosAidokuBackend? iosAidoku;
  final IosJvmRuntime? iosJvm;

  final Future<void> Function() _onClose;
  final SourceOutcome<TachiRuntimeScope> Function() _openTachiScope;
  final SourceFailure? Function() _paperbackProbe;
  final SourceFailure? Function() _mangayomiProbe;
  final SourceFailure? Function() _tachiProbe;

  TachiRuntimeScope? _cachedTachi;

  SourceFailure? paperbackProbe() => _paperbackProbe();

  SourceFailure? mangayomiProbe() => _mangayomiProbe();

  SourceFailure? tachiProbe() => _tachiProbe();

  SourceOutcome<TachiRuntimeScope> openTachiScope() => _openTachiScope();

  SourceOutcome<TachiRuntime> openTachi() {
    final TachiRuntimeScope? existing = _cachedTachi;
    if (existing != null) return SourceSuccess<TachiRuntime>(existing.runtime);
    final SourceOutcome<TachiRuntimeScope> opened = openTachiScope();
    switch (opened) {
      case SourceFailed<TachiRuntimeScope>(:final SourceFailure failure):
        return SourceFailed<TachiRuntime>(failure);
      case SourceSuccess<TachiRuntimeScope>(:final TachiRuntimeScope value):
        _cachedTachi = value;
        return SourceSuccess<TachiRuntime>(value.runtime);
    }
  }

  void setBackgrounded(bool backgrounded) {
    backgroundGate?.setBackgrounded(backgrounded);
    iosAidoku?.setBackgrounded(backgrounded);
    mobileBrowserPort?.setBackgrounded(backgrounded);
  }

  void bindToAppLifecycle() {
    iosAidoku?.bindToAppLifecycle();
    mobileBrowserPort?.bindToAppLifecycle();
  }

  /// Starts local source runtimes for the current platform (Desktop, Android, or iOS).
  static Future<SourceOutcome<SourceRuntimeHost>> start(
    SourceRuntimeHostConfig config, {
    SourceRuntimePlatform? requiredPlatform,
  }) async {
    final SourceRuntimePlatform? current = _detectPlatform();
    if (requiredPlatform != null && current != requiredPlatform) {
      return SourceFailed<SourceRuntimeHost>(
        RuntimeUnavailableFailure(_wrongPlatformMessage(requiredPlatform)),
      );
    }
    if (current == null) {
      return SourceFailed<SourceRuntimeHost>(
        RuntimeUnavailableFailure('Unsupported platform: ${Platform.operatingSystem}'),
      );
    }

    final storageRoot = Directory(config.storageDirectoryPath)..createSync(recursive: true);
    final http.Client client = config.client ?? http.Client();
    final ownsClient = config.client == null;
    void log(String line) => config.onLog?.call(config.redactor.redact(line));
    final TachiFetch tachiFetch = config.tachiFetch ?? _httpFetch(client);

    return switch (current) {
      SourceRuntimePlatform.desktop => startDesktopSourceRuntimeHost(
        config,
        storageRoot,
        client,
        ownsClient: ownsClient,
        tachiFetch: tachiFetch,
        log: log,
      ),
      SourceRuntimePlatform.android => startAndroidSourceRuntimeHost(
        config,
        storageRoot,
        client,
        ownsClient: ownsClient,
        tachiFetch: tachiFetch,
        log: log,
      ),
      SourceRuntimePlatform.ios => startIosSourceRuntimeHost(
        config,
        storageRoot,
        client,
        ownsClient: ownsClient,
        tachiFetch: tachiFetch,
        log: log,
      ),
      SourceRuntimePlatform.web => () {
        if (ownsClient) client.close();
        return Future<SourceOutcome<SourceRuntimeHost>>.value(
          const SourceFailed<SourceRuntimeHost>(
            RuntimeUnavailableFailure('Local source runtimes are not supported on Web'),
          ),
        );
      }(),
    };
  }

  static SourceRuntimePlatform? _detectPlatform() {
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
      return SourceRuntimePlatform.desktop;
    }
    if (Platform.isAndroid) return SourceRuntimePlatform.android;
    if (Platform.isIOS) return SourceRuntimePlatform.ios;
    return null;
  }

  static String _wrongPlatformMessage(SourceRuntimePlatform requiredPlatform) => switch (requiredPlatform) {
    SourceRuntimePlatform.android => 'The Android source runtimes run on Android only',
    SourceRuntimePlatform.ios => 'The iOS source runtimes run on iOS only',
    SourceRuntimePlatform.desktop => 'The desktop source runtimes run on Windows, macOS, and Linux only',
    SourceRuntimePlatform.web => 'Local source runtimes are not supported on Web',
  };

  static TachiFetch _httpFetch(http.Client client) => (Uri url) async {
    final http.Response response = await client.get(url);
    if (response.statusCode != 200) {
      throw HttpException('HTTP ${response.statusCode}', uri: url);
    }
    return response.bodyBytes;
  };

  Future<void> close() async {
    await _cachedTachi?.close();
    _cachedTachi = null;
    await _onClose();
  }
}
