import 'dart:async';

import 'package:js_source_runtime/src/promise_bridge.dart';
import 'package:meta/meta.dart';
import 'package:quickjs/quickjs.dart';
import 'package:unisource_api/unisource_api.dart';

/// Why a JavaScript source runtime operation failed.
enum JsFailureReason {
  /// Source code threw or a promise rejected.
  sourceError,

  /// The operation deadline passed (inside JS or while waiting on the host).
  deadline,

  /// The operation was cancelled.
  cancelled,

  /// The JS heap limit was reached. The runtime is closed afterwards.
  memoryLimit,

  /// The JS stack limit was reached.
  stackLimit,

  /// The result promise could never settle.
  neverSettles,

  /// The runtime was disposed or closed by an earlier fatal failure.
  runtimeClosed,
}

/// A failed runtime operation, carrying the protocol failure to report.
final class JsRuntimeException implements Exception {
  const JsRuntimeException(this.failure, {required this.reason, this.stack});

  final SourceFailure failure;
  final JsFailureReason reason;

  /// The JS stack, when the failure came from source code.
  final String? stack;

  @override
  String toString() => 'JsRuntimeException(${reason.name}): $failure';
}

/// One source's QuickJS runtime: its own heap, global object, limits,
/// interrupt token and promise bridge.
///
/// Sources never share a runtime, so they never share globals. Every method
/// runs on the creating isolate. One operation runs at a time.
final class SourceJsRuntime {
  SourceJsRuntime({required this.limits, this.name = 'source', this._log}) : _token = JsInterruptToken() {
    final int? available = QuickJs.threadStackAvailable();
    if (available != null && limits.maxStackBytes >= available) {
      _token.release();
      throw ArgumentError.value(
        limits.maxStackBytes,
        'limits.maxStackBytes',
        'must be below the $available bytes of native stack left on this thread',
      );
    }
    _runtime = JsRuntime(interruptToken: _token)
      ..memoryLimit = limits.memoryLimitBytes
      ..maxStackSize = limits.maxStackBytes;
    try {
      context = _runtime.newContext();
      bridge = PromiseBridge(this);
      _installConsole();
    } on Object catch (e) {
      _runtime.dispose();
      _token.release();
      _closed = true;
      throw JsRuntimeException(
        RuntimeUnavailableFailure('$name could not start within its limits: $e'),
        reason: JsFailureReason.memoryLimit,
      );
    }
  }

  final JsRuntimeLimits limits;
  final String name;
  final void Function(String line)? _log;
  final JsInterruptToken _token;
  late final JsRuntime _runtime;
  late final JsContext context;
  late final PromiseBridge bridge;
  bool _busy = false;
  bool _closed = false;

  /// The running operation's deadline (QuickJS monotonic nanoseconds), or
  /// `null` between operations.
  int? _deadlineNs;

  /// Nesting depth of [pauseDeadline] calls in the running operation.
  int _pauseDepth = 0;

  /// The budget left when the deadline was paused, in nanoseconds.
  int _pausedRemainingNs = 0;
  String? _closedReason;

  bool get isClosed => _closed;

  /// Replaces `limits.operationDeadline` for later operations.
  @visibleForTesting
  Duration? operationDeadlineOverride;

  /// The underlying engine runtime, for memory accounting.
  JsRuntime get engine => _runtime;

  /// Native address of the interrupt token. Another isolate may adopt it with
  /// `JsInterruptToken.fromAddress` and request an interrupt while this
  /// isolate is blocked inside JS.
  int get interruptTokenAddress => _token.address;

  /// Interrupts JS running now or next on this runtime. The current
  /// operation then fails as cancelled.
  void requestInterrupt() {
    if (!_token.isReleased) _token.request();
  }

  /// Whether the running operation's deadline is paused ([pauseDeadline]).
  bool get deadlinePaused => _pauseDepth > 0;

  /// Stops counting time against the running operation's deadline, for
  /// example while a visible browser interaction is pending.
  void pauseDeadline() {
    final int? deadline = _deadlineNs;
    if (deadline == null || _closed) return;
    if (_pauseDepth++ == 0) {
      final int left = deadline - QuickJs.nowNanoseconds();
      _pausedRemainingNs = left < 0 ? 0 : left;
      bridge.wake();
    }
  }

  /// Resumes the deadline paused by [pauseDeadline].
  void resumeDeadline() {
    if (_pauseDepth == 0 || _deadlineNs == null) return;
    if (--_pauseDepth == 0) {
      _deadlineNs = QuickJs.nowNanoseconds() + _pausedRemainingNs;
      bridge.wake();
    }
  }

  /// Whether an operation deadline is currently active on this runtime.
  @internal
  bool get hasActiveOperation => _deadlineNs != null;

  /// The deadline in force now: while paused, the remaining budget counted
  /// from this moment.
  @internal
  int get currentDeadlineNs {
    final int deadline = _deadlineNs ?? (throw StateError('$name is not running an operation'));
    return _pauseDepth > 0 ? QuickJs.nowNanoseconds() + _pausedRemainingNs : deadline;
  }

  /// Evaluates script code under the operation deadline. A promise result is
  /// awaited through the bridge. Returns the result as Dart data.
  Future<Object?> evaluate(String code, {String filename = '<source>', CancellationToken? cancel}) =>
      _operation(cancel, () => context.eval(code, filename: filename));

  /// Evaluates script code synchronously under the operation deadline,
  /// returning the Dart representation of the direct result (without awaiting
  /// promises). Used by synchronous bridges such as Mangayomi's `evalJsSync`.
  Object? evaluateSync(String code, {String filename = '<source>', Duration? deadlineOverride}) {
    checkAlive();
    if (_busy) throw StateError('$name is already running an operation');
    _busy = true;
    final Duration deadline = deadlineOverride ?? operationDeadlineOverride ?? limits.operationDeadline;
    _deadlineNs = QuickJs.nowNanoseconds() + deadline.inMicroseconds * 1000;
    _pauseDepth = 0;
    _token.reset();
    _runtime.clearInterrupt();
    try {
      final JsValue result = _runJs(() => context.eval(code, filename: filename));
      try {
        return _runJs(() => context.toDart(result));
      } on JsConversionException catch (e) {
        throw JsRuntimeException(
          SourceErrorFailure('$name returned a value that is not data: ${e.message}'),
          reason: JsFailureReason.sourceError,
        );
      } finally {
        if (!_closed) result.dispose();
      }
    } on JsRuntimeException catch (e) {
      if (e.reason == JsFailureReason.memoryLimit) _close('memory limit exceeded');
      rethrow;
    } finally {
      _deadlineNs = null;
      _pauseDepth = 0;
      _busy = false;
    }
  }

  /// Calls the global function [function] with [args] (Dart data) and awaits
  /// its result.
  Future<Object?> call(String function, List<Object?> args, {CancellationToken? cancel}) => _operation(cancel, () {
    final JsValue global = context.global;
    try {
      final JsValue fn = global.getProperty(function);
      try {
        if (fn.kind != JsValueKind.function) {
          throw JsRuntimeException(
            SourceErrorFailure('$name does not define a function named "$function"'),
            reason: JsFailureReason.sourceError,
          );
        }
        final jsArgs = <JsValue>[];
        try {
          for (final a in args) {
            jsArgs.add(context.fromDart(a));
          }
          return context.call(fn, thisValue: global, args: jsArgs);
        } finally {
          for (final a in jsArgs) {
            a.dispose();
          }
        }
      } finally {
        fn.dispose();
      }
    } finally {
      global.dispose();
    }
  });

  Future<Object?> _operation(CancellationToken? cancel, JsValue Function() start) async {
    checkAlive();
    if (_busy) throw StateError('$name is already running an operation');
    _busy = true;
    final CancellationToken token = cancel ?? CancellationToken.none;
    final Duration deadline = operationDeadlineOverride ?? limits.operationDeadline;
    _deadlineNs = QuickJs.nowNanoseconds() + deadline.inMicroseconds * 1000;
    _pauseDepth = 0;
    _token.reset();
    _runtime.clearInterrupt();
    bridge.endOperation();
    final StreamSubscription<void> onCancel = token.whenCancelled.asStream().listen((_) => requestInterrupt());
    try {
      if (token.isCancelled) {
        throw JsRuntimeException(
          CancelledFailure(token.reason ?? 'cancelled'),
          reason: JsFailureReason.cancelled,
        );
      }
      final JsValue result = _runJs(start);
      try {
        final JsValue settled = await bridge.settle(result, cancel: token);
        try {
          return _runJs<Object?>(() => context.toDart(settled));
        } on JsConversionException catch (e) {
          throw JsRuntimeException(
            SourceErrorFailure('$name returned a value that is not data: ${e.message}'),
            reason: JsFailureReason.sourceError,
          );
        } finally {
          if (!_closed) settled.dispose();
        }
      } finally {
        if (!_closed) result.dispose();
      }
    } on JsRuntimeException catch (e) {
      if (e.reason == JsFailureReason.memoryLimit) _close('memory limit exceeded');
      rethrow;
    } finally {
      if (!_closed) bridge.endOperation();
      await onCancel.cancel();
      _deadlineNs = null;
      _pauseDepth = 0;
      _busy = false;
    }
  }

  T _runJs<T>(T Function() body) {
    _runtime.deadlineNanoseconds = currentDeadlineNs;
    try {
      return body();
    } on JsException catch (e) {
      throw failureFor(e);
    } finally {
      if (!_closed) _runtime.deadlineNanoseconds = null;
    }
  }

  /// Runs pending jobs for at most one `limits.jobSlice`, under the current
  /// deadline ([currentDeadlineNs]).
  JsJobDrain drainSlice() {
    final int deadlineNs = currentDeadlineNs;
    final int sliceEnd = QuickJs.nowNanoseconds() + limits.jobSlice.inMicroseconds * 1000;
    _runtime.deadlineNanoseconds = deadlineNs;
    try {
      return _runtime.executePendingJobs(untilNanoseconds: sliceEnd < deadlineNs ? sliceEnd : deadlineNs);
    } finally {
      _runtime.deadlineNanoseconds = null;
    }
  }

  /// The failure for an interrupt or refused allocation during this
  /// operation, if any.
  JsRuntimeException? interruptFailure() {
    if (_runtime.memoryLimitHit) {
      return JsRuntimeException(
        SourceErrorFailure('$name exceeded its JS memory limit of ${limits.memoryLimitBytes} bytes'),
        reason: JsFailureReason.memoryLimit,
      );
    }
    return _interruptReasonFailure();
  }

  JsRuntimeException? _interruptReasonFailure() => switch (_runtime.interruptReason) {
    JsInterruptReason.none => null,
    JsInterruptReason.requested => const JsRuntimeException(
      CancelledFailure('The operation was cancelled while JS was running'),
      reason: JsFailureReason.cancelled,
    ),
    JsInterruptReason.deadline => const JsRuntimeException(
      TimeoutFailure('JS execution exceeded the operation deadline'),
      reason: JsFailureReason.deadline,
    ),
  };

  /// Maps an engine exception to the operation failure it causes.
  JsRuntimeException failureFor(JsException e) {
    final JsRuntimeException? interrupted = interruptFailure();
    if (interrupted != null) return interrupted;
    switch (e.kind) {
      case JsErrorKind.interrupted:
        return const JsRuntimeException(
          TimeoutFailure('JS execution was interrupted'),
          reason: JsFailureReason.deadline,
        );
      case JsErrorKind.outOfMemory:
        return JsRuntimeException(
          SourceErrorFailure('$name exceeded its JS memory limit of ${limits.memoryLimitBytes} bytes'),
          reason: JsFailureReason.memoryLimit,
        );
      case JsErrorKind.stackOverflow:
        return JsRuntimeException(
          SourceErrorFailure('$name exceeded its JS stack limit of ${limits.maxStackBytes} bytes'),
          reason: JsFailureReason.stackLimit,
        );
      case JsErrorKind.thrown:
        return JsRuntimeException(
          SourceErrorFailure('${e.name}: ${e.message}'),
          reason: JsFailureReason.sourceError,
          stack: e.stack,
        );
    }
  }

  /// The failure for a rejected result promise, keeping host error details.
  JsRuntimeException rejectionFailure(JsValue reason) {
    final JsRuntimeException? interrupted = interruptFailure();
    if (interrupted != null) return interrupted;
    final int? activeDeadline = _deadlineNs;
    if (activeDeadline != null && QuickJs.nowNanoseconds() >= currentDeadlineNs) {
      return const JsRuntimeException(
        TimeoutFailure('The operation exceeded its deadline'),
        reason: JsFailureReason.deadline,
      );
    }
    final int? previousDeadline = _runtime.deadlineNanoseconds;
    final bool applyDeadline = previousDeadline == null && activeDeadline != null;
    if (applyDeadline) {
      _runtime.deadlineNanoseconds = currentDeadlineNs;
    }
    try {
      Object? data;
      try {
        data = context.toDart(reason, maxDepth: 4);
      } on Object {
        final JsRuntimeException? after = interruptFailure();
        if (after != null) return after;
        data = null;
      }
      final JsRuntimeException? afterToDart = interruptFailure();
      if (afterToDart != null) return afterToDart;
      if (data is Map<String, Object?>) {
        final String errorName = data['name'] as String? ?? 'Error';
        final String message = data['message']?.toString() ?? data.toString();
        JsValue? details;
        Object? detailData;
        try {
          if (reason.kind == JsValueKind.error) {
            details = reason.getProperty('details');
            detailData = context.toDart(details);
          }
        } on Object {
          final JsRuntimeException? after = interruptFailure();
          if (after != null) return after;
          detailData = null;
        } finally {
          details?.dispose();
        }
        final JsRuntimeException? afterDetails = interruptFailure();
        if (afterDetails != null) return afterDetails;
        final suffix = detailData == null ? '' : ' $detailData';
        return JsRuntimeException(
          SourceErrorFailure('$errorName: $message$suffix'),
          reason: JsFailureReason.sourceError,
          stack: data['stack'] as String?,
        );
      }
      String text;
      try {
        text = reason.toDartString();
      } on JsException {
        final JsRuntimeException? after = interruptFailure();
        if (after != null) return after;
        text = '<unprintable rejection>';
      }
      final JsRuntimeException? afterText = interruptFailure();
      if (afterText != null) return afterText;
      return JsRuntimeException(
        SourceErrorFailure('Promise rejected: $text'),
        reason: JsFailureReason.sourceError,
      );
    } finally {
      if (applyDeadline && !_closed) {
        _runtime.deadlineNanoseconds = previousDeadline;
      }
    }
  }

  /// Sets `globalThis[path]`, creating intermediate objects; consumes [value].
  void installGlobal(String path, JsValue value) {
    final List<String> parts = path.split('.');
    JsValue target = context.global;
    try {
      for (final String part in parts.take(parts.length - 1)) {
        JsValue next = target.getProperty(part);
        if (next.kind != JsValueKind.object) {
          next.dispose();
          target.setProperty(part, context.object());
          next = target.getProperty(part);
        }
        target.dispose();
        target = next;
      }
      target.setProperty(parts.last, value);
    } finally {
      target.dispose();
    }
  }

  void _installConsole() {
    for (final level in const <String>['log', 'info', 'warn', 'error', 'debug']) {
      installGlobal(
        'console.$level',
        context.newHostFunction(level, (JsContext c, JsValue self, List<JsValue> args) {
          final void Function(String)? log = _log;
          if (log != null) {
            final String line = args
                .map((JsValue a) {
                  try {
                    return a.toDartString();
                  } on JsException {
                    return '<unprintable>';
                  }
                })
                .join(' ');
            log('[$name] console.$level: $line');
          }
          return null;
        }),
      );
    }
  }

  /// Throws if the runtime is disposed or closed.
  void checkAlive() {
    if (_closed) {
      throw JsRuntimeException(
        RuntimeUnavailableFailure('$name is closed: ${_closedReason ?? 'disposed'}'),
        reason: JsFailureReason.runtimeClosed,
      );
    }
  }

  void _close(String reason) {
    if (_closed) return;
    _closed = true;
    _closedReason = reason;
    bridge.close();
    _runtime.dispose();
    _token.release();
  }

  /// Frees the runtime. Pending host calls are dropped; their late results
  /// are ignored. Idempotent.
  void dispose() => _close('disposed');
}
