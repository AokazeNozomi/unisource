import 'package:meta/meta.dart';

/// Maximum wire frame size shared by worker protocol framing and line redaction.
const int protocolMaxFrameBytes = 16 * 1024 * 1024;

/// Where a supervisor's runtime limits come from.
abstract class SupervisorLimitsPolicy {
  const SupervisorLimitsPolicy();

  /// Maximum protocol frame size in bytes.
  int get maxFrameBytes;
}

/// Runtime limits for a supervised worker.
@immutable
final class SupervisorLimits extends SupervisorLimitsPolicy {
  const SupervisorLimits({
    required this.maxConcurrentPackages,
    required this.operationDeadline,
    required this.cancelGrace,
    required this.interactionTimeout,
    required this.shutdownGrace,
    this.maxFrameBytes = protocolMaxFrameBytes,
  }) : assert(maxConcurrentPackages > 0, 'maxConcurrentPackages must be positive');

  /// Packages that may execute concurrently in the worker's thread pool.
  final int maxConcurrentPackages;

  /// Deadline per operation, measured from dispatch (queue wait excluded).
  final Duration operationDeadline;

  /// Time allowed after a cooperative cancel before the worker is restarted.
  final Duration cancelGrace;

  /// Bound on a visible user browser interaction; that time is excluded from
  /// [operationDeadline].
  final Duration interactionTimeout;

  /// Bound on graceful shutdown before the process is killed.
  final Duration shutdownGrace;

  @override
  final int maxFrameBytes;
}
