import 'package:js_packer/js_packer.dart';

/// Dean Edwards `p.a.c.k.e.r.` JavaScript unpacker matching Mangayomi's
/// `unpackJs` and `unpackJsAndCombine` host functions.
abstract final class MangayomiJsUnpacker {
  static final RegExp _packedRegex = RegExp(
    r"}\s*\(\s*'(.*)'\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*'([^']+)'\.split\s*\(\s*'\|'\s*\)",
    dotAll: true,
  );

  /// Unpacks a single Dean Edwards packed JS block, returning `''` if the
  /// input is not packed.
  static String unpackJs(String packedJs) {
    if (packedJs.isEmpty) return '';
    try {
      final String? unpacked = JSPacker(packedJs).unpack();
      if (unpacked != null && unpacked.isNotEmpty) return unpacked;
    } on Object {
      // Fall through to pure-Dart regex unpacker.
    }
    return _unpackSingle(packedJs) ?? '';
  }

  /// Unpacks one or more packed JS blocks embedded in [scriptBlock] and
  /// combines them into a single string.
  static String unpackJsAndCombine(String scriptBlock) {
    if (scriptBlock.isEmpty) return '';
    final buffer = StringBuffer();
    final Iterable<RegExpMatch> matches = RegExp(
      r'eval\s*\(\s*function\s*\(p,a,c,k,e,[dr]\).*?\.split\s*\([^)]*\)[^)]*\)\s*\)',
      dotAll: true,
    ).allMatches(scriptBlock);
    var found = false;
    for (final match in matches) {
      final String unpacked = unpackJs(match.group(0)!);
      if (unpacked.isNotEmpty) {
        if (found) buffer.write('\n');
        buffer.write(unpacked);
        found = true;
      }
    }
    if (found) return buffer.toString();
    return unpackJs(scriptBlock);
  }

  static String? _unpackSingle(String packed) {
    final RegExpMatch? match = _packedRegex.firstMatch(packed);
    if (match == null) return null;
    final String payload = match.group(1)!.replaceAll(r"\'", "'").replaceAll(r'\\', r'\');
    final int radix = int.tryParse(match.group(2)!) ?? 36;
    final List<String> symtab = match.group(4)!.split('|');
    if (radix < 2 || radix > 62) return null;
    return payload.replaceAllMapped(RegExp(r'\b\w+\b'), (Match m) {
      final String word = m.group(0)!;
      final int idx = _unbase(word, radix);
      if (idx >= 0 && idx < symtab.length && symtab[idx].isNotEmpty) {
        return symtab[idx];
      }
      return word;
    });
  }

  static const String _alphabet62 = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';

  static int _unbase(String word, int radix) {
    var result = 0;
    for (var i = 0; i < word.length; i++) {
      final int digit = _alphabet62.indexOf(word[i]);
      if (digit < 0 || digit >= radix) return -1;
      result = result * radix + digit;
    }
    return result;
  }
}
