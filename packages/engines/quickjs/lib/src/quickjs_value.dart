import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:quickjs/src/quickjs_api.dart';
import 'package:quickjs/src/quickjs_bindings_generated.dart' as b;

/// Kinds of JS value.
enum JsValueKind {
  undefined,
  nullValue,
  boolean,
  integer,
  float,
  string,
  symbol,
  bigInt,
  object,
  array,
  function,
  arrayBuffer,
  typedArray,
  promise,
  error,
  exception,
  other,
}

/// A reference to a JS value.
///
/// Owned values must be [dispose]d (or are freed with their context).
/// Borrowed values (host function arguments) are valid only during the call
/// and ignore [dispose].
final class JsValue {
  JsValue.owned(this.context, this._ptr) : _isOwned = true {
    context.trackOwnedValue(this);
  }

  JsValue.borrowed(this.context, this._ptr) : _isOwned = false;

  final JsContext context;
  Pointer<b.QjsdValue> _ptr;
  final bool _isOwned;

  bool get isDisposed => _ptr == nullptr;

  JsValueKind get kind => JsValueKind.values[b.qjsd_value_kind(context.nativePtr, livePtr)];

  /// A new owned reference to the same value.
  JsValue dup() => context.wrapNativeValue(b.qjsd_value_dup(context.nativePtr, livePtr));

  /// JS `String(value)`. Throws [JsException] if conversion throws.
  String toDartString() {
    final Pointer<Size> len = calloc<Size>();
    try {
      final Pointer<Char> s = b.qjsd_to_cstring(context.nativePtr, livePtr, len);
      if (s == nullptr) throw context.takeException();
      try {
        return utf8.decode(s.cast<Uint8>().asTypedList(len.value), allowMalformed: true);
      } finally {
        b.qjsd_free_cstring(context.rawNativePtr, s);
      }
    } finally {
      calloc.free(len);
    }
  }

  /// JS `Number(value)`.
  double toDouble() {
    final Pointer<Double> out = calloc<Double>();
    try {
      if (b.qjsd_to_float64(context.nativePtr, livePtr, out) < 0) throw context.takeException();
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  /// A copy of an `ArrayBuffer`'s or typed array's bytes, or `null`.
  Uint8List? bytes() {
    final Pointer<Size> len = calloc<Size>();
    try {
      final Pointer<Uint8> data = b.qjsd_get_bytes(context.nativePtr, livePtr, len);
      if (data == nullptr) {
        return kind == JsValueKind.arrayBuffer || kind == JsValueKind.typedArray ? Uint8List(0) : null;
      }
      return Uint8List.fromList(data.asTypedList(len.value));
    } finally {
      calloc.free(len);
    }
  }

  /// The `length` property.
  int get length {
    final int len = b.qjsd_get_length(context.nativePtr, livePtr);
    if (len < 0) throw context.takeException();
    return len;
  }

  JsValue getProperty(String name) => using(
    (Arena a) => context.wrapNativeValue(
      b.qjsd_get_property(context.nativePtr, livePtr, name.toNativeUtf8(allocator: a).cast()),
    ),
  );

  JsValue getIndex(int index) => context.wrapNativeValue(b.qjsd_get_index(context.nativePtr, livePtr, index));

  /// Sets a property, consuming [value].
  void setProperty(String name, JsValue value) {
    final Pointer<b.JSContext> ctx = context.nativePtr;
    final Pointer<b.QjsdValue> obj = livePtr;
    if (!identical(value.context, context)) {
      throw ArgumentError.value(value, 'value', 'belongs to a different JsContext');
    }
    final int rc = using((Arena a) {
      final Pointer<Char> key = name.toNativeUtf8(allocator: a).cast();
      final Pointer<b.QjsdValue> v = value.detachNative();
      return b.qjsd_set_property(ctx, obj, key, v);
    });
    if (rc < 0) throw context.takeException();
  }

  /// Sets an element, consuming [value].
  void setIndex(int index, JsValue value) {
    final Pointer<b.JSContext> ctx = context.nativePtr;
    final Pointer<b.QjsdValue> obj = livePtr;
    if (!identical(value.context, context)) {
      throw ArgumentError.value(value, 'value', 'belongs to a different JsContext');
    }
    final Pointer<b.QjsdValue> v = value.detachNative();
    if (b.qjsd_set_index(ctx, obj, index, v) < 0) throw context.takeException();
  }

  /// Frees an owned value. Idempotent; a no-op for borrowed values.
  void dispose() {
    if (!_isOwned || _ptr == nullptr) return;
    if (!context.isDisposed) b.qjsd_value_free(context.rawNativePtr, _ptr);
    context.untrackOwnedValue(this);
    _ptr = nullptr;
  }

  Pointer<b.QjsdValue> get livePtr {
    if (_ptr == nullptr) throw StateError('JsValue has been disposed or is no longer borrowed');
    return _ptr;
  }

  /// Hands this value's box to the engine (borrowed values are duplicated).
  Pointer<b.QjsdValue> detachNative() {
    if (!_isOwned) {
      final Pointer<b.QjsdValue> copy = b.qjsd_value_dup(context.nativePtr, livePtr);
      if (copy == nullptr) {
        throw JsException(name: 'InternalError', message: 'out of memory', kind: JsErrorKind.outOfMemory);
      }
      return copy;
    }
    final Pointer<b.QjsdValue> p = livePtr;
    context.untrackOwnedValue(this);
    _ptr = nullptr;
    return p;
  }

  void invalidateBorrowed() => _ptr = nullptr;
}
