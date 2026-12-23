import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';
import 'package:quickjs/src/quickjs_bindings_generated.dart' as b;
import 'package:quickjs/src/quickjs_errors.dart';
import 'package:quickjs/src/quickjs_value.dart';
import 'package:quickjs/src/quickjs_value_codec.dart';

export 'package:quickjs/src/quickjs_errors.dart';
export 'package:quickjs/src/quickjs_value.dart' show JsValue, JsValueKind;
export 'package:quickjs/src/quickjs_value_codec.dart' show JsConversionBudgetExceeded, JsConversionException;

/// A host function callable from JS.
///
/// [args] and [thisValue] are borrowed and valid only during the call. Return
/// an owned value (ownership moves to the engine) or `null` for `undefined`.
/// A thrown Dart exception becomes a JS `Error` with its message.
typedef JsHostFunction = JsValue? Function(JsContext context, JsValue thisValue, List<JsValue> args);

/// One QuickJS runtime: a heap, a job queue, limits and an interrupt handler.
///
/// Every method must be called on the isolate that created the runtime. Not
/// thread-safe; only [JsInterruptToken.request] may come from elsewhere.
final class JsRuntime {
  /// Creates a runtime with the engine's defaults. Set limits explicitly:
  /// QuickJS's default 1 MiB stack limit can exceed the thread's real stack.
  JsRuntime({JsInterruptToken? interruptToken}) {
    _callable = NativeCallable<b.qjsd_host_dispatchFunction>.isolateLocal(_dispatch);
    _ptr = b.qjsd_runtime_new(interruptToken?.nativePtr ?? nullptr, _callable.nativeFunction);
    if (_ptr == nullptr) {
      _callable.close();
      throw const JsAllocationError('runtime');
    }
  }

  late Pointer<b.QjsdRuntime> _ptr;
  late final NativeCallable<b.qjsd_host_dispatchFunction> _callable;
  final Map<int, JsContext> _contexts = <int, JsContext>{};
  int? _memoryLimit;
  // QuickJS-ng's built-in default (JS_DEFAULT_STACK_SIZE).
  int _maxStackSize = 1024 * 1024;
  int _deadline = 0;

  bool get isDisposed => _ptr == nullptr;

  /// Limit on [allocatedBytes], or `null` for none. Allocations past it fail
  /// with an out-of-memory error and set [memoryLimitHit].
  int? get memoryLimit => _memoryLimit;
  set memoryLimit(int? bytes) {
    if (bytes != null && bytes <= 0) throw ArgumentError.value(bytes, 'bytes', 'must be positive');
    _memoryLimit = bytes;
    b.qjsd_runtime_set_memory_limit(_checked, bytes ?? -1);
  }

  /// JS stack limit in bytes, measured from the outermost engine entry; 0
  /// disables the check. Must stay below [QuickJs.threadStackAvailable].
  int get maxStackSize => _maxStackSize;
  set maxStackSize(int bytes) {
    if (bytes < 0) throw ArgumentError.value(bytes, 'bytes', 'must not be negative');
    _maxStackSize = bytes;
    b.qjsd_runtime_set_max_stack_size(_checked, bytes);
  }

  /// Absolute [QuickJs.nowNanoseconds] deadline for running JS, or `null`.
  int? get deadlineNanoseconds => _deadline == 0 ? null : _deadline;
  set deadlineNanoseconds(int? value) {
    _deadline = value ?? 0;
    b.qjsd_runtime_set_deadline(_checked, _deadline);
  }

  /// Why the last interrupt fired; sticky until [clearInterrupt].
  JsInterruptReason get interruptReason => JsInterruptReason.values[b.qjsd_runtime_interrupt_reason(_checked)];

  /// Whether an allocation was refused by [memoryLimit] since the last
  /// [clearInterrupt]. Authoritative even when the engine could not allocate
  /// an error and threw `null` instead.
  bool get memoryLimitHit => b.qjsd_runtime_memory_limit_hit(_checked) != 0;

  /// Clears [interruptReason] and [memoryLimitHit].
  void clearInterrupt() => b.qjsd_runtime_clear_interrupt(_checked);

  /// Bytes the engine currently holds from the system allocator (O(1)). This
  /// is what [memoryLimit] bounds.
  int get allocatedBytes => b.qjsd_runtime_allocated(_checked);

  /// Highest [allocatedBytes] since creation or [resetPeakAllocated].
  int get peakAllocatedBytes => b.qjsd_runtime_peak_allocated(_checked);

  void resetPeakAllocated() => b.qjsd_runtime_reset_peak(_checked);

  bool get isJobPending => b.qjsd_runtime_is_job_pending(_checked) != 0;

  /// Runs pending jobs (promise reactions) until the queue is empty, [maxJobs]
  /// have run, or the clock passes [untilNanoseconds]. Stops at the first
  /// job that throws and returns its exception.
  JsJobDrain executePendingJobs({int? maxJobs, int? untilNanoseconds}) {
    final Pointer<b.QjsdRuntime> rt = _checked;
    var executed = 0;
    final Pointer<Pointer<b.JSContext>> out = calloc<Pointer<b.JSContext>>();
    try {
      while (true) {
        if (maxJobs != null && executed >= maxJobs) break;
        if (untilNanoseconds != null && executed > 0 && b.qjsd_now_ns() >= untilNanoseconds) break;
        final int rc = b.qjsd_runtime_execute_pending_job(rt, out);
        if (rc == 0) break;
        executed++;
        if (rc < 0) {
          final JsContext? ctx = _contexts[out.value.address];
          final JsException error = ctx != null
              ? ctx.takeException()
              : JsException(name: 'InternalError', message: 'job failed in an unknown context');
          return JsJobDrain(executed: executed, morePending: isJobPending, error: error);
        }
      }
    } finally {
      calloc.free(out);
    }
    return JsJobDrain(executed: executed, morePending: isJobPending);
  }

  JsMemoryUsage memoryUsage() {
    final Pointer<Int64> out = calloc<Int64>(4);
    try {
      b.qjsd_runtime_memory_usage(_checked, out);
      return JsMemoryUsage(mallocSize: out[0], mallocLimit: out[1], memoryUsedSize: out[2], mallocCount: out[3]);
    } finally {
      calloc.free(out);
    }
  }

  void runGc() => b.qjsd_runtime_run_gc(_checked);

  /// A context with the standard intrinsics only: no `std`/`os` modules, no
  /// file, process or network access.
  JsContext newContext() {
    final Pointer<b.JSContext> ctx = b.qjsd_context_new(_checked);
    if (ctx == nullptr) throw const JsAllocationError('context');
    final context = JsContext._(this, ctx);
    _contexts[ctx.address] = context;
    return context;
  }

  /// Frees every context and value, then the runtime. Idempotent.
  void dispose() {
    if (_ptr == nullptr) return;
    for (final JsContext context in _contexts.values.toList()) {
      context.dispose();
    }
    b.qjsd_runtime_free(_ptr);
    _ptr = nullptr;
    _callable.close();
  }

  Pointer<b.QjsdRuntime> get _checked {
    if (_ptr == nullptr) throw StateError('JsRuntime has been disposed');
    return _ptr;
  }

  Pointer<b.QjsdValue> _dispatch(
    Pointer<b.JSContext> ctxPtr,
    int fnId,
    Pointer<b.QjsdValue> thisPtr,
    int argc,
    Pointer<b.QjsdValue> argv,
  ) {
    final JsContext? context = _contexts[ctxPtr.address];
    if (context == null) return nullptr;
    final JsHostFunction? fn = context._hostFunctions[fnId];
    if (fn == null) return _throwError(ctxPtr, 'host function $fnId is not registered');
    final thisValue = JsValue.borrowed(context, thisPtr);
    final args = <JsValue>[for (var i = 0; i < argc; i++) JsValue.borrowed(context, b.qjsd_argv_at(argv, i))];
    try {
      final JsValue? result = fn(context, thisValue, args);
      if (result == null) return b.qjsd_new_undefined(ctxPtr);
      return result.detachNative();
    } on JsException catch (e) {
      if (e.kind == JsErrorKind.outOfMemory) {
        return b.qjsd_throw_out_of_memory(ctxPtr);
      }
      if (e.isUncatchable || e.kind == JsErrorKind.interrupted) {
        return _throwUncatchableError(ctxPtr, e.message);
      }
      return _throwError(ctxPtr, e.toString());
    } on Object catch (e) {
      return _throwError(ctxPtr, e.toString());
    } finally {
      thisValue.invalidateBorrowed();
      for (final a in args) {
        a.invalidateBorrowed();
      }
    }
  }
}

/// Throws a JS `Error` with [message] in [ctx]; QuickJS copies the text.
Pointer<b.QjsdValue> _throwError(Pointer<b.JSContext> ctx, String message) {
  final Pointer<Utf8> text = message.toNativeUtf8();
  try {
    return b.qjsd_throw_error(ctx, text.cast());
  } finally {
    malloc.free(text);
  }
}

/// Throws an uncatchable JS `InternalError` with [message] in [ctx].
Pointer<b.QjsdValue> _throwUncatchableError(Pointer<b.JSContext> ctx, String message) {
  final Pointer<Utf8> text = message.toNativeUtf8();
  try {
    return b.qjsd_throw_uncatchable_error(ctx, text.cast());
  } finally {
    malloc.free(text);
  }
}

const int _exceptionDescribeTimeoutNs = 50 * 1000 * 1000;
const int _exceptionDescribeDefaultMemoryCap = 1024 * 1024;

/// Promise states.
enum JsPromiseState { notAPromise, pending, fulfilled, rejected }

/// A promise and its resolving functions.
final class JsPromiseCapability {
  const JsPromiseCapability(this.promise, this.resolve, this.reject);

  final JsValue promise;
  final JsValue resolve;
  final JsValue reject;

  void dispose() {
    promise.dispose();
    resolve.dispose();
    reject.dispose();
  }
}

/// A JS realm (global object) inside a [JsRuntime].
final class JsContext {
  JsContext._(this.runtime, this._ptr);

  final JsRuntime runtime;
  Pointer<b.JSContext> _ptr;
  final Set<JsValue> _owned = <JsValue>{};
  final Map<int, JsHostFunction> _hostFunctions = <int, JsHostFunction>{};
  int _nextHostId = 1;
  bool _describingException = false;

  bool get isDisposed => _ptr == nullptr;

  /// Number of live owned values, for leak checks in tests.
  @visibleForTesting
  int get liveValueCount => _owned.length;

  /// Package-internal pointer accessor that throws if disposed.
  Pointer<b.JSContext> get nativePtr => _checked;

  /// Package-internal raw pointer accessor for freeing already-allocated C values.
  Pointer<b.JSContext> get rawNativePtr => _ptr;

  void trackOwnedValue(JsValue value) => _owned.add(value);
  void untrackOwnedValue(JsValue value) => _owned.remove(value);
  JsValue wrapNativeValue(Pointer<b.QjsdValue> raw) => _wrap(raw);

  /// Evaluates global script code. Throws [JsException] if it throws.
  JsValue eval(String code, {String filename = '<eval>', bool strict = false}) {
    return using((Arena arena) {
      final Pointer<Utf8> src = code.toNativeUtf8(allocator: arena);
      final int len = src.length;
      final Pointer<Utf8> name = filename.toNativeUtf8(allocator: arena);
      // JS_EVAL_TYPE_GLOBAL = 0, JS_EVAL_FLAG_STRICT = 1 << 3.
      return _wrap(b.qjsd_eval(_checked, src.cast(), len, name.cast(), strict ? 8 : 0));
    });
  }

  /// A new reference to the global object.
  JsValue get global => _wrap(b.qjsd_get_global(_checked));

  JsValue undefined() => _wrap(b.qjsd_new_undefined(_checked));
  JsValue nullValue() => _wrap(b.qjsd_new_null(_checked));
  JsValue boolean(bool value) => _wrap(b.qjsd_new_bool(_checked, value ? 1 : 0));
  JsValue number(num value) =>
      value is int ? _wrap(b.qjsd_new_int64(_checked, value)) : _wrap(b.qjsd_new_float64(_checked, value.toDouble()));
  JsValue string(String value) => using((Arena arena) {
    final Uint8List bytes = utf8.encode(value);
    final Pointer<Uint8> data = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    return _wrap(b.qjsd_new_string(_checked, data.cast(), bytes.length));
  });
  JsValue object() => _wrap(b.qjsd_new_object(_checked));
  JsValue array() => _wrap(b.qjsd_new_array(_checked));

  /// A copy of [bytes] as an `ArrayBuffer`.
  JsValue arrayBuffer(Uint8List bytes) => _bytes(bytes, b.qjsd_new_array_buffer_copy);

  /// A copy of [bytes] as a `Uint8Array`.
  JsValue uint8Array(Uint8List bytes) => _bytes(bytes, b.qjsd_new_uint8_array_copy);

  /// An `Error` object (not thrown).
  JsValue error(String message, {String? name}) => using((Arena arena) {
    final Pointer<Char> n = name == null ? nullptr : name.toNativeUtf8(allocator: arena).cast();
    return _wrap(b.qjsd_new_error(_checked, n, message.toNativeUtf8(allocator: arena).cast()));
  });

  JsValue _bytes(
    Uint8List bytes,
    Pointer<b.QjsdValue> Function(Pointer<b.JSContext>, Pointer<Uint8>, int) create,
  ) => using((Arena arena) {
    final Pointer<Uint8> data = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    return _wrap(create(_checked, data, bytes.length));
  });

  /// Converts a JSON-like Dart value: `null`, [bool], [num], [String],
  /// [Uint8List] (as `Uint8Array`), [List], `Map<String, Object?>`, or a
  /// [JsValue] (a new reference).
  JsValue fromDart(Object? value) => QuickJsValueCodec.fromDart(this, value);

  /// Converts a JS value to JSON-like Dart data. `undefined` and `null` map
  /// to `null`, `ArrayBuffer` and typed arrays to a [Uint8List] copy, errors
  /// to `{name, message, stack}`. Functions, symbols and promises throw
  /// [JsConversionException], as does nesting deeper than [maxDepth].
  Object? toDart(JsValue value, {int maxDepth = 64, int? maxUnits}) =>
      QuickJsValueCodec.toDart(this, value, maxDepth: maxDepth, maxUnits: maxUnits);

  /// Package-internal primitive used by [QuickJsValueCodec].
  bool valueToBool(JsValue value) => b.qjsd_to_bool(_checked, value.livePtr) == 1;

  /// Package-internal primitive used by [QuickJsValueCodec].
  JsValue objectKeys(JsValue value) => _wrap(b.qjsd_object_keys(_checked, value.livePtr));

  /// Parses JSON text. Throws [JsException] on a syntax error.
  JsValue parseJson(String json) => using((Arena arena) {
    final Pointer<Utf8> src = json.toNativeUtf8(allocator: arena);
    return _wrap(b.qjsd_json_parse(_checked, src.cast(), src.length));
  });

  /// `JSON.stringify`; `null` when the value serializes to `undefined`.
  String? stringifyJson(JsValue value) => QuickJsValueCodec.withDisposed(
    _wrap(b.qjsd_json_stringify(_checked, value.livePtr)),
    QuickJsValueCodec.stringOrNull,
  );

  /// Calls [function] with [args] (borrowed; not consumed).
  JsValue call(JsValue function, {JsValue? thisValue, List<JsValue> args = const <JsValue>[]}) {
    return using((Arena arena) {
      final Pointer<Pointer<b.QjsdValue>> argv = arena<Pointer<b.QjsdValue>>(args.isEmpty ? 1 : args.length);
      for (var i = 0; i < args.length; i++) {
        argv[i] = args[i].livePtr;
      }
      return _wrap(b.qjsd_call(_checked, function.livePtr, thisValue?.livePtr ?? nullptr, args.length, argv));
    });
  }

  /// A JS function that calls [function] on this isolate.
  JsValue newHostFunction(String name, JsHostFunction function, {int length = 0}) {
    final int id = _nextHostId++;
    _hostFunctions[id] = function;
    return using((Arena arena) {
      try {
        return _wrap(b.qjsd_new_host_function(_checked, name.toNativeUtf8(allocator: arena).cast(), length, id));
      } on Object {
        _hostFunctions.remove(id);
        rethrow;
      }
    });
  }

  /// A new pending promise with its resolving functions.
  JsPromiseCapability newPromise() {
    return using((Arena arena) {
      final Pointer<Pointer<b.QjsdValue>> resolve = arena<Pointer<b.QjsdValue>>();
      final Pointer<Pointer<b.QjsdValue>> reject = arena<Pointer<b.QjsdValue>>();
      final JsValue promise = _wrap(b.qjsd_new_promise(_checked, resolve, reject));
      return JsPromiseCapability(promise, JsValue.owned(this, resolve.value), JsValue.owned(this, reject.value));
    });
  }

  JsPromiseState promiseState(JsValue value) =>
      JsPromiseState.values[b.qjsd_promise_state(_checked, value.livePtr) + 1];

  /// The settled value or rejection reason of a promise.
  JsValue promiseResult(JsValue value) => _wrap(b.qjsd_promise_result(_checked, value.livePtr));

  /// Takes the pending exception as a [JsException].
  JsException takeException() {
    final Pointer<b.JSContext> ctx = _checked;
    final Pointer<b.QjsdValue> raw = b.qjsd_get_exception(ctx);
    if (raw == nullptr) {
      return JsException(name: 'InternalError', message: 'out of memory', kind: JsErrorKind.outOfMemory);
    }
    if (_describingException) {
      b.qjsd_value_free(ctx, raw);
      return JsException(name: 'Error', message: 'exception thrown while describing exception');
    }
    final JsInterruptReason reason = runtime.interruptReason;
    final bool memoryLimitHit = runtime.memoryLimitHit;
    final uncatchable = b.qjsd_is_uncatchable(raw) != 0;
    // Describing the error may invoke user getters or `toString()`. Keep a
    // bounded deadline and memory cap so hostile getters cannot hang or OOM
    // the worker, then restore the caller's configured limits. Never extend a
    // deadline that has already expired.
    final int? limit = runtime._memoryLimit;
    final int deadline = runtime._deadline;
    final int now = b.qjsd_now_ns();
    final bool deadlineExpired = deadline > 0 && now >= deadline;
    final int maxDescribeDeadline = now + _exceptionDescribeTimeoutNs;
    final describeDeadline = deadline > 0 && deadline < maxDescribeDeadline ? deadline : maxDescribeDeadline;
    final int describeMemoryLimit = limit ?? (runtime.allocatedBytes + _exceptionDescribeDefaultMemoryCap);
    b.qjsd_runtime_set_memory_limit(runtime._ptr, describeMemoryLimit);
    b.qjsd_runtime_set_deadline(runtime._ptr, describeDeadline);
    _describingException = true;
    final exception = JsValue.owned(this, raw);
    try {
      return JsException.describe(
        this,
        exception,
        interruptReason: reason,
        uncatchable: uncatchable,
        memoryLimitHit: memoryLimitHit,
        deadlineExpired: deadlineExpired,
      );
    } finally {
      exception.dispose();
      _describingException = false;
      if (reason == JsInterruptReason.none && !memoryLimitHit) {
        b.qjsd_runtime_clear_interrupt(runtime._ptr);
      }
      b.qjsd_runtime_set_memory_limit(runtime._ptr, limit ?? -1);
      b.qjsd_runtime_set_deadline(runtime._ptr, deadline);
    }
  }

  /// Frees every owned value, then the context. Idempotent.
  void dispose() {
    if (_ptr == nullptr) return;
    for (final JsValue v in _owned.toList()) {
      v.dispose();
    }
    _hostFunctions.clear();
    b.qjsd_context_free(_ptr);
    runtime._contexts.remove(_ptr.address);
    _ptr = nullptr;
  }

  Pointer<b.JSContext> get _checked {
    if (_ptr == nullptr) throw StateError('JsContext has been disposed');
    return _ptr;
  }

  /// Takes ownership of a returned box, throwing for exceptions.
  JsValue _wrap(Pointer<b.QjsdValue> raw) {
    if (raw == nullptr) {
      throw JsException(name: 'InternalError', message: 'out of memory', kind: JsErrorKind.outOfMemory);
    }
    if (b.qjsd_value_kind(_ptr, raw) == b.QJSD_KIND_EXCEPTION) {
      b.qjsd_value_free(_ptr, raw);
      throw takeException();
    }
    return JsValue.owned(this, raw);
  }
}
