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

/// Units left for one [QuickJsValueCodec.toDart] call.
final class JsConversionBudget {
  JsConversionBudget([int? limit]) : limit = limit ?? defaultMaxUnits, _remaining = limit ?? defaultMaxUnits;

  /// Default conversion budget when neither `maxUnits` nor
  /// `JsRuntime.memoryLimit` is configured.
  static const int defaultMaxUnits = 16 * 1024 * 1024;

  final int limit;
  int _remaining;

  void spend(int units) {
    if (units < 0) throw ArgumentError.value(units, 'units', 'must not be negative');
    if (units > _remaining) throw JsConversionBudgetExceeded(limit);
    _remaining -= units;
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
  /// [maxUnits] (defaults to `context.runtime.memoryLimit`, or
  /// [JsConversionBudget.defaultMaxUnits] when no memory limit is set).
  static Object? toDart(
    JsContext context,
    JsValue value, {
    int maxDepth = 64,
    int? maxUnits,
  }) {
    if (maxUnits != null && maxUnits < 0) {
      throw ArgumentError.value(maxUnits, 'maxUnits', 'must not be negative');
    }
    final int limit = maxUnits ?? context.runtime.memoryLimit ?? JsConversionBudget.defaultMaxUnits;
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
        budget.spend(3);
        final String? name = _readErrorField(value, 'name', budget);
        final String? message = _readErrorField(value, 'message', budget);
        final String? stack = _readErrorField(value, 'stack', budget);
        return <String, Object?>{
          'name': name,
          'message': message,
          'stack': stack,
        };
      case JsValueKind.object:
        final List<String> keys = withDisposed(
          context.objectKeys(value),
          (JsValue k) {
            final int count = k.length;
            budget.spend(count);
            final result = <String>[];
            for (var i = 0; i < count; i++) {
              final String key = withDisposed(k.getIndex(i), readString);
              budget.spend(key.length);
              result.add(key);
            }
            return result;
          },
        );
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

  static String? _readErrorField(JsValue error, String property, JsConversionBudget budget) {
    final String? value = withDisposed(error.getProperty(property), stringOrNull);
    if (value != null) budget.spend(value.length);
    return value;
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
