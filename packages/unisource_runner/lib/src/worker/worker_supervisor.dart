/// Desktop worker supervision (KTD1, KTD4, KTD9).
///
/// One [WorkerSupervisor] owns one worker process at a time (the shared JVM
/// worker) and speaks protocol v1 to it.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_runner/src/cache/artifact_cache.dart';
import 'package:unisource_runner/src/protocol/protocol.dart';
import 'package:unisource_runner/src/worker/worker_artifact_manager.dart';
import 'package:unisource_runner/src/worker/worker_call.dart';
import 'package:unisource_runner/src/worker/worker_call_scheduler.dart';
import 'package:unisource_runner/src/worker/worker_process.dart';
import 'package:unisource_runner/src/worker/worker_process_transport.dart';
import 'package:unisource_runner/src/worker/worker_reverse_dispatcher.dart';
import 'package:unisource_runner/src/worker/worker_types.dart';

/// Supervises one worker process speaking protocol v1.
///
/// - One call runs at a time per package; different packages run
///   concurrently up to [SupervisorLimits.maxConcurrentPackages].
/// - A deadline (from dispatch) first sends a cooperative `cancel`; if the
///   operation has not settled after [SupervisorLimits.cancelGrace], the
///   worker is killed and restarted. That operation fails with
///   [TimeoutFailure] and is never retried. Other packages' in-flight
///   operations are re-queued once (recorded as [OperationRequeuedEvent]); a
///   second interruption fails them with [WorkerRestartedFailure].
/// - A restart fences the generation, re-verifies and reloads every package
///   before draining the queue.
/// - Protocol violations fail the session visibly: the worker is killed and
///   every pending call fails with [ProtocolViolationFailure].
/// - Worker stderr is redacted line by line before reaching the log sink.
class WorkerSupervisor {
  WorkerSupervisor({
    required this.spec,
    required SupervisorLimitsPolicy limits,
    WorkerLauncher? launcher,
    this.onReverseRequest,
    void Function(String line)? onLog,
    Redactor? redactor,
    this.onGenerationFenced,
    this.gate,
  }) : limitsPolicy = limits,
       _limits = limits is SupervisorLimits ? limits : null,
       _launcher = launcher ?? launchWorkerProcess,
       _onLog = onLog ?? _discardLog,
       redactor = redactor ?? Redactor();

  final WorkerSpec spec;

  /// Where the limits come from: fixed by the caller, or adopted from the
  /// worker's handshake with caller precedence.
  final SupervisorLimitsPolicy limitsPolicy;
  SupervisorLimits? _limits;

  /// The effective limits. Fixed limits are available at once; adopted
  /// limits once a handshake has completed (re-resolved on every restart).
  SupervisorLimits? get limits => _limits;
  final WorkerLauncher _launcher;
  final ReverseRequestHandler? onReverseRequest;
  final void Function(String line) _onLog;

  /// Redacts stderr; session secrets are registered on package load.
  final Redactor redactor;

  /// Called whenever a generation ends, with the first generation that is
  /// still valid: after a restart that is the new generation; after a failed
  /// session or [close] it is one past the last, so every generation is
  /// fenced. Browser sessions of fenced generations close in response.
  final FutureOr<void> Function(int generation)? onGenerationFenced;

  /// The app-lifecycle gate (KTD18), or `null` where none applies (the CLI).
  ///
  /// While backgrounded, `search` and `details` are refused and those in
  /// flight answer `cancelled: app-backgrounded` at once (a cooperative
  /// cancel goes to the worker and its late reply is discarded).
  /// `artifact.prepare`, `package.load` and `settings.update` are refused
  /// when new but finish once sent: interrupting them would leave the worker
  /// holding state the supervisor does not track. Cleanup (`dispose`,
  /// `package.unload`) and the supervisor's own control calls (restart
  /// rehydration, handshake, shutdown) are never gated.
  final BackgroundGate? gate;

  static void _discardLog(String _) {}

  /// Operations behind [gate], and whether backgrounding interrupts them in
  /// flight. Any other operation is never gated.
  static final Map<String, bool> _gatedOps = <String, bool>{
    WorkerOperation.search.wire: true,
    WorkerOperation.details.wire: true,
    WorkerOperation.browse.wire: true,
    WorkerOperation.pageList.wire: true,
    WorkerOperation.filters.wire: true,
    WorkerOperation.artifactPrepare.wire: false,
    WorkerOperation.packageLoad.wire: false,
    WorkerOperation.settingsUpdate.wire: false,
  };

  WorkerState _state = WorkerState.idle;
  int _generation = 0;
  Future<SourceOutcome<HandshakeResponse>>? _startFuture;
  HandshakeResponse? _handshake;
  int _fencedThrough = 0;
  Future<void>? _closeFuture;
  Future<void>? _restartFuture;
  bool _closing = false;
  SourceFailure? _failure;

  late final WorkerProcessTransport _transport = WorkerProcessTransport(
    spec: spec,
    maxFrameBytes: limitsPolicy.maxFrameBytes,
    launcher: _launcher,
    redactor: redactor,
    onRawLog: _onLog,
    onRedactedLog: _log,
  );
  late final WorkerCallScheduler _scheduler = WorkerCallScheduler(
    currentGeneration: () => _generation,
    isReady: () => _state == WorkerState.ready,
    limits: () => _limits,
    sendFrame: _send,
    redact: _redacted,
    scheduleRestart: _scheduleRestart,
    addEvent: _events.add,
  );
  late final WorkerArtifactManager _artifacts = WorkerArtifactManager(
    workerLabel: spec.label,
    redactor: redactor,
    log: _log,
  );
  final List<SupervisorEvent> _events = <SupervisorEvent>[];

  WorkerState get state => _state;

  /// Current session generation; increments on every (re)start.
  int get generation => _generation;

  /// PID of the current worker process, if any.
  int? get pid => _transport.pid;

  /// Report events, in order.
  List<SupervisorEvent> get events => List<SupervisorEvent>.unmodifiable(_events);

  /// Packages currently hosted.
  Iterable<String> get packageIds => _artifacts.packageIds;

  /// Current settings of a hosted package, or `null` if it is not loaded.
  /// Restarts reload the package with these settings.
  SettingsSnapshot? settingsOf(String packageId) => _artifacts.settingsOf(packageId);

  /// Binding of the artifact a hosted package was loaded from, or `null` if
  /// it is not loaded (for example to build its sources' identities).
  ArtifactBinding? artifactOf(String packageId) => _artifacts.artifactOf(packageId);

  /// The current worker's handshake reply, once started.
  HandshakeResponse? get handshake => _handshake;

  /// Starts the worker and performs the handshake. Idempotent.
  Future<SourceOutcome<HandshakeResponse>> start() => _startFuture ??= _startInternal();

  Future<SourceOutcome<HandshakeResponse>> _startInternal() async {
    if (_closing) return const SourceFailed<HandshakeResponse>(RuntimeUnavailableFailure('Runtime closed'));
    _state = WorkerState.starting;
    _generation++;
    final SourceOutcome<HandshakeResponse> result = await _spawn();
    if (result is SourceFailed<HandshakeResponse>) {
      await _fail(result.failure);
      return result;
    }
    _state = WorkerState.ready;
    _scheduler.pump();
    return result;
  }

  /// Loads [package] into the worker, serialised with that package's other
  /// calls. On success the package is reloaded after every restart.
  Future<SourceOutcome<PackageLoadResponse>> loadPackage(WorkerPackage package, {CancellationToken? cancel}) async {
    final SourceOutcome<HandshakeResponse> started = await start();
    if (started case SourceFailed<HandshakeResponse>(:final SourceFailure failure)) {
      return SourceFailed<PackageLoadResponse>(failure);
    }
    final PackageLoadRequest request;
    try {
      request = await _artifacts.buildLoadRequest(package);
    } on ArtifactIntegrityException catch (e) {
      // The staged bytes no longer match the digest trust admitted.
      return SourceFailed<PackageLoadResponse>(TrustFailure(TrustFailureReason.changed, e.message));
    }
    final SourceOutcome<PackageLoadResponse> outcome = await send(package.packageId, request, cancel: cancel);
    if (outcome is SourceSuccess<PackageLoadResponse>) _artifacts.put(package);
    return outcome;
  }

  /// Unloads a hosted package. On success it is no longer reloaded after a
  /// restart. Calls of the package queued behind the unload still run; the
  /// worker answers them with an error once the package is gone.
  Future<SourceOutcome<EmptyPayload>> unloadPackage(String packageId, {CancellationToken? cancel}) async {
    if (!_artifacts.contains(packageId)) {
      return SourceFailed<EmptyPayload>(StaleReferenceFailure('Package $packageId is not loaded'));
    }
    final SourceOutcome<EmptyPayload> outcome = await send(packageId, const PackageUnloadRequest(), cancel: cancel);
    if (outcome is SourceSuccess<EmptyPayload>) _artifacts.remove(packageId);
    return outcome;
  }

  /// Replaces a hosted package's settings, serialised with its other calls.
  /// On success later restarts reload the package with [settings]; on
  /// failure the previous settings stay in effect.
  Future<SourceOutcome<EmptyPayload>> updateSettings(
    String packageId,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    if (!_artifacts.contains(packageId)) {
      return SourceFailed<EmptyPayload>(StaleReferenceFailure('Package $packageId is not loaded'));
    }
    settings.allSecretValues.forEach(redactor.addSecret);
    final SourceOutcome<EmptyPayload> outcome = await send(
      packageId,
      SettingsUpdateRequest(settings: settings),
      cancel: cancel,
    );
    if (outcome is SourceSuccess<EmptyPayload>) _artifacts.updateSettings(packageId, settings);
    return outcome;
  }

  /// Prepares [input] for loading (`artifact.prepare`, KTD5) and admits the
  /// result to [cache].
  Future<SourceOutcome<ArtifactLease>> prepareArtifact({
    required String packageId,
    required ArtifactLease input,
    required ArtifactTrustAnchor trust,
    required ArtifactCache cache,
    required String hostCompatibility,
    ArtifactVerifier? verifier,
    CancellationToken? cancel,
  }) => _artifacts.prepareArtifact(
    packageId: packageId,
    input: input,
    trust: trust,
    cache: cache,
    hostCompatibility: hostCompatibility,
    ensureStarted: start,
    sendPrepare: send,
    verifier: verifier,
    cancel: cancel,
  );

  /// Sends a typed [request] for [packageId] (see [call]) and decodes its
  /// reply. A reply that does not match the operation's payload type is a
  /// protocol violation: like a malformed frame, it fails the whole session
  /// (KTD4), because the worker's state can no longer be trusted — for
  /// example it may hold a package the supervisor does not track.
  Future<SourceOutcome<R>> send<R extends ProtocolPayload>(
    String packageId,
    WorkerRequest<R> request, {
    CancellationToken? cancel,
    String? coalesceKey,
    Duration? deadline,
  }) async => _decode(
    request.operation.wire,
    await call(
      packageId,
      request.operation.wire,
      request.toProtoBytes(),
      cancel: cancel,
      coalesceKey: coalesceKey,
      deadline: deadline,
    ),
    request.decodeResponse,
  );

  SourceOutcome<R> _decode<R>(
    String op,
    SourceOutcome<Uint8List> outcome,
    R Function(Uint8List ok) decode,
  ) {
    switch (outcome) {
      case SourceFailed<Uint8List>(:final SourceFailure failure):
        return SourceFailed<R>(failure);
      case SourceSuccess<Uint8List>(:final Uint8List value):
        try {
          return SourceSuccess<R>(decode(value));
        } on Object catch (e) {
          final SourceFailure failure = _redacted(ProtocolViolationFailure('Malformed $op reply: $e'));
          unawaited(_fail(failure));
          return SourceFailed<R>(failure);
        }
    }
  }

  /// Sends [op] for [packageId] and returns its typed outcome.
  ///
  /// [cancel] abandons the call: queued, it is removed; in flight, a
  /// cooperative cancel is sent and the reply discarded. [coalesceKey]
  /// supersedes queued and in-flight calls of the same package with the same
  /// key (newest query wins) without disturbing the worker. [deadline]
  /// overrides [SupervisorLimits.operationDeadline] (qualification only).
  Future<SourceOutcome<Uint8List>> call(
    String packageId,
    String op,
    Uint8List payload, {
    CancellationToken? cancel,
    String? coalesceKey,
    Duration? deadline,
  }) {
    final BackgroundGate? g = gate;
    final bool? interruptible = g == null ? null : _gatedOps[op];
    if (g == null || interruptible == null) {
      return _call(packageId, op, payload, cancel: cancel, coalesceKey: coalesceKey, deadline: deadline);
    }
    return g.run(
      cancel,
      (CancellationToken c) => _call(packageId, op, payload, cancel: c, coalesceKey: coalesceKey, deadline: deadline),
      interruptible: interruptible,
    );
  }

  Future<SourceOutcome<Uint8List>> _call(
    String packageId,
    String op,
    Uint8List payload, {
    required CancellationToken? cancel,
    required String? coalesceKey,
    required Duration? deadline,
  }) {
    final SourceFailure? failure = _unavailable();
    if (failure != null) return Future<SourceOutcome<Uint8List>>.value(SourceFailed(failure));
    final WorkerCall c = _scheduler.enqueueCall(
      packageId: packageId,
      op: op,
      payload: payload,
      cancel: cancel,
      coalesceKey: coalesceKey,
      deadline: deadline,
    );
    if (_state == WorkerState.idle) unawaited(start());
    _scheduler.pump();
    return c.completer.future;
  }

  /// Sends a supervisor-to-worker event (for example `host.browser.message`)
  /// in [generation]. Dropped if that generation has been fenced.
  void sendEvent(String op, Uint8List payload, {required int generation}) {
    if (generation != _generation || _state != WorkerState.ready) return;
    _send(
      ProtocolFrame(
        type: FrameType.event,
        id: _scheduler.nextEventId(generation),
        generation: generation,
        op: op,
        payload: payload,
      ),
    );
  }

  SourceFailure? _unavailable() {
    if (_closing || _state == WorkerState.closed) return const RuntimeUnavailableFailure('Runtime closed');
    if (_state == WorkerState.failed) return _failure ?? const RuntimeUnavailableFailure('Runtime failed');
    return null;
  }

  Future<SourceOutcome<R>> _sendControl<R extends ProtocolPayload>(
    WorkerRequest<R> request, {
    String? packageId,
    Duration? deadline,
  }) async {
    final c = WorkerCall(
      packageId: packageId,
      op: request.operation.wire,
      payload: request.toProtoBytes(),
      deadline: deadline,
      cancel: CancellationToken.none,
      control: true,
    );
    _scheduler.dispatch(c);
    return _decode(request.operation.wire, await c.completer.future, request.decodeResponse);
  }

  void _send(ProtocolFrame frame) => _transport.sendFrame(frame);

  // ---------------------------------------------------------------------------
  // Process lifecycle
  // ---------------------------------------------------------------------------

  Future<SourceOutcome<HandshakeResponse>> _spawn() async {
    final WorkerProcess process;
    try {
      process = await _transport.launch(onExit: _onExit);
    } on Object catch (e) {
      return SourceFailed<HandshakeResponse>(RuntimeUnavailableFailure('Could not start ${spec.label} worker: $e'));
    }
    if (_closing) {
      // The launch completed after cancellation: never leak it.
      await _transport.kill(process);
      return const SourceFailed<HandshakeResponse>(RuntimeUnavailableFailure('Runtime closed during startup'));
    }
    _transport.attach(
      process,
      onFrame: _onFrame,
      onStdoutError: (WorkerProcess p, Object error) {
        if (!_transport.isCurrent(p)) return;
        final message = error is ProtocolException ? error.toString() : 'stdout error: $error';
        unawaited(_fail(ProtocolViolationFailure(message)));
      },
    );
    final SourceOutcome<HandshakeResponse> outcome = await _sendControl(
      HandshakeRequest(
        protocolVersions: const <int>[protocolVersion],
        maxFrameBytes: limitsPolicy.maxFrameBytes,
      ),
      deadline: switch (limitsPolicy) {
        final SupervisorLimits l => l.operationDeadline,
        final AdoptWorkerLimits a => a.handshakeDeadline,
        _ => throw StateError('Unsupported SupervisorLimitsPolicy: $limitsPolicy'),
      },
    );
    if (outcome case SourceSuccess<HandshakeResponse>(:final HandshakeResponse value)) {
      if (value.protocolVersion != protocolVersion) {
        return SourceFailed<HandshakeResponse>(
          ProtocolViolationFailure('Worker negotiated protocol version ${value.protocolVersion}'),
        );
      }
      if (limitsPolicy case final AdoptWorkerLimits adopt) {
        final List<String> missing = adopt.missing(value.limits);
        if (missing.isNotEmpty) {
          return SourceFailed<HandshakeResponse>(
            RuntimeUnavailableFailure(
              '${spec.label} worker reported no ${missing.join(', ')} and the caller supplied none (KTD25)',
            ),
          );
        }
        _limits = adopt.resolve(value.limits);
      }
      _handshake = value;
      _events.add(WorkerStartedEvent(_generation, process.pid));
    }
    return outcome;
  }

  /// Logs a supervisor-written line. Everything reaching the log sink passes
  /// through the redactor (KTD9), including text echoed from the worker.
  void _log(String line) => _onLog(redactor.redact(line));

  /// [failure] with its worker-derived message redacted.
  SourceFailure _redacted(SourceFailure failure) => failure.withMessage(redactor.redact(failure.message));

  void _onFrame(WorkerProcess process, ProtocolFrame frame) {
    if (!_transport.isCurrent(process)) return;
    if (frame.generation != _generation) {
      unawaited(
        _fail(ProtocolViolationFailure('Frame for generation ${frame.generation}, expected $_generation')),
      );
      return;
    }
    switch (frame.type) {
      case FrameType.response:
        final WorkerCall? c = _scheduler.takeInFlight(frame.id);
        if (c == null) {
          unawaited(_fail(ProtocolViolationFailure('Reply for unknown request ${frame.id}')));
          return;
        }
        _scheduler.settle(c, frame);
      case FrameType.reverseRequest:
        final WorkerCall? origin = _scheduler.inFlight(frame.originId);
        if (origin == null || frame.op == null || !frame.op!.startsWith('host.')) {
          unawaited(
            _fail(ProtocolViolationFailure('Orphaned reverse request ${frame.id} (originating ${frame.originId})')),
          );
          return;
        }
        unawaited(_handleReverse(frame, origin));
      case FrameType.request || FrameType.cancel || FrameType.reverseResponse || FrameType.event:
        unawaited(_fail(ProtocolViolationFailure('Unexpected ${frame.type.wire} frame from worker')));
    }
  }

  late final WorkerReverseDispatcher _reverse = WorkerReverseDispatcher(
    onReverseRequest: onReverseRequest,
    currentGeneration: () => _generation,
    currentProcess: () => _transport.process,
    isReady: () => _state == WorkerState.ready,
    limits: () => _limits,
    sendFrame: _send,
    sendEvent: sendEvent,
    onDeadline: _scheduler.onDeadline,
  );

  Future<void> _handleReverse(ProtocolFrame frame, WorkerCall origin) => _reverse.handle(frame, origin);

  void _onExit(WorkerProcess process, int code) {
    if (!_transport.isCurrent(process) || _closing) return;
    switch (_state) {
      case WorkerState.ready:
        _scheduleRestart('${spec.label} worker exited unexpectedly with code $code');
      case WorkerState.starting || WorkerState.restarting:
        _transport.detach();
        _scheduler.failInFlight(
          RuntimeUnavailableFailure('${spec.label} worker exited with code $code during startup'),
        );
      case WorkerState.idle || WorkerState.failed || WorkerState.closed:
        break;
    }
  }

  void _scheduleRestart(String reason, {WorkerCall? timedOut}) {
    final Future<void> restart = _restart(reason, timedOut: timedOut);
    _restartFuture = restart;
    unawaited(restart);
  }

  Future<void> _restart(String reason, {WorkerCall? timedOut}) async {
    if (_closing || _state != WorkerState.ready) {
      if (timedOut != null && _state == WorkerState.restarting) {
        timedOut.answer(SourceFailed<Uint8List>(TimeoutFailure('${timedOut.op} exceeded its deadline')));
      }
      return;
    }
    _state = WorkerState.restarting;
    final WorkerProcess? old = _transport.detach();
    final List<WorkerCall> interrupted = _scheduler.takeAllInFlight();
    _generation++;
    if (old != null) await _transport.kill(old);
    if (!_closing) await _fence(_generation);
    if (_closing) {
      // close() began while the old worker was stopping: answer everything
      // that was in flight and never start a new worker.
      for (final c in interrupted) {
        c
          ..stopTimers()
          ..answer(
            identical(c, timedOut)
                ? SourceFailed<Uint8List>(TimeoutFailure('${c.op} exceeded its deadline'))
                : const SourceFailed<Uint8List>(CancelledFailure('Runtime closed')),
          );
      }
      return;
    }

    final (:List<String> requeued, :List<String> failed) = _scheduler.requeueAfterRestart(
      interrupted,
      timedOut: timedOut,
    );

    final SourceOutcome<HandshakeResponse> started = await _spawn();
    if (_closing) return;
    if (started is SourceFailed<HandshakeResponse>) {
      await _fail(started.failure);
      return;
    }
    final reloadFailures = <String>[];
    for (final WorkerPackage package in _artifacts.snapshot()) {
      if (_transport.process == null) {
        await _fail(
          RuntimeUnavailableFailure('${spec.label} worker exited during reload after restart'),
        );
        return;
      }
      final SourceOutcome<PackageLoadResponse> loaded = await _reload(package);
      if (_closing || _state != WorkerState.restarting) return;
      if (_transport.process == null) {
        await _fail(
          loaded is SourceFailed<PackageLoadResponse>
              ? loaded.failure
              : RuntimeUnavailableFailure('${spec.label} worker exited while reloading ${package.packageId}'),
        );
        return;
      }
      if (loaded is SourceFailed<PackageLoadResponse>) {
        reloadFailures.add(package.packageId);
        _artifacts.remove(package.packageId);
        _scheduler.drainPackage(package.packageId, SourceFailed<Uint8List>(loaded.failure));
      }
    }
    _events.add(
      WorkerRestartedEvent(
        _generation,
        reason: reason,
        requeued: requeued,
        failed: failed,
        reloadFailures: reloadFailures,
      ),
    );
    _log('[${spec.label}] worker restarted (generation $_generation): $reason');
    _state = WorkerState.ready;
    _scheduler.pump();
  }

  /// Reloads [package] from its verified artifact with its current settings.
  Future<SourceOutcome<PackageLoadResponse>> _reload(WorkerPackage package) async {
    final PackageLoadRequest request;
    try {
      request = await _artifacts.buildLoadRequest(package);
    } on ArtifactIntegrityException catch (e) {
      // The staged bytes no longer match the digest trust admitted.
      return SourceFailed<PackageLoadResponse>(TrustFailure(TrustFailureReason.changed, e.message));
    }
    return _sendControl(request, packageId: package.packageId);
  }

  /// Fences every generation below [validFrom] once, notifying
  /// [onGenerationFenced]. A failing callback is logged, never fatal.
  Future<void> _fence(int validFrom) async {
    if (validFrom <= _fencedThrough) return;
    _fencedThrough = validFrom;
    try {
      await onGenerationFenced?.call(validFrom);
    } on Object catch (e) {
      _log('[${spec.label}] fencing generations below $validFrom failed: $e');
    }
  }

  Future<void>? _failFuture;

  Future<void> _fail(SourceFailure unredacted) {
    final Future<void>? existing = _failFuture;
    if (existing != null) return existing;
    if (_state == WorkerState.failed || _state == WorkerState.closed) return Future<void>.value();
    return _failFuture = _failInternal(unredacted);
  }

  Future<void> _failInternal(SourceFailure unredacted) async {
    final SourceFailure failure = _redacted(unredacted);
    _state = WorkerState.failed;
    _failure = failure;
    _events.add(WorkerFailedEvent(_generation, failure));
    if (!_closing) _log('[${spec.label}] worker session failed: $failure');
    final WorkerProcess? process = _transport.detach();
    _scheduler.failInFlight(failure);
    _scheduler.drainAll(SourceFailed<Uint8List>(failure));
    _artifacts.clear();
    if (process != null) await _transport.kill(process);
    await _fence(_generation + 1);
  }

  /// Shuts the worker down: graceful `shutdown` bounded by
  /// [SupervisorLimits.shutdownGrace], then kill. Pending calls fail with
  /// [CancelledFailure]. Completes only after every process this supervisor
  /// started has exited and its stderr is drained. Idempotent.
  Future<void> close() => _closeFuture ??= _closeInternal();

  Future<void> _closeInternal() async {
    _closing = true;
    const closedFailure = CancelledFailure('Runtime closed');
    _scheduler.drainAll(const SourceFailed<Uint8List>(closedFailure));
    final WorkerProcess? process = _transport.process;
    if (process != null && _state == WorkerState.ready) {
      const request = ShutdownRequest();
      final c = WorkerCall(
        packageId: null,
        op: request.operation.wire,
        payload: request.toProtoBytes(),
        deadline: _limits!.shutdownGrace,
        cancel: CancellationToken.none,
        control: true,
      );
      final watch = Stopwatch()..start();
      _scheduler.dispatch(c);
      await Future.any(<Future<void>>[c.completer.future, process.exitCode]);
      final Duration remaining = _limits!.shutdownGrace - watch.elapsed;
      if (remaining > Duration.zero) {
        await process.exitCode.timeout(remaining, onTimeout: () => -1);
      }
    }
    _transport.detach();
    _scheduler.failInFlight(closedFailure);
    final Future<WorkerProcess>? launching = _transport.launching;
    if (launching != null) {
      try {
        await launching;
      } on Object {
        // A failed launch has nothing to clean up.
      }
      // _spawn kills a process whose launch completed after close began.
      await Future<void>.delayed(Duration.zero);
    }
    await _transport.killAllLive();
    // A restart or failure in progress finishes killing and fencing; await both.
    final Future<void>? restart = _restartFuture;
    if (restart != null) await restart;
    final Future<void>? failing = _failFuture;
    if (failing != null) await failing;
    await _transport.killAllLive();
    await _transport.awaitDrains();
    // Every generation is over: late reverse replies are discarded and the
    // owner closes their browser sessions.
    await _fence(_generation + 1);
    _state = WorkerState.closed;
  }
}
