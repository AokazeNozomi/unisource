/// Re-exports [SourceJsRuntime] from `package:js_source_runtime` with
/// Paperback compatibility aliases.
library;

import 'package:js_source_runtime/js_source_runtime.dart';

export 'package:js_source_runtime/js_source_runtime.dart' show JsFailureReason, JsRuntimeException, SourceJsRuntime;

/// Compatibility alias for [JsFailureReason].
typedef PaperbackFailureReason = JsFailureReason;

/// Compatibility alias for [JsRuntimeException].
typedef PaperbackRuntimeException = JsRuntimeException;
