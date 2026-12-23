import 'dart:async';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart' show Int64;
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_runner/src/protocol/proto/worker_rpc.pb.dart' as pb;
import 'package:unisource_runner/src/protocol/protocol.dart';
import 'package:unisource_runner/src/worker/worker_call.dart';
import 'package:unisource_runner/src/worker/worker_process.dart';
import 'package:unisource_runner/src/worker/worker_types.dart';

/// Handles reverse (`rreq`) requests from a running worker (such as
/// `host.browser.*`) and manages visible-interaction deadline pauses and
/// `interaction.started` / `interaction.ended` events.
final class WorkerReverseDispatcher {
  WorkerReverseDispatcher({
    required this.onReverseRequest,
    required this.currentGeneration,
    required this.currentProcess,
    required this.isReady,
    required this.limits,
    required this.sendFrame,
    required this.sendEvent,
    required this.onDeadline,
  });

  final ReverseRequestHandler? onReverseRequest;
  final int Function() currentGeneration;
  final WorkerProcess? Function() currentProcess;
  final bool Function() isReady;
  final SupervisorLimits? Function() limits;
  final void Function(ProtocolFrame frame) sendFrame;
  final void Function(String op, Uint8List payload, {required int generation}) sendEvent;
  final void Function(WorkerCall call) onDeadline;

  Future<void> handle(ProtocolFrame frame, WorkerCall origin) async {
    final int generation = currentGeneration();
    final WorkerProcess? process = currentProcess();
    final ReverseRequestHandler? handler = onReverseRequest;
    final cancel = CancellationSource();
    origin.reverseCancels.add(cancel);
    final request = ReverseRequest(
      op: frame.op!,
      payload: frame.payload ?? emptyProtoBytes,
      packageId: origin.packageId,
      generation: generation,
      cancel: cancel.token,
      interactionTimeout: limits()?.interactionTimeout,
    );
    if (request.isInteraction) {
      if (limits() == null) {
        sendFrame(
          ProtocolFrame(
            type: FrameType.reverseResponse,
            id: frame.id,
            generation: generation,
            error: rpcErrorFromFailure(
              const ProtocolViolationFailure('host.browser.show arrived before handshake limits were resolved'),
            ),
          ),
        );
        origin.reverseCancels.remove(cancel);
        return;
      }
      _beginInteraction(origin, frame.originId!, generation);
    }
    SourceOutcome<Uint8List> outcome;
    try {
      outcome = handler == null
          ? SourceFailed<Uint8List>(CapabilityUnavailableFailure(request.op, 'No browser port configured'))
          : await handler(request);
    } on Object catch (e) {
      outcome = SourceFailed<Uint8List>(SourceErrorFailure('Reverse request failed: $e'));
    }
    origin.reverseCancels.remove(cancel);
    if (request.isInteraction && generation == currentGeneration()) {
      _endInteraction(origin, frame.originId!, generation);
    }
    if (generation != currentGeneration() || !identical(process, currentProcess()) || !isReady()) return;
    try {
      sendFrame(
        ProtocolFrame(
          type: FrameType.reverseResponse,
          id: frame.id,
          generation: generation,
          ok: outcome.valueOrNull,
          error: outcome.failureOrNull == null ? null : rpcErrorFromFailure(outcome.failureOrNull!),
        ),
      );
    } on ProtocolException catch (e) {
      sendFrame(
        ProtocolFrame(
          type: FrameType.reverseResponse,
          id: frame.id,
          generation: generation,
          error: rpcErrorFromFailure(ProtocolViolationFailure(e.message)),
        ),
      );
    }
  }

  void _beginInteraction(WorkerCall origin, String originId, int generation) {
    final SupervisorLimits activeLimits = limits()!;
    origin
      ..interactions += 1
      ..pauseDeadline();
    origin.interactionTimer ??= Timer(
      activeLimits.interactionTimeout + activeLimits.cancelGrace,
      () => onDeadline(origin),
    );
    if (origin.interactions == 1) {
      origin.interactionClock
        ..reset()
        ..start();
      sendEvent(
        WorkerInteractionEvents.startedOp,
        pb.InteractionStartedEvent(
          of: originId,
          timeoutMs: Int64(activeLimits.interactionTimeout.inMilliseconds),
        ).writeToBuffer(),
        generation: generation,
      );
    }
  }

  void _endInteraction(WorkerCall origin, String originId, int generation) {
    origin.interactions -= 1;
    if (origin.interactions != 0) return;
    origin.interactionTimer?.cancel();
    origin.interactionTimer = null;
    origin.interactionClock.stop();
    if (origin.isAnswered) return;
    origin.resumeDeadline();
    sendEvent(
      WorkerInteractionEvents.endedOp,
      pb.InteractionEndedEvent(
        of: originId,
        pausedMs: Int64(origin.interactionClock.elapsed.inMilliseconds),
      ).writeToBuffer(),
      generation: generation,
    );
  }
}
