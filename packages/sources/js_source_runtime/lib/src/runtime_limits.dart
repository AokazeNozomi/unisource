import 'dart:isolate';

import 'package:quickjs/quickjs.dart';
import 'package:unisource_api/unisource_api.dart';

export 'package:unisource_api/unisource_api.dart' show JsRuntimeLimits;

/// Probes the worker isolate's available native thread stack once and picks
/// a safe JS stack cap below it.
Future<JsRuntimeLimits> probeJsRuntimeLimitsForCurrentDevice({
  Duration operationDeadline = const Duration(seconds: 60),
}) async {
  final int? available = await Isolate.run(QuickJs.threadStackAvailable);
  final int stack = available == null ? 256 * 1024 : (available ~/ 2).clamp(128 * 1024, 1024 * 1024);
  return JsRuntimeLimits.defaults(
    maxStackBytes: stack,
    operationDeadline: operationDeadline,
  );
}
