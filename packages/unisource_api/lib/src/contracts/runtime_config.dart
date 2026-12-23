import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:unisource_api/src/contracts/outcome.dart';

/// Function that downloads raw Tachi artifact bytes for a URL.
typedef TachiFetch = Future<Uint8List> Function(Uri url);

/// Trust callback for admitting a repository by canonical URL and fingerprint.
///
/// Returns `null` when trusted, or a [TrustFailure] when refused.
typedef RepositoryTrustCheck = Future<TrustFailure?> Function(Uri repository, String fingerprint);

/// Artifact format published by a Tachiyomi/Mihon/Aniyomi repository.
enum TachiArtifactKind { apk, jar }

/// Which artifact kind to load for Tachi packages: repository JAR when
/// published, APK otherwise, unless forced at the package, repository, or
/// global level.
@immutable
final class TachiArtifactPolicy {
  const TachiArtifactPolicy({
    this.all,
    this.repositories = const <Uri, TachiArtifactKind>{},
    this.packages = const <String, TachiArtifactKind>{},
  });

  /// Forced kind for every repository.
  final TachiArtifactKind? all;

  /// Forced kind by canonical repository URL.
  final Map<Uri, TachiArtifactKind> repositories;

  /// Forced kind by repository package identifier.
  final Map<String, TachiArtifactKind> packages;
}

/// Resource limits for one JavaScript source runtime (QuickJS).
@immutable
final class JsRuntimeLimits {
  JsRuntimeLimits({
    required this.memoryLimitBytes,
    required this.maxStackBytes,
    required this.operationDeadline,
    required this.jobSlice,
  }) {
    if (memoryLimitBytes <= 0) throw ArgumentError.value(memoryLimitBytes, 'memoryLimitBytes', 'must be positive');
    if (maxStackBytes <= 0) throw ArgumentError.value(maxStackBytes, 'maxStackBytes', 'must be positive');
    if (operationDeadline <= Duration.zero) {
      throw ArgumentError.value(operationDeadline, 'operationDeadline', 'must be positive');
    }
    if (jobSlice <= Duration.zero) throw ArgumentError.value(jobSlice, 'jobSlice', 'must be positive');
  }

  /// Conservative defaults safe for both desktop and mobile worker isolates.
  factory JsRuntimeLimits.defaults({
    int memoryLimitBytes = 64 * 1024 * 1024,
    int maxStackBytes = 256 * 1024,
    Duration operationDeadline = const Duration(seconds: 60),
    Duration jobSlice = const Duration(milliseconds: 5),
  }) => JsRuntimeLimits(
    memoryLimitBytes: memoryLimitBytes,
    maxStackBytes: maxStackBytes,
    operationDeadline: operationDeadline,
    jobSlice: jobSlice,
  );

  /// QuickJS heap limit for the source's runtime.
  final int memoryLimitBytes;

  /// JS stack limit, measured from the outermost engine entry.
  final int maxStackBytes;

  /// Deadline for one operation, measured from its start.
  final Duration operationDeadline;

  /// Longest run of pending jobs before the runtime yields one event-loop turn.
  final Duration jobSlice;

  Map<String, Object?> toJson() => <String, Object?>{
    'memoryLimitBytes': memoryLimitBytes,
    'maxStackBytes': maxStackBytes,
    'operationDeadlineMicros': operationDeadline.inMicroseconds,
    'jobSliceMicros': jobSlice.inMicroseconds,
  };

  @override
  String toString() =>
      'JsRuntimeLimits(memory: $memoryLimitBytes, stack: $maxStackBytes, '
      'deadline: $operationDeadline, slice: $jobSlice)';
}
