@TestOn('vm')
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/defaults_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/env_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/net_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_reader.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_writer.dart';
import 'package:aidoku_plugin_loader/src/models/chapter.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_command_dispatch.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_semaphore_io.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_shared_state_io.dart';
import 'package:aidoku_plugin_loader/src/wasm/wasm_runner.dart';
import 'package:checks/checks.dart';
import 'package:test/scaffolding.dart';

final class _FakeWasmRunner implements WasmRunner {
  final Uint8List memory = Uint8List(4096);
  final List<int> freedPtrs = <int>[];

  @override
  int get memorySize => memory.length;

  @override
  Object? call(String name, List<Object?> args) {
    if (name == 'free_result' && args.isNotEmpty) {
      freedPtrs.add(args.first! as int);
    }
    return 0;
  }

  @override
  void dispose() {}

  @override
  Uint8List readMemory(int offset, int length) {
    if (offset < 0 || length < 0 || offset + length > memory.length) {
      throw RangeError('Out-of-bounds WASM read: offset=$offset len=$length');
    }
    return Uint8List.fromList(memory.sublist(offset, offset + length));
  }

  @override
  void writeMemory(int offset, Uint8List bytes) {
    memory.setRange(offset, offset + bytes.length, bytes);
  }
}

void main() {
  group('PostcardReader fixes', () {
    test('readSignedVarInt decodes zigzag values including i64 min and max', () {
      // 0 -> 0, 1 -> -1, 2 -> 1, 3 -> -2
      final w = PostcardWriter()
        ..writeSignedVarInt(0)
        ..writeSignedVarInt(-1)
        ..writeSignedVarInt(1)
        ..writeSignedVarInt(-2)
        ..writeSignedVarInt(-100000);
      final r = PostcardReader(w.bytes);
      check(r.readSignedVarInt()).equals(0);
      check(r.readSignedVarInt()).equals(-1);
      check(r.readSignedVarInt()).equals(1);
      check(r.readSignedVarInt()).equals(-2);
      check(r.readSignedVarInt()).equals(-100000);

      // u64::MAX (0xFFFFFFFFFFFFFFFF) as LEB128 = 9x 0xFF + 0x01 -> zigzag decodes to i64::MIN.
      final i64MinBytes = Uint8List.fromList(<int>[0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]);
      check(PostcardReader(i64MinBytes).readSignedVarInt()).equals(-9223372036854775808);

      // u64::MAX - 1 (0xFFFFFFFFFFFFFFFE) as LEB128 -> zigzag decodes to i64::MAX.
      final i64MaxBytes = Uint8List.fromList(<int>[0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]);
      check(PostcardReader(i64MaxBytes).readSignedVarInt()).equals(9223372036854775807);
    });

    test('readVarInt rejects >64-bit varints and readList rejects counts exceeding remaining bytes', () {
      // 11 continuation bytes -> overflow.
      final tooLong = Uint8List.fromList(<int>[0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01]);
      check(() => PostcardReader(tooLong).readVarInt()).throws<FormatException>();

      // 10th byte with bit 1 set -> overflows 64 bits.
      final bit64Set = Uint8List.fromList(<int>[0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02]);
      check(() => PostcardReader(bit64Set).readVarInt()).throws<FormatException>();

      // List claiming 100000 elements in a tiny buffer.
      final w = PostcardWriter()..writeVarInt(100000);
      final r = PostcardReader(w.bytes);
      check(() => r.readList(r.readU8)).throws<FormatException>();
    });
  });

  group('Aidoku decode fixes', () {
    test('decodeFilterItem decodes signed Sort and Check values via readSignedVarInt', () {
      final w = PostcardWriter()
        ..writeString('Filters')
        ..writeU8(1) // Some(values)
        ..writeVarInt(2) // 2 filter values
        // Sort(id='sort', index=-1, ascending=true)
        ..writeVarInt(1)
        ..writeString('sort')
        ..writeSignedVarInt(-1)
        ..writeBool(true)
        // Check(id='flag', value=2)
        ..writeVarInt(2)
        ..writeString('flag')
        ..writeSignedVarInt(2);

      final FilterItem item = decodeFilterItem(PostcardReader(w.bytes));
      check(item.filterValues).isNotNull().length.equals(2);
      check(item.filterValues![0].raw).equals((index: -1, ascending: true));
      check(item.filterValues![1].raw).equals(2);
    });

    test('decodeChapter returns UTC DateTime', () {
      final w = PostcardWriter()
        ..writeString('ch-1')
        ..writeU8(0) // title: None
        ..writeU8(0) // chapter_number: None
        ..writeU8(0) // volume_number: None
        ..writeU8(1) // date_uploaded: Some
        ..writeI64(1700000000)
        ..writeU8(0) // scanlators: None
        ..writeU8(0) // url: None
        ..writeU8(0) // language: None
        ..writeU8(0) // thumbnail: None
        ..writeBool(false); // locked

      final Chapter ch = decodeChapter(PostcardReader(w.bytes));
      check(ch.dateUploaded).isNotNull()
        ..has((DateTime d) => d.isUtc, 'isUtc').isTrue()
        ..equals(DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000, isUtc: true));
    });
  });

  group('WASM memory framing and host import fixes', () {
    test('defaults::set and env::send_partial_result read payloadLen = totalLen - 8 without over-reading', () async {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      final ctx = ImportContext(runner: runner, store: store, sourceId: 'src');
      final Map<String, Function> defaults = buildDefaultsImports(ctx);
      final Map<String, Function> env = buildEnvImports(ctx);

      // Write key at offset 0.
      final Uint8List keyBytes = utf8.encode('k');
      runner.writeMemory(0, keyBytes);

      // Write Aidoku buffer at offset 16: [totalLen=12][cap=12][4 payload bytes][8 sentinel bytes].
      final payload = Uint8List.fromList(<int>[0xAA, 0xBB, 0xCC, 0xDD]);
      final header = ByteData(8)
        ..setInt32(0, 8 + payload.length, Endian.little)
        ..setInt32(4, 8 + payload.length, Endian.little);
      runner
        ..writeMemory(16, header.buffer.asUint8List())
        ..writeMemory(24, payload)
        ..writeMemory(28, Uint8List.fromList(List<int>.filled(8, 0xEE)));

      final setFn = defaults['set']! as int Function(int, int, int, int);
      setFn(0, keyBytes.length, 4, 16);
      check(store.defaults['src.k']).isA<Uint8List>().deepEquals(payload);

      // Guard totalLen < 8: must ignore without crashing.
      final badHeader = ByteData(8)..setInt32(0, 4, Endian.little);
      runner.writeMemory(64, badHeader.buffer.asUint8List());
      setFn(0, keyBytes.length, 4, 64);
      check(store.defaults['src.k']).isA<Uint8List>().deepEquals(payload);

      // env::send_partial_result must emit exact 4 bytes, not 12.
      final Future<Uint8List> firstPartial = store.partialResults.first;
      final sendPartial = env['send_partial_result']! as void Function(int);
      sendPartial(64); // totalLen=4 < 8, ignored
      sendPartial(16); // totalLen=12 -> 4 bytes
      check(await firstPartial).deepEquals(payload);
    });

    test('WasmCallContext.readResult rejects 0 <= totalLen < 8 and frees result pointer', () {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      final logPort = ReceivePort();
      addTearDown(logPort.close);

      final ctx = WasmCallContext(runner: runner, store: store, logPort: logPort.sendPort, callErrors: <String>[]);
      final badHeader = ByteData(8)..setInt32(0, 4, Endian.little);
      runner.writeMemory(100, badHeader.buffer.asUint8List());

      check(() => ctx.readResult(100)).throws<FormatException>();
      check(runner.freedPtrs).deepEquals(<int>[100]);
    });

    test('net::send clears stale responseHeaders on reused request RIDs', () {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      var callNum = 0;
      final ctx = ImportContext(
        runner: runner,
        store: store,
        sourceId: 'src',
        asyncHttp: (String url, int method, Map<String, String> headers, Uint8List? body, double timeout) {
          callNum++;
          return callNum == 1
              ? (statusCode: 200, body: Uint8List(0), headers: <String, String>{'x-first': 'one'})
              : (statusCode: 200, body: Uint8List(0), headers: <String, String>{'x-second': 'two'});
        },
      );
      final Map<String, Function> net = buildNetImports(ctx);
      final int rid = (net['init']! as int Function(int))(0);
      final Uint8List urlBytes = utf8.encode('https://example.test/');
      runner.writeMemory(0, urlBytes);
      (net['set_url']! as int Function(int, int, int))(rid, 0, urlBytes.length);

      final sendFn = net['send']! as int Function(int);
      sendFn(rid);
      check(store.get<HttpRequestResource>(rid)!.responseHeaders).deepEquals(<String, String>{'x-first': 'one'});

      sendFn(rid);
      check(store.get<HttpRequestResource>(rid)!.responseHeaders).deepEquals(<String, String>{'x-second': 'two'});
    });

    test('WasmSemaphore and WasmSharedState double-dispose is idempotent', () {
      final WasmSemaphore sem = WasmSemaphore.create();
      sem
        ..dispose()
        ..dispose();
      check(sem.isDisposed).isTrue();

      final state = WasmSharedState();
      state
        ..dispose()
        ..dispose();
      check(state.isDisposed).isTrue();
    });
  });
}
