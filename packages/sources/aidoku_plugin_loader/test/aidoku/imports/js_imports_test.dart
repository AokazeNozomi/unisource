@TestOn('vm')
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/imports/js_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';
import 'package:checks/checks.dart';
import 'package:test/scaffolding.dart';
import 'package:wasm3/wasm3.dart';

/// Minimal WASM module with 1 page of exported memory.
final Uint8List _memoryModule = Uint8List.fromList(<int>[
  0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, //
  0x01, 0x0b, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x00, 0x60, 0x01, 0x7f, 0x01, 0x7f,
  0x03, 0x03, 0x02, 0x00, 0x01,
  0x05, 0x03, 0x01, 0x00, 0x01,
  0x07, 0x1b, 0x03,
  0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
  0x06, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x38, 0x00, 0x00,
  0x05, 0x6c, 0x6f, 0x61, 0x64, 0x38, 0x00, 0x01,
  0x0a, 0x13, 0x02,
  0x09, 0x00, 0x20, 0x00, 0x20, 0x01, 0x3a, 0x00, 0x00, 0x0b,
  0x07, 0x00, 0x20, 0x00, 0x2d, 0x00, 0x00, 0x0b,
]);

void main() {
  group('WASM js::* QuickJS host import seam', () {
    late HostStore store;
    late Wasm3Runner runner;
    late int Function(int, int, int) evalFn;
    late int Function(int, int, int) getFn;
    late int ctxRid;
    final logs = <String>[];

    setUp(() async {
      logs.clear();
      store = HostStore();
      runner = await Wasm3Runner.fromBytes(_memoryModule);
      final ctx = ImportContext(
        runner: runner,
        store: store,
        sourceId: 'test',
        onLog: logs.add,
      );
      final Map<String, Function> imports = buildJsImports(ctx);
      evalFn = imports['context_eval']! as int Function(int, int, int);
      getFn = imports['context_get']! as int Function(int, int, int);
      ctxRid = (imports['context_create']! as int Function())();
    });

    tearDown(() {
      store.dispose();
      runner.dispose();
    });

    int writeString(String s) {
      final List<int> bytes = utf8.encode(s);
      runner.writeMemory(0, Uint8List.fromList(bytes));
      return bytes.length;
    }

    String? evalJs(String code) {
      final int len = writeString(code);
      final int rid = evalFn(ctxRid, 0, len);
      if (rid <= 0) return null;
      final BytesResource? res = store.get<BytesResource>(rid);
      if (res == null) return null;
      return utf8.decode(res.bytes);
    }

    test('evaluates JS, persists state across calls, retrieves globals via context_get, and maps undefined to -1', () {
      check(evalFn(ctxRid, 0, writeString('undefined'))).equals(-1);
      evalJs('var obj = JSON.parse(\'{"a":1,"b":2}\'); function double(n) { return n * 2; }');
      check(evalJs('double(obj.a + obj.b)')).equals('6');

      evalJs('var foo = "bar"');
      final int rid = getFn(ctxRid, 0, writeString('foo'));
      check(rid).isGreaterThan(0);
      check(utf8.decode(store.get<BytesResource>(rid)!.bytes)).equals('bar');
    });

    test('console methods forward to the plugin log', () {
      check(evalJs('console.log("hi", 1); typeof console.warn')).equals('function');
      check(logs).any((Subject<String> it) => it.contains('hi 1'));
    });

    test('setTimeout runs its callback later and pending timers are cancelled at disposal', () async {
      check(evalJs('var fired = "no"; setTimeout(function () { fired = "yes"; }, 0); typeof setTimeout')).equals(
        'function',
      );
      check(evalJs('fired')).equals('no');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      check(evalJs('fired')).equals('yes');

      evalJs('setTimeout(function () { throw new Error("must not run"); }, 10)');
      store.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      check(logs).not((Subject<List<String>> it) => it.any((Subject<String> l) => l.contains('must not run')));
    });

    test('unbounded recursion returns MissingResult instead of crashing', () {
      check(evalJs('function r() { return r() + 1; } r()')).isNull();
      check(evalJs('"alive"')).equals('alive');
    });

    test('memory exhaustion is bounded and returns MissingResult without crashing', () {
      check(evalJs('var a = []; while (true) { a.push("x".repeat(1024 * 1024)); }')).isNull();
    });
  });
}
