/// Re-exports [JsRuntimeLimits] from `package:js_source_runtime` with the
/// compatibility alias [PaperbackRuntimeLimits].
library;

import 'package:js_source_runtime/js_source_runtime.dart';

export 'package:js_source_runtime/js_source_runtime.dart' show JsRuntimeLimits;

/// Compatibility alias for [JsRuntimeLimits].
typedef PaperbackRuntimeLimits = JsRuntimeLimits;
