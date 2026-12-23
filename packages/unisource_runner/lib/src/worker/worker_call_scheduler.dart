import 'dart:async';
import 'dart:typed_data';

import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_runner/src/protocol/proto/worker_rpc.pb.dart' as pb;
import 'package:unisource_runner/src/protocol/protocol.dart';
import 'package:unisource_runner/src/worker/worker_call.dart';
import 'package:unisource_runner/src/worker/worker_types.dart';

/// Per-package call queueing, coalescing, in-flight tracking, cooperative
/// cancellation, deadline escalation, and restart requeueing for
/// `WorkerSupervisor`.
final class WorkerCallScheduler {
  WorkerCallScheduler({
    required this.currentGeneration,
    required this.isReady,
    required this.limits,
    required this.sendFrame,
    required this.redact,
    required this.scheduleRestart,
    required this.addEvent,
  });

  final int Function() currentGeneration;
  final bool Function() isReady;
  final SupervisorLimits? Function() limits;
  final void Function(ProtocolFrame frame) sendFrame;
  final SourceFailure Function(SourceFailure failure) redact;
  final void Function(String reason, {WorkerCall? timedOut}) scheduleRestart;
  final void Function(SupervisorEvent event) addEvent;

  final Map<String, WorkerCall> _inFlight = <String, WorkerCall>{};
  final PackageCallQueue _queue = PackageCallQueue();
  int _counter = 0;

  String nextEventId(int generation) => 'e$generation-${++_counter}';

  WorkerCall? inFlight(String? id) => id == null ? null : _inFlight[id];

  WorkerCall? takeInFlight(String id) => _inFlight.remove(id);

  WorkerCall enqueueCall({
    required String packageId,
    required String op,
    required Uint8List payload,
    required CancellationToken? cancel,
    required String? coalesceKey,
    required Duration? deadline,
  }) {
    final c = WorkerCall(
      packageId: packageId,
      op: op,
      payload: payload,
      deadline: deadline,
      cancel: cancel ?? CancellationToken.none,
      coalesceKey: coalesceKey,
    );
    if (coalesceKey != null) _supersede(packageId, coalesceKey);
    _queue.enqueue(packageId, c);
    if (c.cancel.isCancelled) {
      _onCancel(c);
    } else {
      c.bindCancellation(() => _onCancel(c));
    }
    return c;
  }

  void pump() {
    if (!isReady()) return;
    final SupervisorLimits effectiveLimits = limits()!;
    while (_queue.busyCount < effectiveLimits.maxConcurrentPackages) {
      final WorkerCall? next = _queue.nextReady();
      if (next == null) return;
      dispatch(next);
    }
  }

  void dispatch(WorkerCall c) {
    final int gen = currentGeneration();
    final id = '$gen-${++_counter}';
    c.requestId = id;
    _inFlight[id] = c;
    if (!c.control && c.packageId != null) _queue.markBusy(c.packageId!);
    final frame = ProtocolFrame(
      type: FrameType.request,
      id: id,
      generation: gen,
      op: c.op,
      packageId: c.packageId,
      payload: c.payload,
    );
    try {
      sendFrame(frame);
    } on ProtocolException catch (e) {
      _inFlight.remove(id);
      _queue.markIdle(c.packageId);
      c.answer(SourceFailed<Uint8List>(ProtocolViolationFailure('Request not sent: ${e.message}')));
      scheduleMicrotask(pump);
      return;
    }
    c.startDeadline(c.deadline ?? limits()!.operationDeadline, () => onDeadline(c));
  }

  void sendCancel(WorkerCall c) {
    final String? id = c.requestId;
    if (id == null) return;
    try {
      sendFrame(ProtocolFrame(type: FrameType.cancel, id: id, generation: currentGeneration()));
    } on Object {
      // Best effort; the deadline still escalates.
    }
  }

  void onDeadline(WorkerCall c) {
    if (c.requestId == null || !_inFlight.containsKey(c.requestId)) return;
    if (c.control) {
      _inFlight.remove(c.requestId);
      c.answer(SourceFailed<Uint8List>(TimeoutFailure('${c.op} exceeded its deadline')));
      return;
    }
    c.timedOut = true;
    for (final CancellationSource r in c.reverseCancels) {
      r.cancel('operation deadline exceeded');
    }
    sendCancel(c);
    c.graceTimer = Timer(limits()!.cancelGrace, () {
      if (_inFlight.containsKey(c.requestId)) {
        scheduleRestart('${c.op} for ${c.packageId} did not settle after cooperative cancel', timedOut: c);
      }
    });
  }

  void settle(WorkerCall c, ProtocolFrame frame) {
    c.stopTimers();
    if (!c.control) _queue.markIdle(c.packageId);
    final pb.RpcError? error = frame.error;
    final SourceOutcome<Uint8List> outcome = error == null
        ? SourceSuccess<Uint8List>(frame.ok ?? emptyProtoBytes)
        : SourceFailed<Uint8List>(redact(failureFromRpcError(error)));
    if (c.timedOut) {
      c.answer(SourceFailed<Uint8List>(TimeoutFailure('${c.op} exceeded its deadline')));
    } else {
      c.answer(outcome);
    }
    pump();
  }

  void failInFlight(SourceFailure failure) {
    final List<WorkerCall> calls = _inFlight.values.toList();
    _inFlight.clear();
    _queue.clearBusy();
    for (final c in calls) {
      c
        ..stopTimers()
        ..answer(SourceFailed<Uint8List>(failure));
    }
  }

  List<WorkerCall> takeAllInFlight() {
    final List<WorkerCall> interrupted = _inFlight.values.toList();
    _inFlight.clear();
    _queue.clearBusy();
    return interrupted;
  }

  /// Classifies [interrupted] calls on worker restart: the timed-out call
  /// fails with [TimeoutFailure], non-control calls with zero prior requeues
  /// are placed back at the front of their package queue, and second-restart
  /// interruptions fail with [WorkerRestartedFailure].
  ({List<String> requeued, List<String> failed}) requeueAfterRestart(
    List<WorkerCall> interrupted, {
    WorkerCall? timedOut,
  }) {
    final requeued = <String>[];
    final failed = <String>[];
    final int gen = currentGeneration();
    for (final WorkerCall c in interrupted.reversed) {
      c.stopTimers();
      if (identical(c, timedOut)) {
        c.answer(SourceFailed<Uint8List>(TimeoutFailure('${c.op} exceeded its deadline; worker restarted')));
      } else if (c.abandoned || c.isAnswered) {
        continue;
      } else if (c.control) {
        c.answer(const SourceFailed<Uint8List>(WorkerRestartedFailure('Worker restarted')));
      } else if (c.requeues == 0) {
        c
          ..requeues = 1
          ..resetForRequeue();
        _queue.requeueFront(c.packageId!, c);
        requeued.add(c.packageId!);
        addEvent(OperationRequeuedEvent(gen, c.packageId!, c.op));
      } else {
        c.answer(
          SourceFailed<Uint8List>(
            WorkerRestartedFailure('${c.op} for ${c.packageId} was interrupted by a second worker restart'),
          ),
        );
        failed.add(c.packageId!);
      }
    }
    return (requeued: requeued, failed: failed);
  }

  void drainPackage(String packageId, SourceOutcome<Uint8List> outcome) => _queue.drainPackage(packageId, outcome);

  void drainAll(SourceOutcome<Uint8List> outcome) => _queue.drainAll(outcome);

  void _supersede(String packageId, String key) {
    const superseded = SourceFailed<Uint8List>(CancelledFailure('Superseded by a newer request'));
    _queue.supersedeQueued(packageId, key, superseded);
    for (final WorkerCall c in _inFlight.values) {
      if (c.packageId == packageId && c.coalesceKey == key && !c.abandoned) {
        c
          ..abandoned = true
          ..answer(superseded);
      }
    }
  }

  void _onCancel(WorkerCall c) {
    if (c.isAnswered) return;
    final String reason = c.cancel.reason ?? 'cancelled';
    if (c.requestId == null) {
      _queue.remove(c);
      c.answer(SourceFailed<Uint8List>(CancelledFailure(reason)));
      return;
    }
    c
      ..abandoned = true
      ..answer(SourceFailed<Uint8List>(CancelledFailure(reason)));
    sendCancel(c);
  }
}
