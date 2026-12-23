// ignore_for_file: avoid_dynamic_calls
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:typed_data' show Uint8List;

import 'package:ffi/ffi.dart' show Arena, Utf8, Utf8Pointer, malloc, using;
import 'package:wasm3/src/wasm3_bindings.dart';
import 'package:wasm3/src/wasm3_bindings_generated.dart';
import 'package:wasm3/src/wasm3_import_section.dart';
import 'package:wasm3/src/wasm3_trampolines.dart';
import 'package:wasm_runner/wasm_runner.dart';

export 'package:wasm3/src/wasm3_bindings.dart' show WasmRuntimeException, WasmTrapException;

/// Native WASM runner backed by the wasm3 interpreter.
///
/// wasm3 is a pure C interpreter with **no signal handlers** — traps propagate
/// via return values, making it safe to coexist with JNI (no VEH conflicts).
///
/// The wasm3 library is compiled from vendored source via `native_toolchain_c`
/// (see `hook/build.dart`).
class Wasm3Runner implements WasmRunner {
  Wasm3Runner._({
    required this._bindings,
    required this._environment,
    required this._runtime,
    required this._module,
    required this._wasmBuf,
    required this._callable,
    required this._callbackIds,
    required this._trapBuffer,
  });

  final Wasm3Bindings _bindings;
  final ffi.Pointer<M3Environment> _environment;
  final ffi.Pointer<M3Runtime> _runtime;
  // Module is owned by the runtime after loading — kept for reference only.
  // ignore: unused_field
  final ffi.Pointer<M3Module> _module;
  // wasm3 requires the WASM bytes to remain valid for the module's lifetime.
  final ffi.Pointer<ffi.Uint8> _wasmBuf;
  // Single NativeCallable shared by all host import callbacks.
  final ffi.NativeCallable<M3RawCallFn> _callable;
  // IDs registered in Wasm3Trampolines for this runner instance.
  final Set<int> _callbackIds;
  // Owns native trap strings returned from host callbacks until `call` unwinds.
  final Wasm3TrapBuffer _trapBuffer;

  /// Default linear memory limit per runtime (64 MiB = 1024 WASM pages).
  static const int defaultMemoryLimit = 64 * 1024 * 1024;

  int _callDepth = 0;
  bool _disposed = false;
  bool _disposePending = false;
  bool _nativeFreed = false;

  // ---------------------------------------------------------------------------
  // Factory
  // ---------------------------------------------------------------------------

  /// Create a runner from raw WASM bytes.
  ///
  /// [imports] maps `module → name → Dart function`. Functions receive
  /// positional `int`/`double` args matching the WASM signature and should
  /// return `int`, `double`, or `null`.
  ///
  /// [stackSize] is the wasm3 interpreter stack size in bytes (default 64 KB).
  /// [memoryLimit] caps WASM linear memory in bytes (default 64 MiB).
  static Future<Wasm3Runner> fromBytes(
    Uint8List wasmBytes, {
    Map<String, Map<String, Function>> imports = const <String, Map<String, Function>>{},
    void Function(String message)? onLog,
    int stackSize = 64 * 1024,
    int memoryLimit = defaultMemoryLimit,
  }) async {
    if (memoryLimit <= 0 || memoryLimit > 0xffffffff) {
      throw ArgumentError.value(memoryLimit, 'memoryLimit', 'must be between 1 and 0xffffffff bytes');
    }
    final bindings = Wasm3Bindings();
    final ffi.Pointer<M3Environment> env = bindings.newEnvironment();
    if (env == ffi.nullptr) {
      throw const WasmRuntimeException('m3_NewEnvironment failed');
    }

    ffi.Pointer<M3Runtime> rt = ffi.nullptr;
    ffi.Pointer<M3Module> mod = ffi.nullptr;
    var moduleLoaded = false;
    ffi.Pointer<ffi.Uint8> wasmBuf = ffi.nullptr;
    ffi.NativeCallable<M3RawCallFn>? callable;
    final callbackIds = <int>{};
    final trapBuffer = Wasm3TrapBuffer();

    try {
      rt = bindings.newRuntime(env, stackSize);
      if (rt == ffi.nullptr) {
        throw const WasmRuntimeException('m3_NewRuntime failed');
      }
      bindings.setMemoryLimit(rt, memoryLimit);

      // Copy WASM bytes into a native buffer. wasm3 requires the buffer to
      // remain valid for the lifetime of the module.
      wasmBuf = Wasm3Bindings.allocBytes(wasmBytes);

      // Parse module.
      mod = using((Arena arena) {
        final ffi.Pointer<ffi.Pointer<M3Module>> moduleOut = arena<ffi.Pointer<M3Module>>();
        Wasm3Bindings.checkResult(
          bindings.parseModule(env, moduleOut, wasmBuf, wasmBytes.length),
          context: 'm3_ParseModule',
        );
        return moduleOut.value;
      });
      if (mod == ffi.nullptr) {
        throw const WasmRuntimeException('m3_ParseModule returned null module');
      }

      // Load module into runtime (transfers ownership on success).
      Wasm3Bindings.checkResult(
        bindings.loadModule(rt, mod),
        context: 'm3_LoadModule',
      );
      moduleLoaded = true;

      // Create the shared NativeCallable for all host import callbacks.
      callable = ffi.NativeCallable<M3RawCallFn>.isolateLocal(Wasm3Trampolines.rawCallback);

      // Link host function imports. wasm3 doesn't support wildcard linking, so
      // we parse the WASM import section to enumerate function imports, then
      // link stubs for unmatched ones and Dart functions for matched ones.
      final List<({String module, String name})> wasmImports = parseWasmImportSection(wasmBytes);

      for (final (:String module, :String name) in wasmImports) {
        final Function? dartFn = imports[module]?[name];
        final int id = Wasm3Trampolines.register(
          Wasm3CallbackEntry(
            fn: dartFn,
            onLog: onLog,
            name: '$module::$name',
            trapBuffer: trapBuffer,
          ),
        );
        callbackIds.add(id);

        using((Arena arena) {
          final ffi.Pointer<ffi.Char> modNamePtr = _allocString(module, arena);
          final ffi.Pointer<ffi.Char> fnNamePtr = _allocString(name, arena);
          Wasm3Bindings.checkResult(
            bindings.linkRawFunctionEx(
              mod,
              modNamePtr,
              fnNamePtr,
              ffi.nullptr.cast(), // wildcard signature
              callable!.nativeFunction,
              ffi.Pointer<ffi.Void>.fromAddress(id),
            ),
            context: 'linking "$module::$name"',
          );
        });
      }

      return Wasm3Runner._(
        bindings: bindings,
        environment: env,
        runtime: rt,
        module: mod,
        wasmBuf: wasmBuf,
        callable: callable,
        callbackIds: callbackIds,
        trapBuffer: trapBuffer,
      );
    } on Object {
      Wasm3Trampolines.unregisterAll(callbackIds);
      trapBuffer.clear();
      callable?.close();
      if (!moduleLoaded && mod != ffi.nullptr) {
        bindings.freeModule(mod);
      }
      if (rt != ffi.nullptr) {
        bindings.freeRuntime(rt);
      }
      bindings.freeEnvironment(env);
      if (wasmBuf != ffi.nullptr) {
        malloc.free(wasmBuf);
      }
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // Public API
  // ---------------------------------------------------------------------------

  @override
  dynamic call(String name, List<Object?> args) {
    _checkNotDisposed();

    final ffi.Pointer<M3Function> func = using((Arena arena) {
      final ffi.Pointer<ffi.Pointer<M3Function>> funcOut = arena<ffi.Pointer<M3Function>>();
      final ffi.Pointer<ffi.Char> namePtr = _allocString(name, arena);
      Wasm3Bindings.checkResult(
        _bindings.findFunction(funcOut, _runtime, namePtr),
        context: 'finding export "$name"',
      );
      return funcOut.value;
    });

    final int expectedArgs = _bindings.getArgCount(func);
    if (args.length != expectedArgs) {
      throw WasmRuntimeException(
        'calling "$name": expected $expectedArgs arguments, got ${args.length}',
      );
    }

    _callDepth++;
    try {
      using((Arena arena) {
        final ffi.Pointer<ffi.Pointer<ffi.Void>> argPtrs = arena<ffi.Pointer<ffi.Void>>(
          args.isEmpty ? 1 : args.length,
        );

        for (var i = 0; i < args.length; i++) {
          final Object? arg = args[i];
          if (arg is! num) {
            throw WasmRuntimeException(
              'calling "$name": argument $i must be int or double, got ${arg.runtimeType}',
            );
          }
          final M3ValueType type = _bindings.getArgType(func, i);
          switch (type) {
            case M3ValueType.c_m3Type_i32:
              if (arg is double && !arg.isFinite) {
                throw WasmRuntimeException('calling "$name": argument $i is not a finite integer');
              }
              final ffi.Pointer<ffi.Int32> slot = arena<ffi.Int32>();
              slot.value = arg.toInt();
              (argPtrs + i).value = slot.cast();
            case M3ValueType.c_m3Type_i64:
              if (arg is double && !arg.isFinite) {
                throw WasmRuntimeException('calling "$name": argument $i is not a finite integer');
              }
              final ffi.Pointer<ffi.Int64> slot = arena<ffi.Int64>();
              slot.value = arg.toInt();
              (argPtrs + i).value = slot.cast();
            case M3ValueType.c_m3Type_f32:
              final ffi.Pointer<ffi.Float> slot = arena<ffi.Float>();
              slot.value = arg.toDouble();
              (argPtrs + i).value = slot.cast();
            case M3ValueType.c_m3Type_f64:
              final ffi.Pointer<ffi.Double> slot = arena<ffi.Double>();
              slot.value = arg.toDouble();
              (argPtrs + i).value = slot.cast();
            default:
              throw WasmRuntimeException('calling "$name": unsupported argument type $type at index $i');
          }
        }

        final M3Result result = _bindings.call(func, args.length, argPtrs);
        if (result != ffi.nullptr) {
          if (_trapBuffer.matches(result)) {
            final String msg = result.cast<Utf8>().toDartString();
            throw WasmTrapException(
              'calling "$name": $msg',
              cause: _trapBuffer.lastCause,
              stackTrace: _trapBuffer.lastStackTrace,
            );
          }
          Wasm3Bindings.checkResult(result, context: 'calling "$name"');
        }
      });

      final int retCount = _bindings.getRetCount(func);
      if (retCount == 0) return null;

      final M3ValueType retType = _bindings.getRetType(func, 0);
      return _readResult(func, retType);
    } finally {
      _callDepth--;
      if (_callDepth == 0) {
        _trapBuffer.clear();
        if (_disposePending) {
          _releaseNativeResources();
        }
      }
    }
  }

  @override
  Uint8List readMemory(int offset, int length) {
    _checkNotDisposed();
    final int size = memorySize;
    if (offset < 0 || length < 0 || offset > size || length > size - offset) {
      throw WasmRuntimeException(
        'readMemory($offset, $length): out of bounds ($size bytes)',
      );
    }
    if (length == 0) return Uint8List(0);
    return using((Arena arena) {
      final ffi.Pointer<ffi.Uint32> sizeOut = arena<ffi.Uint32>();
      final ffi.Pointer<ffi.Uint8> mem = _bindings.getMemory(_runtime, sizeOut);
      if (mem == ffi.nullptr) {
        throw const WasmRuntimeException('readMemory: WASM linear memory is not allocated');
      }
      return Uint8List.fromList(mem.asTypedList(size).sublist(offset, offset + length));
    });
  }

  @override
  void writeMemory(int offset, Uint8List bytes) {
    _checkNotDisposed();
    final int size = memorySize;
    if (offset < 0 || lengthOutOfBounds(offset, bytes.length, size)) {
      throw WasmRuntimeException(
        'writeMemory($offset, ${bytes.length}): out of bounds ($size bytes)',
      );
    }
    if (bytes.isEmpty) return;
    using((Arena arena) {
      final ffi.Pointer<ffi.Uint32> sizeOut = arena<ffi.Uint32>();
      final ffi.Pointer<ffi.Uint8> mem = _bindings.getMemory(_runtime, sizeOut);
      if (mem == ffi.nullptr) {
        throw const WasmRuntimeException('writeMemory: WASM linear memory is not allocated');
      }
      mem.asTypedList(size).setRange(offset, offset + bytes.length, bytes);
    });
  }

  static bool lengthOutOfBounds(int offset, int length, int size) =>
      length < 0 || offset > size || length > size - offset;

  @override
  int get memorySize {
    _checkNotDisposed();
    return _bindings.getMemorySize(_runtime);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_callDepth > 0) {
      _disposePending = true;
      return;
    }
    _releaseNativeResources();
  }

  void _releaseNativeResources() {
    if (_nativeFreed) return;
    _nativeFreed = true;
    _disposePending = false;

    Wasm3Trampolines.unregisterAll(_callbackIds);
    _trapBuffer.clear();

    _callable.close();
    // Runtime owns the module — freeRuntime frees both.
    _bindings.freeRuntime(_runtime);
    _bindings.freeEnvironment(_environment);
    malloc.free(_wasmBuf);
  }

  // ---------------------------------------------------------------------------
  // Private helpers
  // ---------------------------------------------------------------------------

  void _checkNotDisposed() {
    if (_disposed) throw const WasmRuntimeException('Runner is disposed');
  }

  static ffi.Pointer<ffi.Char> _allocString(String s, Arena arena) {
    final List<int> encoded = utf8.encode(s);
    final ffi.Pointer<ffi.Uint8> buf = arena<ffi.Uint8>(encoded.length + 1);
    buf.asTypedList(encoded.length).setAll(0, encoded);
    buf[encoded.length] = 0;
    return buf.cast<ffi.Char>();
  }

  /// Read a single return value from a function after m3_Call.
  Object? _readResult(ffi.Pointer<M3Function> func, M3ValueType retType) {
    return using((Arena arena) {
      final ffi.Pointer<ffi.Pointer<ffi.Void>> retPtrs = arena<ffi.Pointer<ffi.Void>>();
      switch (retType) {
        case M3ValueType.c_m3Type_i32:
          final ffi.Pointer<ffi.Int32> slot = arena<ffi.Int32>();
          retPtrs.value = slot.cast();
          Wasm3Bindings.checkResult(_bindings.getResults(func, 1, retPtrs), context: 'm3_GetResults');
          return slot.value;
        case M3ValueType.c_m3Type_i64:
          final ffi.Pointer<ffi.Int64> slot = arena<ffi.Int64>();
          retPtrs.value = slot.cast();
          Wasm3Bindings.checkResult(_bindings.getResults(func, 1, retPtrs), context: 'm3_GetResults');
          return slot.value;
        case M3ValueType.c_m3Type_f32:
          final ffi.Pointer<ffi.Float> slot = arena<ffi.Float>();
          retPtrs.value = slot.cast();
          Wasm3Bindings.checkResult(_bindings.getResults(func, 1, retPtrs), context: 'm3_GetResults');
          return slot.value;
        case M3ValueType.c_m3Type_f64:
          final ffi.Pointer<ffi.Double> slot = arena<ffi.Double>();
          retPtrs.value = slot.cast();
          Wasm3Bindings.checkResult(_bindings.getResults(func, 1, retPtrs), context: 'm3_GetResults');
          return slot.value;
        default:
          return null;
      }
    });
  }
}
