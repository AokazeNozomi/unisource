import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/libs/import_context.dart';

/// `defaults` module host imports.
Map<String, Function> buildDefaultsImports(ImportContext ctx) => <String, Function>{
  'get': (int keyPtr, int keyLen) {
    final key = '${ctx.sourceId}.${utf8.decode(ctx.runner.readMemory(keyPtr, keyLen))}';
    final Object? stored = ctx.store.defaults[key];
    if (stored == null) return 0;
    if (stored is Uint8List) return ctx.store.addBytes(stored);
    return 0;
  },
  // Aidoku SDK DefaultValue kinds:
  // 1=Bool, 2=Int, 3=Float, 4=String, 5=StringArray, 6=Null.
  'set': (int keyPtr, int keyLen, int kind, int value) {
    final key = '${ctx.sourceId}.${utf8.decode(ctx.runner.readMemory(keyPtr, keyLen))}';
    if (kind == 6 || value == 0) {
      ctx.store.defaults.remove(key);
    } else {
      // `value` is a WASM memory pointer to [i32 totalLen LE][i32 cap LE][postcard data]
      // where `totalLen = 8 + payloadLen`.
      try {
        final Uint8List lenBytes = ctx.runner.readMemory(value, 4);
        final int totalLen = ByteData.sublistView(lenBytes).getInt32(0, Endian.little);
        if (totalLen >= 8) {
          final int payloadLen = totalLen - 8;
          ctx.store.defaults[key] = payloadLen > 0
              ? Uint8List.fromList(ctx.runner.readMemory(value + 8, payloadLen))
              : Uint8List(0);
        }
      } on Object catch (e) {
        ctx.onLog?.call('[aidoku] defaults::set failed to read WASM memory: $e');
      }
    }
    return 0;
  },
};
