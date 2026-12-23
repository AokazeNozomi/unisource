import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';

/// `env` module host imports.
Map<String, Function> buildEnvImports(ImportContext ctx) {
  final map = <String, Function>{
    '_sleep': (int seconds) {
      ctx.asyncSleep?.call(seconds);
    },
    // Rust panic/abort — log and return.
    'abort': () {
      ctx.onLog?.call('[aidoku] WASM abort called (plugin panic)');
    },
  };

  addAlias(map, 'print', (int ptr, int len) {
    if (len > 0) {
      ctx.onLog?.call('[aidoku] ${utf8.decode(ctx.runner.readMemory(ptr, len))}');
    }
  });

  addAlias(map, 'send_partial_result', (int ptr) {
    try {
      // Layout: [i32 totalLen LE][i32 capacity LE][postcard payload]
      // where `totalLen = 8 + payloadLen`.
      final Uint8List lenBytes = ctx.runner.readMemory(ptr, 4);
      final int totalLen = ByteData.sublistView(lenBytes).getInt32(0, Endian.little);
      if (totalLen >= 8) {
        final int payloadLen = totalLen - 8;
        if (payloadLen > 0) {
          final Uint8List data = ctx.runner.readMemory(ptr + 8, payloadLen);
          ctx.store.addPartialResult(data);
        }
      }
    } on Exception catch (e) {
      ctx.onLog?.call('[aidoku] send_partial_result failed: $e');
    }
  });

  return map;
}
