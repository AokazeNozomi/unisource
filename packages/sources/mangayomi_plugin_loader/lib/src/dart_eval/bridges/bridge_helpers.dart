import 'package:d4rt/d4rt.dart';

/// Canonical Mangayomi Dart extension bridge library URI.
const String mangayomiBridgeLibrary = 'package:mangayomi/bridge_lib.dart';

/// Unwraps a `d4rt` [BridgedInstance] or [BridgedEnumValue] to its native Dart
/// object, leaving already-native values unchanged.
Object? unwrapBridged(Object? value) {
  if (value is BridgedInstance) return value.nativeObject;
  if (value is BridgedEnumValue) return value.nativeValue;
  if (value is List<Object?>) return <Object?>[for (final Object? item in value) unwrapBridged(item)];
  if (value is Map<Object?, Object?>) {
    return <Object?, Object?>{
      for (final MapEntry<Object?, Object?> e in value.entries) unwrapBridged(e.key): unwrapBridged(e.value),
    };
  }
  return value;
}

Object? argAt(List<Object?> args, int index) => index < args.length ? unwrapBridged(args[index]) : null;

String strArg(List<Object?> args, int index, {String fallback = ''}) => argAt(args, index)?.toString() ?? fallback;

String? strArgOrNull(List<Object?> args, int index) => argAt(args, index)?.toString();

int intArg(List<Object?> args, int index, {int fallback = 0}) {
  final Object? raw = argAt(args, index);
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw) ?? fallback;
  return fallback;
}

bool boolArg(List<Object?> args, int index, {bool fallback = false}) {
  final Object? raw = argAt(args, index);
  if (raw is bool) return raw;
  return fallback;
}

Map<String, String> stringMapFrom(Object? raw) {
  final Object? unwrapped = unwrapBridged(raw);
  if (unwrapped is! Map<Object?, Object?>) return const <String, String>{};
  return <String, String>{
    for (final MapEntry<Object?, Object?> e in unwrapped.entries)
      if (e.key != null && e.value != null) '${e.key}': '${e.value}',
  };
}

List<String> stringListFrom(Object? raw) {
  final Object? unwrapped = unwrapBridged(raw);
  if (unwrapped is! List<Object?>) return const <String>[];
  return <String>[for (final Object? item in unwrapped) '$item'];
}
