import 'dart:async';

import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';
import 'package:quickjs/quickjs.dart';

const int _aidokuJsMemoryLimitBytes = 32 * 1024 * 1024;
const Duration _aidokuJsEvalTimeout = Duration(seconds: 5);
const int _aidokuJsMaxPendingTimers = 128;
const int _aidokuJsMaxTimerDelayMs = 30000;

/// `js` module host imports — native implementation using the vendored
/// QuickJS-ng package.
///
/// One [JsRuntime] is shared by every live context of this plugin instance
/// and freed when the last context is disposed. Evaluation is synchronous and
/// bounded by memory, stack, and execution-time limits.
Map<String, Function> buildJsImports(ImportContext ctx) {
  JsRuntime? runtime;
  JsInterruptToken? interruptToken;
  var liveContexts = 0;

  void releaseRuntimeIfUnused(JsRuntime rt, JsInterruptToken token) {
    if (liveContexts == 0 && identical(runtime, rt)) {
      rt.dispose();
      token.release();
      runtime = null;
      interruptToken = null;
    }
  }

  return <String, Function>{
    'context_create': () {
      var rt = runtime;
      var token = interruptToken;
      final createdRuntime = rt == null;
      try {
        if (rt == null) {
          final ({JsRuntime runtime, JsInterruptToken token}) created = _newRuntime();
          rt = runtime = created.runtime;
          token = interruptToken = created.token;
        }
        final JsContext context = rt.newContext();
        final Map<Timer, JsValue> pendingTimers;
        try {
          _installConsole(context, ctx);
          pendingTimers = _installSetTimeout(rt, context, ctx);
        } on Object {
          context.dispose();
          rethrow;
        }
        liveContexts++;
        final JsRuntime ownedRuntime = rt;
        final JsInterruptToken ownedToken = token!;
        return ctx.store.add(
          JsContextResource(
            context: context,
            onDispose: () {
              for (final MapEntry<Timer, JsValue> entry in pendingTimers.entries) {
                entry.key.cancel();
                entry.value.dispose();
              }
              pendingTimers.clear();
              context.dispose();
              liveContexts--;
              // Dispose the runtime when all contexts are gone.
              releaseRuntimeIfUnused(ownedRuntime, ownedToken);
            },
          ),
        );
      } on Object catch (e) {
        if (createdRuntime && rt != null && token != null) {
          releaseRuntimeIfUnused(rt, token);
        }
        ctx.onLog?.call('[CB] js::context_create failed: $e');
        return -1;
      }
    },
    'context_eval': (int ctxRid, int strPtr, int len) {
      final JsContextResource? res = ctx.store.get<JsContextResource>(ctxRid);
      final rt = runtime;
      if (res == null || rt == null) return -2; // InvalidContext
      try {
        final String code = ctx.readString(strPtr, len);
        final String? value = _evalToString(rt, res.context as JsContext, code);
        if (value == null) return -1; // MissingResult
        return ctx.storeString(value);
      } on Object catch (e) {
        ctx.onLog?.call('[CB] js::context_eval failed: $e');
        return -1;
      }
    },
    'context_get': (int ctxRid, int namePtr, int nameLen) {
      final JsContextResource? res = ctx.store.get<JsContextResource>(ctxRid);
      final rt = runtime;
      if (res == null || rt == null) return -2; // InvalidContext
      try {
        final String name = ctx.readString(namePtr, nameLen);
        // Evaluating the name preserves the former engine's behaviour; a
        // ReferenceError maps to MissingResult.
        final String? value = _evalToString(rt, res.context as JsContext, name);
        if (value == null) return -1; // MissingResult
        return ctx.storeString(value);
      } on Object catch (e) {
        ctx.onLog?.call('[CB] js::context_get failed: $e');
        return -1;
      }
    },
    // Webview functions remain stubbed — no native webview support.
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
}

({JsRuntime runtime, JsInterruptToken token}) _newRuntime() {
  final token = JsInterruptToken();
  final runtime = JsRuntime(interruptToken: token)..memoryLimit = _aidokuJsMemoryLimitBytes;
  // Crash guard, not a tuned limit: QuickJS's default 1 MiB JS stack can be
  // larger than the isolate thread's real stack (about 1 MiB on Windows), so
  // deep recursion would crash the process instead of throwing RangeError.
  final int? available = QuickJs.threadStackAvailable();
  if (available != null) runtime.maxStackSize = available ~/ 2;
  return (runtime: runtime, token: token);
}

int _deadlineNs() => QuickJs.nowNanoseconds() + _aidokuJsEvalTimeout.inMicroseconds * 1000;

/// Evaluates [code] under an execution deadline and returns `String(result)`,
/// or `null` when it throws, times out, hits memory limit, or yields
/// `undefined`/`null` (including the strings "undefined" and "null", matching
/// the former engine).
String? _evalToString(JsRuntime runtime, JsContext context, String code) {
  runtime
    ..clearInterrupt()
    ..deadlineNanoseconds = _deadlineNs();
  JsValue? result;
  try {
    result = context.eval(code);
    final String value = result.toDartString();
    if (value == 'undefined' || value == 'null') return null;
    return value;
  } on JsException {
    return null;
  } finally {
    result?.dispose();
    runtime.deadlineNanoseconds = null;
  }
}

/// Installs `console.log/info/warn/error/debug`. The former engine buffered
/// console output and discarded it; this forwards it to the plugin log.
void _installConsole(JsContext context, ImportContext ctx) {
  final JsValue global = context.global;
  final JsValue console = context.object();
  var installed = false;
  try {
    for (final level in const <String>['log', 'info', 'warn', 'error', 'debug']) {
      console.setProperty(
        level,
        context.newHostFunction(level, (JsContext c, JsValue self, List<JsValue> args) {
          final String line = args.map(_safeString).join(' ');
          ctx.onLog?.call('[js:${ctx.sourceId}] console.$level: $line');
          return null;
        }),
      );
    }
    global.setProperty('console', console);
    installed = true;
  } finally {
    if (!installed) console.dispose();
    global.dispose();
  }
}

/// Installs `setTimeout(fn, delayMs)`, as the former engine did: `fn` runs
/// later on this isolate's event loop and the call returns `undefined`.
/// Pending timers are cancelled and their duplicated callbacks disposed when
/// the context is disposed, so callbacks neither run against a freed context
/// nor leak native JS references.
Map<Timer, JsValue> _installSetTimeout(JsRuntime runtime, JsContext context, ImportContext ctx) {
  final pendingTimers = <Timer, JsValue>{};
  final JsValue global = context.global;
  try {
    global.setProperty(
      'setTimeout',
      context.newHostFunction('setTimeout', (JsContext c, JsValue self, List<JsValue> args) {
        if (args.isEmpty || args.first.kind != JsValueKind.function) {
          throw ArgumentError('not a function');
        }
        if (pendingTimers.length >= _aidokuJsMaxPendingTimers) {
          throw RangeError('Too many pending timers (limit $_aidokuJsMaxPendingTimers)');
        }
        var delay = 0;
        if (args.length > 1) {
          final double rawDelay = args[1].toDouble();
          if (rawDelay.isFinite && rawDelay > 0) {
            delay = rawDelay >= _aidokuJsMaxTimerDelayMs ? _aidokuJsMaxTimerDelayMs : rawDelay.toInt();
          }
        }
        final JsValue callback = args.first.dup();
        late final Timer timer;
        timer = Timer(Duration(milliseconds: delay), () {
          pendingTimers.remove(timer);
          if (c.isDisposed) {
            callback.dispose();
            return;
          }
          runtime
            ..clearInterrupt()
            ..deadlineNanoseconds = _deadlineNs();
          try {
            c.call(callback).dispose();
          } on JsException catch (e) {
            ctx.onLog?.call('[CB] js setTimeout callback failed: $e');
          } finally {
            runtime.deadlineNanoseconds = null;
            callback.dispose();
          }
        });
        pendingTimers[timer] = callback;
        return null;
      }, length: 2),
    );
  } finally {
    global.dispose();
  }
  return pendingTimers;
}

String _safeString(JsValue value) {
  try {
    return value.toDartString();
  } on JsException {
    return '<unprintable>';
  }
}
