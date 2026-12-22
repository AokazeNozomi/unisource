import 'dart:async';
import 'dart:typed_data';

import 'package:source_runtime/src/backends/protocol.dart';
import 'package:source_runtime/src/backends/redaction.dart';
import 'package:source_runtime/src/backends/worker_process.dart';

/// Owns the active [WorkerProcess], stdin/stdout protocol framing, redacted
/// stderr draining, and tracked live child processes for `WorkerSupervisor`.
final class WorkerProcessTransport {
  WorkerProcessTransport({
    required this.spec,
    required this.maxFrameBytes,
    required this.launcher,
    required this.redactor,
    required this.onRawLog,
    required this.onRedactedLog,
  });

  final WorkerSpec spec;
  final int maxFrameBytes;
  final WorkerLauncher launcher;
  final Redactor redactor;
  final void Function(String line) onRawLog;
  final void Function(String line) onRedactedLog;

  WorkerProcess? _process;
  StreamSubscription<ProtocolFrame>? _frames;
  Future<WorkerProcess>? _launching;
  final Set<WorkerProcess> _live = <WorkerProcess>{};
  final List<Future<void>> _drains = <Future<void>>[];

  WorkerProcess? get process => _process;
  int? get pid => _process?.pid;
  Future<WorkerProcess>? get launching => _launching;

  bool isCurrent(WorkerProcess candidate) => identical(_process, candidate);

  /// Launches a new worker process and registers its exit tracking.
  Future<WorkerProcess> launch({
    required void Function(WorkerProcess process, int code) onExit,
  }) async {
    final WorkerProcess launched;
    try {
      final Future<WorkerProcess> future = _launching = launcher(spec);
      launched = await future;
    } finally {
      _launching = null;
    }
    _live.add(launched);
    unawaited(
      launched.exitCode.then((int code) {
        _live.remove(launched);
        onExit(launched, code);
      }),
    );
    return launched;
  }

  /// Attaches [process] as the active transport, wiring stdout frame decoding,
  /// redacted stderr draining, and stdin close logging.
  void attach(
    WorkerProcess process, {
    required void Function(WorkerProcess process, ProtocolFrame frame) onFrame,
    required void Function(WorkerProcess process, Object error) onStdoutError,
  }) {
    _process = process;
    _frames = process.stdout
        .transform(FrameDecoder(maxFrameBytes: maxFrameBytes))
        .listen(
          (ProtocolFrame frame) => onFrame(process, frame),
          onError: (Object error) => onStdoutError(process, error),
        );
    final sink = RedactingLineSink(redactor, (String line) => onRawLog('[${spec.label}] $line'));
    _drains.add(sink.addStream(process.stderr).catchError((Object _) {}));
    // Writes to a worker that has died fail on `done`; the exit drives the
    // restart, so only record it.
    unawaited(
      process.stdin.done.then<void>(
        (_) {},
        onError: (Object e) {
          if (identical(_process, process)) {
            onRedactedLog('[${spec.label}] worker stdin closed: $e');
          }
        },
      ),
    );
  }

  /// Detaches the current process and cancels its stdout frame subscription.
  WorkerProcess? detach() {
    final WorkerProcess? previous = _process;
    unawaited(_frames?.cancel());
    _frames = null;
    _process = null;
    return previous;
  }

  /// Encodes and writes [frame] to the active worker's stdin.
  ///
  /// Throws [ProtocolException] if [frame] exceeds [maxFrameBytes].
  void sendFrame(ProtocolFrame frame) {
    final WorkerProcess? current = _process;
    if (current == null) return;
    final Uint8List bytes = encodeFrame(frame, maxFrameBytes: maxFrameBytes);
    try {
      current.stdin.add(bytes);
    } on Object catch (e) {
      // The worker is gone; its exit restarts it and re-queues this call.
      onRedactedLog('[${spec.label}] write to worker failed: $e');
    }
  }

  Future<void> kill(WorkerProcess process) async {
    process.kill();
    await process.exitCode;
  }

  Future<void> killAllLive() => Future.wait(<Future<void>>[for (final WorkerProcess p in _live.toList()) kill(p)]);

  Future<void> awaitDrains() => Future.wait(_drains);
}
