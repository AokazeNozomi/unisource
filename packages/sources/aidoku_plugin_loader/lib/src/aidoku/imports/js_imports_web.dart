import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';

/// `js` module host imports — web implementation.
///
/// Untrusted plugin JS evaluation is disabled (fails closed with `-1`) on web
/// because in-realm evaluation via `new Function` / `with (Proxy)` is
/// fundamentally escapable in JavaScript (sloppy-mode `this` -> `globalThis`,
/// `constructor` chains back to `Function`, closing-brace breakout, and mutable
/// host prototypes). Supporting `js::context_eval` safely on web requires an
/// out-of-realm isolated JS engine (e.g. QuickJS compiled to WASM or an
/// opaque-origin sandboxed Worker/iframe).
Map<String, Function> buildJsImports(ImportContext ctx) => <String, Function>{
  'context_create': () {
    try {
      return ctx.store.add(
        JsContextResource(context: Object(), onDispose: () {}),
      );
    } on Object catch (e) {
      ctx.onLog?.call('[CB] js::context_create failed: $e');
      return -1;
    }
  },
  'context_eval': (int ctxRid, int strPtr, int len) {
    final JsContextResource? res = ctx.store.get<JsContextResource>(ctxRid);
    if (res == null) return -2; // InvalidContext
    // Fail closed: web requires an out-of-realm isolated JS engine (e.g.
    // QuickJS-WASM or an opaque-origin sandboxed worker/iframe) to evaluate
    // untrusted plugin JavaScript safely.
    ctx.onLog?.call('[CB] js::context_eval is disabled on web (requires out-of-realm JS sandbox)');
    return -1;
  },
  'context_get': (int ctxRid, int namePtr, int nameLen) {
    final JsContextResource? res = ctx.store.get<JsContextResource>(ctxRid);
    if (res == null) return -2; // InvalidContext
    return -1; // MissingResult
  },
  // Webview functions remain stubbed (fail closed).
  'webview_create': () => -1,
  'webview_load': (int webview, int request) => -1,
  'webview_load_html': (
    int webview,
    int htmlPtr,
    int htmlLen,
    int basePtr,
    int baseLen,
  ) => -1,
  'webview_wait_for_load': (int webview) => -1,
  'webview_eval': (int webview, int strPtr, int len) => -1,
};
