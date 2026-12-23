/// `dart:io` Tachi scope types and helpers for [SourceRuntimeHost].
library;

import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';
import 'package:unisource_platform_interface/unisource_platform_interface.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Concrete `dart:io` [TachiRuntimeScope] pairing a [TachiRuntime] with its
/// owning [ConversionRuntimeScope].
final class IoTachiRuntimeScope implements TachiRuntimeScope {
  const IoTachiRuntimeScope({required this.runtime, required this.scope});

  /// The opened Tachi runtime backed by [scope].
  final TachiRuntime runtime;

  /// The worker scope owning [runtime]; close it when the job ends.
  final ConversionRuntimeScope scope;

  @override
  Future<void> close() => scope.close();
}

/// Strongly typed `dart:io` Tachi accessors on [SourceRuntimeHost].
extension IoSourceRuntimeHostTachi on SourceRuntimeHost {
  /// Opens a new per-job [IoTachiRuntimeScope].
  SourceOutcome<IoTachiRuntimeScope> openIoTachiScope() => switch (openTachiScope()) {
    SourceSuccess<TachiRuntimeScope>(:final IoTachiRuntimeScope value) => SourceSuccess<IoTachiRuntimeScope>(value),
    SourceSuccess<TachiRuntimeScope>() => const SourceFailed<IoTachiRuntimeScope>(
      RuntimeUnavailableFailure('Platform returned a non-IO TachiRuntimeScope'),
    ),
    SourceFailed<TachiRuntimeScope>(:final SourceFailure failure) => SourceFailed<IoTachiRuntimeScope>(failure),
  };

  /// Opens or returns the cached host-lifetime [TachiRuntime].
  SourceOutcome<TachiRuntime> openTachi() => switch (openCachedTachiScope()) {
    SourceSuccess<TachiRuntimeScope>(:final IoTachiRuntimeScope value) => SourceSuccess<TachiRuntime>(value.runtime),
    SourceSuccess<TachiRuntimeScope>() => const SourceFailed<TachiRuntime>(
      RuntimeUnavailableFailure('Platform returned a non-IO TachiRuntimeScope'),
    ),
    SourceFailed<TachiRuntimeScope>(:final SourceFailure failure) => SourceFailed<TachiRuntime>(failure),
  };
}
