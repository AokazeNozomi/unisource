import 'dart:typed_data';

import 'package:quickjs/src/quickjs_api.dart';

/// A JS value has no Dart data representation.
final class JsConversionException implements Exception {
  const JsConversionException(this.message);

  final String message;

  @override
  String toString() => 'JsConversionException: $message';
}

/// [JsContext.toDart] exceeded its conversion budget ([limit] units).
final class JsConversionBudgetExceeded extends JsConversionException {
  const JsConversionBudgetExceeded(this.limit)
    : super('JS value exceeds the conversion budget of $limit units (sparse array or shared nodes)');

  /// The budget that was exceeded.
  final int limit;
}

/// Units left for one [QuickJsValueCodec.toDart] call; `null` limit = unbounded.
final class JsConversionBudget {
  JsConversionBudget(this.limit) : _remaining = limit;

  final int? limit;
  int? _remaining;

  void spend(int units) {
    final int? left = _remaining;
    if (left == null) return;
    if (units > left) throw JsConversionBudgetExceeded(limit!);
    _remaining = left - units;
  }
}

/// Converts between JSON-like Dart values and QuickJS [JsValue] trees.
abstract final class QuickJsValueCodec {
  /// Converts a JSON-like Dart value to an owned [JsValue] in [context].
  static JsValue fromDart(JsContext context, Object? value) {
    switch (value) {
      case null:
        return context.nullValue();
      case final JsValue v:
        return v.dup();
      case final bool v:
        return context.boolean(v);
      case final num v:
        return context.number(v);
      case final String v:
        return context.string(v);
      case final Uint8List v:
        return context.uint8Array(v);
      case final List<Object?> list:
        final JsValue arr = context.array();
        try {
          for (var i = 0; i < list.length; i++) {
            arr.setIndex(i, fromDart(context, list[i]));
          }
        } on Object {
          arr.dispose();
          rethrow;
        }
        return arr;
      case final Map<Object?, Object?> map:
        final JsValue obj = context.object();
        try {
          for (final MapEntry<Object?, Object?> e in map.entries) {
            obj.setProperty(e.key! as String, fromDart(context, e.value));
          }
        } on Object {
          obj.dispose();
          rethrow;
        }
        return obj;
      default:
        throw ArgumentError.value(value, 'value', 'cannot be converted to JS');
    }
  }

  /// Converts a [JsValue] to JSON-like Dart data within [maxDepth] and
  /// [maxUnits] (defaults to `context.runtime.memoryLimit`).
  static Object? toDart(
    JsContext context,
    JsValue value, {
    int maxDepth = 64,
    int? maxUnits,
  }) {
    final int? limit = maxUnits ?? context.runtime.memoryLimit;
    return convertNode(context, value, maxDepth, JsConversionBudget(limit));
  }

  static Object? convertNode(
    JsContext context,
    JsValue value,
    int maxDepth,
    JsConversionBudget budget,
  ) {
    if (maxDepth < 0) throw const JsConversionException('JS value nests too deeply to convert');
    switch (value.kind) {
      case JsValueKind.undefined || JsValueKind.nullValue:
        return null;
      case JsValueKind.boolean:
        return context.valueToBool(value);
      case JsValueKind.integer:
        return value.toDouble().toInt();
      case JsValueKind.float:
        return value.toDouble();
      case JsValueKind.string:
      case JsValueKind.bigInt:
        final String s = value.toDartString();
        budget.spend(s.length);
        return value.kind == JsValueKind.bigInt ? BigInt.parse(s) : s;
      case JsValueKind.arrayBuffer || JsValueKind.typedArray:
        final Uint8List? bytes = value.bytes();
        budget.spend(bytes?.length ?? 0);
        return bytes;
      case JsValueKind.array:
        final int length = value.length;
        budget.spend(length);
        return <Object?>[
          for (var i = 0; i < length; i++)
            withDisposed(value.getIndex(i), (JsValue v) => convertNode(context, v, maxDepth - 1, budget)),
        ];
      case JsValueKind.error:
        return <String, Object?>{
          'name': withDisposed(value.getProperty('name'), stringOrNull),
          'message': withDisposed(value.getProperty('message'), stringOrNull),
          'stack': withDisposed(value.getProperty('stack'), stringOrNull),
        };
      case JsValueKind.object:
        final List<String> keys = withDisposed(
          context.objectKeys(value),
          (JsValue k) => <String>[for (var i = 0; i < k.length; i++) withDisposed(k.getIndex(i), readString)],
        );
        budget.spend(keys.length);
        for (final key in keys) {
          budget.spend(key.length);
        }
        return <String, Object?>{
          for (final String key in keys)
            key: withDisposed(value.getProperty(key), (JsValue v) => convertNode(context, v, maxDepth - 1, budget)),
        };
      case JsValueKind.function ||
          JsValueKind.symbol ||
          JsValueKind.promise ||
          JsValueKind.exception ||
          JsValueKind.other:
        throw JsConversionException('A JS ${value.kind.name} cannot be converted to Dart');
    }
  }

  static String readString(JsValue v) => v.toDartString();

  static String? stringOrNull(JsValue v) =>
      v.kind == JsValueKind.undefined || v.kind == JsValueKind.nullValue ? null : v.toDartString();

  static T withDisposed<T>(JsValue v, T Function(JsValue) body) {
    try {
      return body(v);
    } finally {
      v.dispose();
    }
  }
}
