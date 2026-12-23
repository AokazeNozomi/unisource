import 'package:http/http.dart' as http;
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_platform_interface/src/host_config.dart';
import 'package:unisource_platform_interface/src/unisource_platform.dart';

/// Handle to a platform-hosted Tachi runtime scope.
///
/// On `dart:io` platforms, import `package:unisource_platform_interface/io.dart`
/// (or `package:unisource_flutter/io.dart`) for `IoTachiRuntimeScope` with
/// direct access to `TachiRuntime` and `ConversionRuntimeScope`.
abstract interface class TachiRuntimeScope {
  /// Closes the underlying worker scope.
  Future<void> close();
}

/// Unified Flutter entry point for running Aidoku, Mangayomi, Paperback, and
/// Tachiyomi/Mihon extensions across Android, iOS, Desktop, and Web.
///
/// Platform-specific state stays encapsulated inside each federated
/// [UnisourcePlatform] implementation rather than leaking onto this surface.
final class SourceRuntimeHost {
  SourceRuntimeHost.create({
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
    required Future<void> Function() onClose,
    required SourceOutcome<TachiRuntimeScope> Function() openTachiScope,
    required SourceFailure? Function() paperbackProbe,
    required SourceFailure? Function() mangayomiProbe,
    required SourceFailure? Function() tachiProbe,
    this.backgroundGate,
    void Function(bool backgrounded)? onSetBackgrounded,
    void Function()? onBindToAppLifecycle,
  }) : _callbacks = _HostCallbacks(
         onClose: onClose,
         openTachiScope: openTachiScope,
         paperbackProbe: paperbackProbe,
         mangayomiProbe: mangayomiProbe,
         tachiProbe: tachiProbe,
         onSetBackgrounded: onSetBackgrounded,
         onBindToAppLifecycle: onBindToAppLifecycle,
       );

  final SourceRuntimePlatform platform;
  final SourceRuntimeHostConfig config;
  final http.Client client;
  final TachiFetch tachiFetch;
  final TachiArtifactPolicy tachiPolicy;
  final SourceOutcome<SourceProvider> aidoku;
  final SourceOutcome<SourceProvider> paperback;
  final SourceOutcome<SourceProvider> mangayomi;
  final JsRuntimeLimits paperbackLimits;
  final BrowserPort? browserPort;
  final SourceFailure? browserUnavailable;
  final Redactor redactor;
  final BackgroundGate? backgroundGate;

  final _HostCallbacks _callbacks;

  TachiRuntimeScope? _cachedTachi;
  bool _closed = false;

  bool get isClosed => _closed;

  /// Cached host-lifetime Tachi scope, if already opened.
  TachiRuntimeScope? get cachedTachiScope => _cachedTachi;

  SourceFailure? paperbackProbe() => _callbacks.paperbackProbe();

  SourceFailure? mangayomiProbe() => _callbacks.mangayomiProbe();

  SourceFailure? tachiProbe() => _callbacks.tachiProbe();

  SourceOutcome<TachiRuntimeScope> openTachiScope() {
    if (_closed) {
      return const SourceFailed<TachiRuntimeScope>(
        RuntimeUnavailableFailure('SourceRuntimeHost is closed'),
      );
    }
    return _callbacks.openTachiScope();
  }

  /// Opens or returns the cached host-lifetime [TachiRuntimeScope].
  SourceOutcome<TachiRuntimeScope> openCachedTachiScope() {
    if (_closed) {
      return const SourceFailed<TachiRuntimeScope>(
        RuntimeUnavailableFailure('SourceRuntimeHost is closed'),
      );
    }
    final TachiRuntimeScope? existing = _cachedTachi;
    if (existing != null) return SourceSuccess<TachiRuntimeScope>(existing);
    final SourceOutcome<TachiRuntimeScope> opened = openTachiScope();
    if (opened case SourceSuccess<TachiRuntimeScope>(:final TachiRuntimeScope value)) {
      _cachedTachi = value;
    }
    return opened;
  }

  void setBackgrounded(bool backgrounded) {
    backgroundGate?.setBackgrounded(backgrounded);
    _callbacks.onSetBackgrounded?.call(backgrounded);
  }

  void bindToAppLifecycle() {
    _callbacks.onBindToAppLifecycle?.call();
  }

  /// Starts local source runtimes via the registered [UnisourcePlatform.instance].
  static Future<SourceOutcome<SourceRuntimeHost>> start(
    SourceRuntimeHostConfig config, {
    SourceRuntimePlatform? requiredPlatform,
  }) async {
    final UnisourcePlatform impl = UnisourcePlatform.instance;
    if (requiredPlatform != null && impl.platform != requiredPlatform) {
      return SourceFailed<SourceRuntimeHost>(
        RuntimeUnavailableFailure(_wrongPlatformMessage(requiredPlatform)),
      );
    }
    return impl.startHost(config);
  }

  static String _wrongPlatformMessage(SourceRuntimePlatform requiredPlatform) => switch (requiredPlatform) {
    SourceRuntimePlatform.android => 'The Android source runtimes run on Android only',
    SourceRuntimePlatform.ios => 'The iOS source runtimes run on iOS only',
    SourceRuntimePlatform.desktop => 'The desktop source runtimes run on Windows, macOS, and Linux only',
    SourceRuntimePlatform.web => 'Local source runtimes are not supported on Web',
  };

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _cachedTachi?.close();
    _cachedTachi = null;
    await _callbacks.onClose();
  }
}

final class _HostCallbacks {
  const _HostCallbacks({
    required this.onClose,
    required this.openTachiScope,
    required this.paperbackProbe,
    required this.mangayomiProbe,
    required this.tachiProbe,
    this.onSetBackgrounded,
    this.onBindToAppLifecycle,
  });

  final Future<void> Function() onClose;
  final SourceOutcome<TachiRuntimeScope> Function() openTachiScope;
  final SourceFailure? Function() paperbackProbe;
  final SourceFailure? Function() mangayomiProbe;
  final SourceFailure? Function() tachiProbe;
  final void Function(bool backgrounded)? onSetBackgrounded;
  final void Function()? onBindToAppLifecycle;
}
