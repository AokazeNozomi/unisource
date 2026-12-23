@TestOn('vm')
library;

import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_plugin_io.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aix_parser.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/canvas_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/defaults_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/env_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/js_imports_native.dart';
import 'package:aidoku_plugin_loader/src/aidoku/imports/js_imports_web.dart' as js_web;
import 'package:aidoku_plugin_loader/src/aidoku/imports/net_imports.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/canvas_host.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_reader.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_writer.dart';
import 'package:aidoku_plugin_loader/src/models/chapter.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_command_dispatch.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_semaphore_io.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_shared_state_io.dart';
import 'package:aidoku_plugin_loader/src/source_list/source_list_manager.dart';
import 'package:aidoku_plugin_loader/src/wasm/wasm_runner.dart';
import 'package:archive/archive.dart';
import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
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

    test('AidokuPlugin.clampSleepSeconds clamps NaN, negative, Infinity, and huge values to 0..30', () {
      check(AidokuPlugin.clampSleepSeconds(double.nan)).equals(0);
      check(AidokuPlugin.clampSleepSeconds(double.negativeInfinity)).equals(0);
      check(AidokuPlugin.clampSleepSeconds(double.infinity)).equals(0);
      check(AidokuPlugin.clampSleepSeconds(-5)).equals(0);
      check(AidokuPlugin.clampSleepSeconds(0)).equals(0);
      check(AidokuPlugin.clampSleepSeconds(12)).equals(12);
      check(AidokuPlugin.clampSleepSeconds(999999)).equals(30);
    });
  });

  group('Pass 1 security regressions: AixParser ZIP hardening', () {
    Uint8List buildZipWithUnixSymlink({required int payloadBytes}) {
      final archive = Archive();
      final payload = Uint8List(payloadBytes)..fillRange(0, payloadBytes, 0x41);
      archive.addFile(ArchiveFile('Payload/link', payload.length, payload));
      final encoded = Uint8List.fromList(ZipEncoder().encode(archive));
      final patched = Uint8List.fromList(encoded);
      final bd = ByteData.sublistView(patched);
      for (var i = 0; i + 46 <= patched.length; i++) {
        // Central directory header signature PK\x01\x02
        if (patched[i] == 0x50 && patched[i + 1] == 0x4b && patched[i + 2] == 0x01 && patched[i + 3] == 0x02) {
          bd
            ..setUint16(i + 4, (3 << 8) | 20, Endian.little) // versionMadeBy: Unix (3)
            ..setUint32(i + 38, 0xA1FF << 16, Endian.little); // externalAttrs: S_IFLNK (0xa000)
        }
      }
      return patched;
    }

    Uint8List buildSpoofedAixBomb({required int actualBytes}) {
      final archive = Archive()
        ..addFile(
          ArchiveFile(
            'Payload/source.json',
            44,
            utf8.encode('{"id":"bomb","name":"Bomb","version":1}'),
          ),
        );
      final bigWasm = Uint8List(actualBytes)..fillRange(0, actualBytes, 0x00);
      archive.addFile(ArchiveFile('Payload/main.wasm', bigWasm.length, bigWasm));
      final encoded = Uint8List.fromList(ZipEncoder().encode(archive));
      final patched = Uint8List.fromList(encoded);
      final bd = ByteData.sublistView(patched);
      for (var i = 0; i + 30 <= patched.length; i++) {
        if (patched[i] == 0x50 && patched[i + 1] == 0x4b && patched[i + 2] == 0x03 && patched[i + 3] == 0x04) {
          final int nameLen = bd.getUint16(i + 26, Endian.little);
          final String name = utf8.decode(patched.sublist(i + 30, i + 30 + nameLen));
          if (name == 'Payload/main.wasm') {
            bd.setUint32(i + 22, 1, Endian.little);
          }
        }
        if (i + 46 <= patched.length &&
            patched[i] == 0x50 &&
            patched[i + 1] == 0x4b &&
            patched[i + 2] == 0x01 &&
            patched[i + 3] == 0x02) {
          final int nameLen = bd.getUint16(i + 28, Endian.little);
          final String name = utf8.decode(patched.sublist(i + 46, i + 46 + nameLen));
          if (name == 'Payload/main.wasm') {
            bd.setUint32(i + 24, 1, Endian.little);
          }
        }
      }
      return patched;
    }

    test('rejects Unix symlink (0xa000) ZIP entry before ZipDecoder inflates it', () {
      final Uint8List symlinkZip = buildZipWithUnixSymlink(payloadBytes: 4096);
      check(() => AixParser.parse(symlinkZip, maxUncompressedBytes: 1024 * 1024)).throws<AixParseException>();
    });

    test('rejects spoofed high-ratio decompression bomb and excessive entry count', () {
      final Uint8List bomb = buildSpoofedAixBomb(actualBytes: 4096);
      check(() => AixParser.parse(bomb, maxUncompressedBytes: 512)).throws<AixParseException>();

      final manyEntries = Archive();
      for (var i = 0; i < 20; i++) {
        manyEntries.addFile(ArchiveFile('Payload/f$i.txt', 1, <int>[0x41]));
      }
      final manyBytes = Uint8List.fromList(ZipEncoder().encode(manyEntries));
      check(() => AixParser.parse(manyBytes, maxEntries: 10)).throws<AixParseException>();
    });

    test('rejects path traversal and backslash ZIP entry names', () {
      for (final badName in const <String>['../evil.wasm', '/etc/passwd', r'Payload\evil.wasm']) {
        final archive = Archive()..addFile(ArchiveFile(badName, 1, <int>[0x41]));
        final bytes = Uint8List.fromList(ZipEncoder().encode(archive));
        check(() => AixParser.parse(bytes)).throws<AixParseException>();
      }
    });
  });

  group('Pass 1 security regressions: canvas pixel bombs & NaN guards', () {
    /// Builds a minimal valid-header PNG whose IHDR declares [width] x [height]
    /// without allocating pixel data.
    Uint8List buildOversizedHeaderPng({required int width, required int height}) {
      final out = BytesBuilder()
        // PNG signature
        ..add(const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
      final ihdr = ByteData(13)
        ..setUint32(0, width)
        ..setUint32(4, height)
        ..setUint8(8, 8) // bit depth
        ..setUint8(9, 2) // color type RGB
        ..setUint8(10, 0)
        ..setUint8(11, 0)
        ..setUint8(12, 0);
      final len = ByteData(4)..setUint32(0, 13);
      out
        ..add(len.buffer.asUint8List())
        ..add(utf8.encode('IHDR'))
        ..add(ihdr.buffer.asUint8List())
        ..add(const <int>[0, 0, 0, 0]) // dummy CRC (header pre-check reads IHDR dims)
        ..add(const <int>[0, 0, 0, 0])
        ..add(utf8.encode('IEND'))
        ..add(const <int>[0xAE, 0x42, 0x60, 0x82]);
      return out.takeBytes();
    }

    test('canvas::new_context rejects NaN, Infinity, zero/negative, and oversized dimensions', () {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      final ctx = ImportContext(runner: runner, store: store, sourceId: 'src');
      final Map<String, Function> canvas = buildCanvasImports(ctx);
      final newContext = canvas['new_context']! as int Function(double, double);

      check(newContext(double.nan, 100)).equals(-1);
      check(newContext(100, double.infinity)).equals(-1);
      check(newContext(double.negativeInfinity, 100)).equals(-1);
      check(newContext(0, 100)).equals(-1);
      check(newContext(-10, 100)).equals(-1);
      check(newContext(100000, 100)).equals(-1);
      check(newContext(5000, 5000)).equals(-1); // 25M > 16M pixel cap

      // Valid small context succeeds.
      final int validRid = newContext(16, 16);
      check(validRid).isGreaterThan(0);

      // NaN args to draw_text / draw_image return -1 without throwing.
      final drawText =
          canvas['draw_text']!
              as int Function(int, int, int, double, double, double, int, double, double, double, double);
      check(drawText(validRid, 0, 0, double.nan, 0, 0, 0, 1, 1, 1, 1)).equals(-1);
      check(drawText(validRid, 0, 0, 12, double.nan, 0, 0, 1, 1, 1, 1)).equals(-1);
      check(drawText(validRid, 0, 0, 12, 0, 0, 0, double.nan, 1, 1, 1)).equals(-1);
    });

    test('canvas::new_image rejects PNG with oversized IHDR dimensions before full decode', () {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      final ctx = ImportContext(runner: runner, store: store, sourceId: 'src');
      final Map<String, Function> canvas = buildCanvasImports(ctx);
      final newImage = canvas['new_image']! as int Function(int, int);

      final Uint8List bombPng = buildOversizedHeaderPng(width: 20000, height: 20000);
      runner.writeMemory(0, bombPng);
      check(newImage(0, bombPng.length)).equals(-1);
    });
  });

  group('Pass 1 security regressions: JS pendingTimers cap & SourceListManager bounds', () {
    test('js::setTimeout guards NaN/Infinity delays and caps concurrent pendingTimers at 128', () {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      final ctx = ImportContext(runner: runner, store: store, sourceId: 'src');
      final Map<String, Function> js = buildJsImports(ctx);
      final int ctxRid = (js['context_create']! as int Function())();
      final evalFn = js['context_eval']! as int Function(int, int, int);

      int writeCode(String code) {
        final Uint8List bytes = utf8.encode(code);
        runner.writeMemory(0, bytes);
        return bytes.length;
      }

      // NaN / Infinity / huge delays must not crash QuickJS host callback.
      final int r1 = evalFn(
        ctxRid,
        0,
        writeCode('setTimeout(() => {}, NaN); setTimeout(() => {}, Infinity); setTimeout(() => {}, 1e20); "ok"'),
      );
      check(r1).isGreaterThan(0);

      // Scheduling more than 128 concurrent timers must reject excess calls.
      final int r2 = evalFn(
        ctxRid,
        0,
        writeCode('''
          var caught = 0;
          for (var i = 0; i < 140; i++) {
            try { setTimeout(() => {}, 10000); } catch (e) { caught++; }
          }
          String(caught > 0);
        '''),
      );
      check(r2).isGreaterThan(0);
      check(utf8.decode(store.get<BytesResource>(r2)!.bytes)).equals('true');
    });

    test('SourceListManager enforces http/https scheme and streaming response byte cap', () async {
      final manager = SourceListManager(
        maxResponseBytes: 64,
        httpClient: MockClient.streaming((http.BaseRequest req, http.ByteStream _) async {
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[
              Uint8List(40)..fillRange(0, 40, 0x20),
              Uint8List(40)..fillRange(0, 40, 0x20),
            ]),
            200,
          );
        }),
      );

      await check(manager.fetchRemoteSourceList('file:///etc/passwd')).throws<FormatException>();
      await check(manager.fetchRemoteSourceList('https://repo.example.test/index.json')).throws<FormatException>();
    });
  });

  group('Pass 2 security regressions', () {
    int findEocdOffset(Uint8List bytes) {
      final bd = ByteData.sublistView(bytes);
      for (int i = bytes.length - 22; i >= 0; i--) {
        if (bd.getUint32(i, Endian.little) == 0x06054b50) {
          final int commentLen = bd.getUint16(i + 20, Endian.little);
          if (i + 22 + commentLen == bytes.length) return i;
        }
      }
      throw StateError('EOCD not found');
    }

    test('js_imports_web fails closed on context_eval without in-realm Function evaluation', () {
      final runner = _FakeWasmRunner();
      final store = HostStore();
      addTearDown(store.dispose);
      final ctx = ImportContext(runner: runner, store: store, sourceId: 'web-src');
      final Map<String, Function> webJs = js_web.buildJsImports(ctx);

      final int ctxRid = (webJs['context_create']! as int Function())();
      check(ctxRid).isGreaterThan(0);

      final evalFn = webJs['context_eval']! as int Function(int, int, int);
      final getFn = webJs['context_get']! as int Function(int, int, int);
      final Uint8List code = utf8.encode('(()=>{})["constructor"]("return self")()');
      runner.writeMemory(0, code);

      check(evalFn(ctxRid, 0, code.length)).equals(-1);
      check(evalFn(9999, 0, code.length)).equals(-2);
      check(getFn(ctxRid, 0, 4)).equals(-1);
      check(getFn(9999, 0, 4)).equals(-2);
    });

    test('AixParser closes ZIP parser differentials (totalEntries=0 symlink, Zip64 locator, data descriptor)', () {
      // 1. totalEntries = 0 with cdSize > 0 containing a Unix symlink (0xA000).
      final symlinkArchive = Archive();
      final payload = Uint8List(512)..fillRange(0, 512, 0x41);
      symlinkArchive.addFile(ArchiveFile('Payload/link', payload.length, payload));
      final symlinkBytes = Uint8List.fromList(ZipEncoder().encode(symlinkArchive));
      final bd1 = ByteData.sublistView(symlinkBytes);
      for (var i = 0; i + 46 <= symlinkBytes.length; i++) {
        if (bd1.getUint32(i, Endian.little) == 0x02014b50) {
          bd1
            ..setUint16(i + 4, (3 << 8) | 20, Endian.little)
            ..setUint32(i + 38, 0xA1FF << 16, Endian.little);
        }
      }
      final int eocd1 = findEocdOffset(symlinkBytes);
      // Set entriesOnDisk = 0, totalEntries = 0 while leaving cdSize > 0.
      bd1
        ..setUint16(eocd1 + 8, 0, Endian.little)
        ..setUint16(eocd1 + 10, 0, Endian.little);
      check(() => AixParser.parse(symlinkBytes)).throws<AixParseException>();

      // 2. Zip64 EOCD Locator (0x07064b50) immediately before EOCD without
      // standard 0xFFFF/0xFFFFFFFF sentinels.
      final validArchive = Archive()
        ..addFile(ArchiveFile('Payload/source.json', 38, utf8.encode('{"id":"x","name":"X","version":1}')));
      final validBytes = Uint8List.fromList(ZipEncoder().encode(validArchive));
      final int eocd2 = findEocdOffset(validBytes);
      final withZip64Locator = BytesBuilder()
        ..add(validBytes.sublist(0, eocd2))
        ..add(
          (ByteData(20)
                ..setUint32(0, 0x07064b50, Endian.little) // Zip64 EOCD Locator sig
                ..setUint32(4, 0, Endian.little)
                ..setUint64(8, 0, Endian.little)
                ..setUint32(16, 1, Endian.little))
              .buffer
              .asUint8List(),
        )
        ..add(validBytes.sublist(eocd2));
      check(() => AixParser.parse(withZip64Locator.takeBytes())).throws<AixParseException>();

      // 3. Entry with data-descriptor bit (flags & 0x08 != 0) and CD uncompressedSize == 0.
      final ddBytes = Uint8List.fromList(validBytes);
      final bd3 = ByteData.sublistView(ddBytes);
      for (var i = 0; i + 46 <= ddBytes.length; i++) {
        if (bd3.getUint32(i, Endian.little) == 0x02014b50) {
          final int origFlags = bd3.getUint16(i + 8, Endian.little);
          bd3
            ..setUint16(i + 8, origFlags | 0x08, Endian.little)
            ..setUint32(i + 24, 0, Endian.little);
        }
      }
      check(() => AixParser.parse(ddBytes)).throws<AixParseException>();
    });

    test('strokePath bounds huge thickness and handles NaN/Infinity thickness and coordinates', () {
      final image = img.Image(width: 32, height: 32, numChannels: 4);
      const ops = <PathOp>[MoveToOp(0, 10), LineToOp(30, 10)];

      final sw = Stopwatch()..start();
      strokePath(
        image,
        ops,
        StrokeStyleData(
          color: img.ColorFloat32.rgba(1, 0, 0, 1),
          width: 1e30,
          cap: 0,
          join: 0,
          miterLimit: 4,
          dashArray: const <double>[],
          dashOffset: 0,
        ),
      );
      strokePath(
        image,
        ops,
        StrokeStyleData(
          color: img.ColorFloat32.rgba(double.nan, 0, 0, 1),
          width: double.nan,
          cap: 0,
          join: 0,
          miterLimit: 4,
          dashArray: const <double>[],
          dashOffset: 0,
        ),
      );
      strokePath(
        image,
        const <PathOp>[MoveToOp(double.nan, 0), LineToOp(double.infinity, 10), MoveToOp(1, 1), LineToOp(1e30, 2)],
        StrokeStyleData(
          color: img.ColorFloat32.rgba(0, 1, 0, 1),
          width: 2,
          cap: 0,
          join: 0,
          miterLimit: 4,
          dashArray: const <double>[],
          dashOffset: 0,
        ),
      );
      sw.stop();
      check(sw.elapsedMilliseconds).isLessThan(2000);
    });

    test('RateLimitConfig.fromWasm clamps huge periods and permits <= 0, and RateLimiter guards empty list', () {
      final huge = RateLimitConfig.fromWasm(1, 1000000, 2);
      check(huge.permits).equals(1);
      check(huge.periodMs).equals(RateLimitConfig.maxPeriodMs);

      final overflow = RateLimitConfig.fromWasm(1, 0x7fffffffffffffff, 2);
      check(overflow.periodMs).equals(RateLimitConfig.maxPeriodMs);

      final zeroPermits = RateLimitConfig.fromWasm(0, 10, 0);
      check(zeroPermits.permits).equals(1);
      check(zeroPermits.periodMs).equals(10000);

      final neg = RateLimitConfig.fromWasm(-5, -10, 1);
      check(neg.permits).equals(1);
      check(neg.periodMs).equals(0);

      // Even if constructed directly with permits <= 0, waitDuration must not throw StateError.
      final limiter = RateLimiter(const RateLimitConfig(permits: 0, periodMs: 1000));
      check(limiter.waitDuration(nowMs: 1000)).equals(Duration.zero);
    });
  });
}
