import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:quickjs/src/quickjs_api.dart';
import 'package:quickjs/src/quickjs_bindings_generated.dart' as b;
import 'package:quickjs/src/quickjs_value_codec.dart';

const int _exceptionDescribeBudgetCap = 1024 * 1024;

/// Engine and device information from the vendored build.
abstract final class QuickJs {
  /// The QuickJS-ng version compiled from the pinned submodule.
  static String get engineVersion => b.qjsd_version().cast<Utf8>().toDartString();

  /// `sizeof(JSValue)` in this build: 16 on 64-bit targets, 8 with NaN boxing.
  static int get valueSize => b.qjsd_value_size();

  /// The monotonic clock the interrupt handler reads, in nanoseconds.
  static int nowNanoseconds() => b.qjsd_now_ns();

  /// Native stack left on the calling thread, or `null` if unknown.
  ///
  /// A JS stack limit at or above this value turns deep recursion into a
  /// process crash instead of a `RangeError`.
  static int? threadStackAvailable() {
    final int value = b.qjsd_thread_stack_available();
    return value < 0 ? null : value;
  }

  /// Physical memory of the device in bytes, or `null` if unknown.
  static int? physicalMemory() {
    final int value = b.qjsd_physical_memory();
    return value < 0 ? null : value;
  }
}

/// Why the engine interrupted running code.
enum JsInterruptReason {
  none,

  /// The runtime's deadline passed.
  deadline,

  /// A [JsInterruptToken] was requested.
  requested,
}

/// A cancellation flag that native code checks while JS runs.
///
/// The token is reference counted in native memory, so it outlives the
/// runtime and can be shared with another isolate through [address] and
/// [JsInterruptToken.fromAddress]. Each Dart instance holds one reference;
/// call [release] when done with it.
final class JsInterruptToken {
  JsInterruptToken() : _ptr = b.qjsd_token_new() {
    if (_ptr == nullptr) throw const JsAllocationError('interrupt token');
  }

  /// Adopts a token created elsewhere (for example in another isolate),
  /// taking a new reference.
  JsInterruptToken.fromAddress(int address) : _ptr = Pointer<b.QjsdToken>.fromAddress(address) {
    if (address == 0) throw ArgumentError.value(address, 'address');
    b.qjsd_token_retain(_ptr);
  }

  Pointer<b.QjsdToken> _ptr;

  /// Native address, valid while any reference is held.
  int get address => _ptr.address;

  /// Package-internal pointer accessor for `JsRuntime`.
  Pointer<b.QjsdToken> get nativePtr => _checked;

  /// Asks every runtime observing this token to stop at its next check.
  /// Safe to call from any isolate.
  void request() => b.qjsd_token_request(_checked);

  void reset() => b.qjsd_token_reset(_checked);

  bool get isRequested => b.qjsd_token_is_requested(_checked) != 0;

  bool get isReleased => _ptr == nullptr;

  /// Drops this instance's reference.
  void release() {
    if (_ptr == nullptr) return;
    b.qjsd_token_release(_ptr);
    _ptr = nullptr;
  }

  Pointer<b.QjsdToken> get _checked {
    if (_ptr == nullptr) throw StateError('JsInterruptToken has been released');
    return _ptr;
  }
}

/// Engine memory accounting (`JS_ComputeMemoryUsage`).
final class JsMemoryUsage {
  const JsMemoryUsage({
    required this.mallocSize,
    required this.mallocLimit,
    required this.memoryUsedSize,
    required this.mallocCount,
  });

  /// Bytes currently allocated by the engine allocator.
  final int mallocSize;

  /// The configured limit (0 = none).
  final int mallocLimit;
  final int memoryUsedSize;
  final int mallocCount;

  @override
  String toString() => 'JsMemoryUsage(malloc=$mallocSize, limit=$mallocLimit, used=$memoryUsedSize)';
}

/// The result of draining pending jobs.
final class JsJobDrain {
  const JsJobDrain({required this.executed, required this.morePending, this.error});

  /// Jobs run in this call.
  final int executed;

  /// Whether jobs remain queued.
  final bool morePending;

  /// The exception a job threw, which stopped the drain.
  final JsException? error;
}

/// How a JS exception arose.
enum JsErrorKind {
  /// Source code threw.
  thrown,

  /// The runtime's deadline or interrupt token stopped execution.
  interrupted,

  /// The memory limit was reached.
  outOfMemory,

  /// The JS stack limit was reached.
  stackOverflow,
}

/// A JS exception surfaced to Dart.
final class JsException implements Exception {
  JsException({
    required this.name,
    required this.message,
    this.stack,
    this.kind = JsErrorKind.thrown,
    this.interruptReason = JsInterruptReason.none,
    this.isUncatchable = false,
  });

  /// Describes [error] (an exception value) without consuming it.
  factory JsException.describe(
    JsContext context,
    JsValue error, {
    required JsInterruptReason interruptReason,
    required bool uncatchable,
    bool memoryLimitHit = false,
    bool deadlineExpired = false,
  }) {
    if (uncatchable && interruptReason != JsInterruptReason.none) {
      return JsException(
        name: 'InternalError',
        message: 'interrupted',
        kind: JsErrorKind.interrupted,
        interruptReason: interruptReason,
        isUncatchable: true,
      );
    }

    var name = 'Error';
    String message;
    String? stack;
    final JsValueKind valueKind = error.kind;
    if (deadlineExpired) {
      // Never invoke JS getters or `toString()` on objects after the caller's
      // deadline has already expired.
      if (valueKind == JsValueKind.string ||
          valueKind == JsValueKind.integer ||
          valueKind == JsValueKind.float ||
          valueKind == JsValueKind.boolean ||
          valueKind == JsValueKind.nullValue ||
          valueKind == JsValueKind.undefined) {
        name = 'Thrown';
        try {
          message = error.toDartString();
        } on Object catch (e) {
          message = '<exception could not be described: $e>';
        }
      } else {
        message = '<exception could not be described: deadline expired>';
      }
    } else {
      try {
        if (valueKind == JsValueKind.error || valueKind == JsValueKind.object) {
          final budget = JsConversionBudget(context.runtime.memoryLimit ?? _exceptionDescribeBudgetCap);
          name = _readExceptionProperty(error, 'name', budget) ?? name;
          message = _readExceptionProperty(error, 'message', budget) ?? '';
          stack = _readExceptionProperty(error, 'stack', budget);
        } else {
          name = 'Thrown';
          message = error.toDartString();
        }
      } on Object catch (e) {
        message = '<exception could not be described: $e>';
      }
    }
    final JsErrorKind kind = switch ((name, message)) {
      _ when uncatchable && interruptReason != JsInterruptReason.none => JsErrorKind.interrupted,
      _ when memoryLimitHit => JsErrorKind.outOfMemory,
      (_, 'interrupted') when interruptReason != JsInterruptReason.none => JsErrorKind.interrupted,
      (_, 'out of memory') => JsErrorKind.outOfMemory,
      ('RangeError', 'Maximum call stack size exceeded') => JsErrorKind.stackOverflow,
      ('InternalError', final String m) when m.startsWith('stack overflow') => JsErrorKind.stackOverflow,
      _ => JsErrorKind.thrown,
    };
    return JsException(
      name: name,
      message: message,
      stack: stack,
      kind: kind,
      interruptReason: interruptReason,
      isUncatchable: uncatchable,
    );
  }

  static String? _readExceptionProperty(JsValue error, String property, JsConversionBudget budget) {
    return QuickJsValueCodec.withDisposed(error.getProperty(property), (JsValue v) {
      if (v.kind == JsValueKind.undefined || v.kind == JsValueKind.nullValue) return null;
      final String s = v.toDartString();
      budget.spend(s.length);
      return s;
    });
  }

  final String name;
  final String message;
  final String? stack;
  final JsErrorKind kind;
  final JsInterruptReason interruptReason;
  final bool isUncatchable;

  @override
  String toString() => '$name: $message';
}

/// A native allocation failed outside the JS heap.
final class JsAllocationError implements Exception {
  const JsAllocationError(this.what);

  /// What could not be allocated.
  final String what;

  @override
  String toString() => 'JsAllocationError: could not allocate a QuickJS $what';
}
