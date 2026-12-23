import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:wasm_runner/wasm_runner.dart';

/// Parses the WASM binary import section to enumerate all function imports.
///
/// Returns a list of `(module, name)` pairs for function imports (`kind == 0x00`)
/// declared in the binary. wasm3 requires exact `(module, function)` pairs for
/// linking — wildcard names are not supported.
List<({String module, String name})> parseWasmImportSection(Uint8List bytes) {
  if (bytes.length < 8) return const [];
  var offset = 8; // Skip WASM magic + version header.

  int readByte() {
    if (offset >= bytes.length) {
      throw const WasmRuntimeException('Unexpected end of WASM binary while reading import section');
    }
    return bytes[offset++];
  }

  /// Read an unsigned 32-bit LEB128 varint with overflow and bounds guards.
  int readLeb128() {
    var result = 0;
    var shift = 0;
    while (true) {
      final int byte = readByte();
      if (shift == 28 && (byte & 0xf0) != 0) {
        throw const WasmRuntimeException('LEB128 integer overflow in WASM binary');
      }
      result |= (byte & 0x7f) << shift;
      if (byte & 0x80 == 0) break;
      shift += 7;
      if (shift >= 35) {
        throw const WasmRuntimeException('LEB128 integer overflow in WASM binary');
      }
    }
    return result;
  }

  String readString() {
    final int len = readLeb128();
    if (len < 0 || len > bytes.length - offset) {
      throw const WasmRuntimeException('Invalid UTF-8 string length in WASM import section');
    }
    final String s = utf8.decode(bytes.sublist(offset, offset + len));
    offset += len;
    return s;
  }

  while (offset < bytes.length) {
    final int sectionId = readByte();
    final int sectionSize = readLeb128();
    if (sectionSize < 0 || sectionSize > bytes.length - offset) {
      throw const WasmRuntimeException('Invalid section size in WASM binary');
    }
    final int sectionEnd = offset + sectionSize;

    if (sectionId != 2) {
      // Not the import section — skip.
      offset = sectionEnd;
      continue;
    }

    // Parse the import section.
    final int count = readLeb128();
    final imports = <({String module, String name})>[];

    for (var i = 0; i < count; i++) {
      if (offset >= sectionEnd) {
        throw const WasmRuntimeException('Truncated WASM import section');
      }
      final String module = readString();
      final String name = readString();
      final int kind = readByte();
      switch (kind) {
        case 0x00: // func — type index (varint)
          readLeb128();
          imports.add((module: module, name: name));
        case 0x01: // table — elemtype (byte) + limits
          readByte(); // elemtype
          final int flags = readByte();
          readLeb128(); // min
          if ((flags & 0x01) != 0) readLeb128(); // max
        case 0x02: // memory — limits
          final int flags = readByte();
          readLeb128(); // min
          if ((flags & 0x01) != 0) readLeb128(); // max
        case 0x03: // global — valtype (byte) + mutability (byte)
          readByte(); // valtype
          readByte(); // mut
        default:
          throw WasmRuntimeException('Unsupported WASM import kind: $kind');
      }
    }

    return imports;
  }

  return const [];
}
