// ignore_for_file: avoid_dynamic_calls
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:wasm_runner/wasm_runner.dart';

// ---------------------------------------------------------------------------
// Browser WebAssembly API bindings via dart:js_interop
// ---------------------------------------------------------------------------

@JS('WebAssembly.compile')
external JSPromise<JSObject> _wasmCompile(JSAny bytes);

@JS('WebAssembly.instantiate')
external JSPromise<JSObject> _wasmInstantiateModule(JSObject module, JSObject imports);

@JS('eval')
external JSAny _jsEval(JSString code);

@JS()
extension type _WasmInstance._(JSObject _) implements JSObject {
  external JSObject get exports;
}

@JS()
extension type _WasmMemory._(JSObject _) implements JSObject {
  external JSArrayBuffer get buffer;
}

// ---------------------------------------------------------------------------
// Variable-arity JS wrapper factory
// ---------------------------------------------------------------------------

/// A JS function `(bridge) => function() { return bridge(arguments); }`.
///
/// dart2js's `.toJS` creates fixed-arity JS functions matching the Dart
/// function's parameter count. But WASM imports call with their exact declared
/// arity, causing a mismatch when using a 12-param Dart wrapper. This factory
/// creates a variable-arity JS function that captures the Dart bridge and
/// forwards all `arguments` as a JS array.
final JSFunction _varArgsFactory = _jsEval(
  '(function(bridge) { return function() { return bridge(Array.prototype.slice.call(arguments)); }; })'.toJS,
) as JSFunction;

/// Invokes `Reflect.apply(fn, undefined, args)` and catches JS exceptions
/// inside JS so `WebAssembly.RuntimeError` traps are classified reliably on
/// both dart2js and dart2wasm without runtime type checks on JS interop types.
final JSFunction _callTrapSafeFn = _jsEval(
  '(function(fn, args) { '
          'try { return { ok: true, value: Reflect.apply(fn, undefined, args) }; } '
          'catch (e) { return { ok: false, isTrap: typeof WebAssembly !== "undefined" && e instanceof WebAssembly.RuntimeError, message: String(e), error: e }; } '
          '})'
      .toJS,
) as JSFunction;

// ---------------------------------------------------------------------------
// Helper: convert nested Dart import map to JS object tree
// ---------------------------------------------------------------------------

JSObject _buildImportObject(Map<String, Map<String, Function>> imports) {
  final outer = JSObject();
  for (final MapEntry<String, Map<String, Function>> moduleEntry in imports.entries) {
    final inner = JSObject();
    for (final MapEntry<String, Function> fnEntry in moduleEntry.value.entries) {
      final Function dartFn = fnEntry.value;
      // Create a 1-arg Dart bridge that receives a JS array of args.
      final JSExportedDartFunction dartBridge = (JSArray<JSAny?> jsArgs) {
        final int count = jsArgs.length;
        final dartArgs = <Object?>[
          for (var idx = 0; idx < count; idx++) _jsToValue(jsArgs[idx]),
        ];
        final Object? result = Function.apply(dartFn, dartArgs);
        return _valueToJs(result is Future ? null : result);
      }.toJS;
      // Wrap in a variable-arity JS function via the factory.
      final jsFn = _varArgsFactory.callAsFunction(null, dartBridge)! as JSFunction;
      inner.setProperty(fnEntry.key.toJS, jsFn);
    }
    outer.setProperty(moduleEntry.key.toJS, inner);
  }
  return outer;
}

const double _maxSafeJsInt = 9007199254740991.0;

Object? _jsToValue(JSAny? v) {
  if (v == null || v.isUndefinedOrNull) return null;
  final Object? dart = v.dartify();
  // JS numbers are always doubles. Convert finite safe integer-valued doubles
  // to int because host import functions expect int parameters.
  if (dart is double && dart.isFinite && dart.abs() <= _maxSafeJsInt) {
    final int asInt = dart.toInt();
    if (dart == asInt.toDouble()) return asInt;
  }
  return dart;
}

JSAny? _valueToJs(Object? v) {
  if (v == null) return null;
  if (v is int) return v.toJS;
  if (v is double) return v.toJS;
  if (v is bool) return v.toJS;
  return null;
}

// ---------------------------------------------------------------------------
// WebWasmRunner implementation
// ---------------------------------------------------------------------------

class WebWasmRunner implements WasmRunner {
  WebWasmRunner._(this._exports, this._memBytes);

  final JSObject _exports;
  Uint8List _memBytes;
  bool _disposed = false;

  static Future<WebWasmRunner> fromBytes(
    Uint8List wasmBytes, {
    Map<String, Map<String, Function>> imports = const <String, Map<String, Function>>{},
  }) async {
    try {
      // Slice subviews into a tight Uint8List so WebAssembly.compile only sees
      // the requested byte range, not the entire backing buffer.
      final JSUint8Array jsBytes = Uint8List.fromList(wasmBytes).toJS;
      final JSObject module = await _wasmCompile(jsBytes).toDart;
      final JSObject importObj = _buildImportObject(imports);
      final JSObject result = await _wasmInstantiateModule(module, importObj).toDart;

      final instance = result as _WasmInstance;
      final JSObject exports = instance.exports;
      final Uint8List memView = _readMemoryView(exports);

      return WebWasmRunner._(exports, memView);
    } on WasmRuntimeException {
      rethrow;
    } on WasmTrapException {
      rethrow;
    } on Object catch (e, st) {
      throw WasmRuntimeException(
        'Failed to instantiate WASM module: $e',
        cause: e,
        stackTrace: st,
      );
    }
  }

  static Uint8List _readMemoryView(JSObject exports) {
    final JSAny? memJs = exports.getProperty('memory'.toJS);
    if (memJs == null || memJs.isUndefinedOrNull) return Uint8List(0);
    return Uint8List.view((memJs as _WasmMemory).buffer.toDart);
  }

  void _checkNotDisposed() {
    if (_disposed) throw const WasmRuntimeException('Runner is disposed');
  }

  void _refreshMemory() {
    _memBytes = _readMemoryView(_exports);
  }

  @override
  dynamic call(String name, List<Object?> args) {
    _checkNotDisposed();
    final JSAny? fn = _exports.getProperty(name.toJS);
    if (fn == null || fn.isUndefinedOrNull) {
      throw WasmRuntimeException('WASM export not found: $name');
    }
    final JSArray<JSAny?> jsArgs = <JSAny?>[
      for (final Object? arg in args) _valueToJs(arg),
    ].toJS;
    final outcome = _callTrapSafeFn.callAsFunction(null, fn as JSFunction, jsArgs)! as JSObject;
    final bool ok = (outcome.getProperty('ok'.toJS)! as JSBoolean).toDart;
    if (ok) {
      return _jsToValue(outcome.getProperty('value'.toJS));
    }
    final bool isTrap = (outcome.getProperty('isTrap'.toJS)! as JSBoolean).toDart;
    final String message = (outcome.getProperty('message'.toJS)! as JSString).toDart;
    final Object? cause = outcome.getProperty('error'.toJS);
    if (isTrap) {
      throw WasmTrapException('calling "$name": $message', cause: cause);
    }
    throw WasmRuntimeException('calling "$name": $message', cause: cause);
  }

  @override
  Uint8List readMemory(int offset, int length) {
    _checkNotDisposed();
    _refreshMemory();
    final int size = _memBytes.length;
    if (offset < 0 || length < 0 || offset > size || length > size - offset) {
      throw WasmRuntimeException(
        'readMemory($offset, $length): out of bounds ($size bytes)',
      );
    }
    if (length == 0) return Uint8List(0);
    return Uint8List.fromList(_memBytes.sublist(offset, offset + length));
  }

  @override
  void writeMemory(int offset, Uint8List bytes) {
    _checkNotDisposed();
    _refreshMemory();
    final int size = _memBytes.length;
    if (offset < 0 || offset > size || bytes.length > size - offset) {
      throw WasmRuntimeException(
        'writeMemory($offset, ${bytes.length}): out of bounds ($size bytes)',
      );
    }
    if (bytes.isEmpty) return;
    _memBytes.setRange(offset, offset + bytes.length, bytes);
  }

  @override
  int get memorySize {
    _checkNotDisposed();
    _refreshMemory();
    return _memBytes.length;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _memBytes = Uint8List(0);
  }
}
