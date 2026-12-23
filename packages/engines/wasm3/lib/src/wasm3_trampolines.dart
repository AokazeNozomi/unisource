import 'dart:ffi' as ffi;

import 'package:ffi/ffi.dart' show calloc;
import 'package:wasm3/src/wasm3_bindings.dart';
import 'package:wasm3/src/wasm3_bindings_generated.dart';

/// Owns native trap strings returned from host callbacks until `call` unwinds.
final class Wasm3TrapBuffer {
  final List<ffi.Pointer<ffi.Char>> _ptrs = <ffi.Pointer<ffi.Char>>[];
  int? _lastAddress;
  Object? lastCause;
  StackTrace? lastStackTrace;

  ffi.Pointer<ffi.Char> record(String message, {Object? cause, StackTrace? stackTrace}) {
    final ffi.Pointer<ffi.Char> ptr = Wasm3Bindings.allocString(message);
    _ptrs.add(ptr);
    _lastAddress = ptr.address;
    lastCause = cause;
    lastStackTrace = stackTrace;
    return ptr;
  }

  bool matches(M3Result result) => _lastAddress != null && result.address == _lastAddress;

  void clear() {
    for (final ffi.Pointer<ffi.Char> ptr in _ptrs) {
      calloc.free(ptr);
    }
    _ptrs.clear();
    _lastAddress = null;
    lastCause = null;
    lastStackTrace = null;
  }
}

/// Host import callback metadata stored in the per-isolate callback table.
final class Wasm3CallbackEntry {
  const Wasm3CallbackEntry({
    required this.fn,
    required this.onLog,
    required this.name,
    required this.trapBuffer,
  });

  final Function? fn;
  final void Function(String message)? onLog;
  final String name;
  final Wasm3TrapBuffer trapBuffer;
}

/// Shared `M3RawCall` trampoline and wasm3 stack-slot conversion helpers.
abstract final class Wasm3Trampolines {
  static final Map<int, Wasm3CallbackEntry> _callbackMap = <int, Wasm3CallbackEntry>{};
  static int _nextCallbackId = 1;

  static int register(Wasm3CallbackEntry entry) {
    final int id = _nextCallbackId++;
    _callbackMap[id] = entry;
    return id;
  }

  static void unregisterAll(Iterable<int> ids) {
    for (final id in ids) {
      _callbackMap.remove(id);
    }
  }

  /// Shared `M3RawCall` implementation dispatched via userdata callback ID.
  static ffi.Pointer<ffi.Void> rawCallback(
    ffi.Pointer<M3Runtime> runtime,
    ffi.Pointer<M3ImportContext> ctx,
    ffi.Pointer<ffi.Uint64> sp,
    ffi.Pointer<ffi.Void> mem,
  ) {
    final int id = ctx.ref.userdata.address;
    final Wasm3CallbackEntry? entry = _callbackMap[id];
    if (entry == null) return ffi.nullptr;

    final ffi.Pointer<M3Function> func = ctx.ref.function;
    final int retCount = m3_GetRetCount(func);
    final int argCount = m3_GetArgCount(func);

    try {
      if (entry.fn == null) {
        if (retCount > 0) {
          _writeDefaultReturn(sp, m3_GetRetType(func, 0));
        }
        return ffi.nullptr;
      }

      final dartArgs = <Object?>[
        for (var i = 0; i < argCount; i++) _readStackSlot(sp + retCount + i, m3_GetArgType(func, i)),
      ];

      final Object? result = Function.apply(entry.fn!, dartArgs);

      if (retCount > 0) {
        if (result is int) {
          _writeStackSlot(sp, result, m3_GetRetType(func, 0));
        } else if (result is double) {
          _writeStackSlotDouble(sp, result, m3_GetRetType(func, 0));
        } else {
          _writeDefaultReturn(sp, m3_GetRetType(func, 0));
        }
      }
      return ffi.nullptr;
    } on Object catch (e, st) {
      entry.onLog?.call(
        '[CB] ${e is Error ? 'error' : 'exception'} in host import '
        '${entry.name}: $e\n$st',
      );
      return entry.trapBuffer
          .record('[trap] host import ${entry.name} failed: $e', cause: e, stackTrace: st)
          .cast<ffi.Void>();
    }
  }

  static Object? _readStackSlot(ffi.Pointer<ffi.Uint64> slot, M3ValueType type) => switch (type) {
    M3ValueType.c_m3Type_i32 => slot.cast<ffi.Int32>().value,
    M3ValueType.c_m3Type_i64 => slot.cast<ffi.Int64>().value,
    M3ValueType.c_m3Type_f32 => slot.cast<ffi.Float>().value,
    M3ValueType.c_m3Type_f64 => slot.cast<ffi.Double>().value,
    _ => null,
  };

  static void _writeStackSlot(ffi.Pointer<ffi.Uint64> slot, int value, M3ValueType type) {
    switch (type) {
      case M3ValueType.c_m3Type_i64:
        slot.cast<ffi.Int64>().value = value;
      case M3ValueType.c_m3Type_f32:
        slot.cast<ffi.Float>().value = value.toDouble();
      case M3ValueType.c_m3Type_f64:
        slot.cast<ffi.Double>().value = value.toDouble();
      default:
        slot.cast<ffi.Int32>().value = value;
    }
  }

  static void _writeStackSlotDouble(ffi.Pointer<ffi.Uint64> slot, double value, M3ValueType type) {
    switch (type) {
      case M3ValueType.c_m3Type_f32:
        slot.cast<ffi.Float>().value = value;
      case M3ValueType.c_m3Type_i32:
        slot.cast<ffi.Int32>().value = value.toInt();
      case M3ValueType.c_m3Type_i64:
        slot.cast<ffi.Int64>().value = value.toInt();
      default:
        slot.cast<ffi.Double>().value = value;
    }
  }

  static void _writeDefaultReturn(ffi.Pointer<ffi.Uint64> sp, M3ValueType type) {
    switch (type) {
      case M3ValueType.c_m3Type_i64:
        sp.cast<ffi.Int64>().value = -1;
      case M3ValueType.c_m3Type_f32:
        sp.cast<ffi.Float>().value = -1.0;
      case M3ValueType.c_m3Type_f64:
        sp.cast<ffi.Double>().value = -1.0;
      default:
        sp.cast<ffi.Int32>().value = -1;
    }
  }
}
