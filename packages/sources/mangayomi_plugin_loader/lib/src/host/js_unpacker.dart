/// Dean Edwards `p.a.c.k.e.r.` JavaScript unpacker matching Mangayomi's
/// `unpackJs` and `unpackJsAndCombine` host functions.
///
/// Uses linear-time `O(N)` structural scanning (no backtracking wildcard
/// regexes) and enforces strict input and unpacked output byte caps to prevent
/// ReDoS and quadratic dictionary-expansion OOM bombs.
abstract final class MangayomiJsUnpacker {
  /// Maximum packed input length accepted (2 MiB).
  static const int maxInputLength = 2 * 1024 * 1024;

  /// Maximum total unpacked output length permitted (8 MiB).
  static const int maxUnpackedLength = 8 * 1024 * 1024;

  /// Unpacks a single Dean Edwards packed JS block, returning `''` if the
  /// input is not packed or exceeds size/expansion limits.
  static String unpackJs(String packedJs, {int maxOutputLength = maxUnpackedLength}) {
    if (packedJs.isEmpty || packedJs.length > maxInputLength || maxOutputLength <= 0) return '';
    for (final _PackedTuple tuple in _scanPackedTuples(packedJs)) {
      if (tuple.radix < 2 || tuple.radix > 62) continue;
      return _expandTuple(tuple, maxOutputLength: maxOutputLength) ?? '';
    }
    return '';
  }

  /// Unpacks one or more packed JS blocks embedded in [scriptBlock] and
  /// combines them into a single string, bounded by [maxOutputLength].
  static String unpackJsAndCombine(String scriptBlock, {int maxOutputLength = maxUnpackedLength}) {
    if (scriptBlock.isEmpty || scriptBlock.length > maxInputLength || maxOutputLength <= 0) return '';
    final buffer = StringBuffer();
    var totalLen = 0;
    var found = false;
    for (final _PackedTuple tuple in _scanPackedTuples(scriptBlock)) {
      if (tuple.radix < 2 || tuple.radix > 62) continue;
      final int remaining = maxOutputLength - totalLen - (found ? 1 : 0);
      if (remaining <= 0) return '';
      final String? unpacked = _expandTuple(tuple, maxOutputLength: remaining);
      if (unpacked == null) {
        // Expansion cap exceeded: fail closed.
        return '';
      }
      if (unpacked.isNotEmpty) {
        if (found) {
          buffer.write('\n');
          totalLen += 1;
        }
        buffer.write(unpacked);
        totalLen += unpacked.length;
        found = true;
      }
    }
    return found ? buffer.toString() : '';
  }

  /// Linear-time `O(N)` scanner locating Dean Edwards packed argument tuples:
  /// `}\s*\(\s*'<payload>'\s*,\s*<radix>\s*,\s*<count>\s*,\s*'<symtab>'\.split\s*\(\s*'\|'\s*\)`.
  static Iterable<_PackedTuple> _scanPackedTuples(String input) sync* {
    const marker = '.split';
    var scanPos = 0;
    var minSearchStart = 0;

    while (scanPos < input.length) {
      final int splitIdx = input.indexOf(marker, scanPos);
      if (splitIdx < 0) break;
      scanPos = splitIdx + marker.length;

      // Match `.split\s*\(\s*'\|'\s*\)` forward from `splitIdx + marker.length`.
      final int tupleEnd = _matchSplitPipeCall(input, scanPos);
      if (tupleEnd < 0) continue;

      // Immediately preceding `.split` must be the closing `'` of `'<symtab>'`.
      final int symClose = splitIdx - 1;
      if (symClose < minSearchStart || input.codeUnitAt(symClose) != 0x27) continue;
      if (!_isUnescapedQuote(input, symClose, minSearchStart)) continue;

      // Locate opening `'` of `'<symtab>'` (no embedded single quotes).
      var symOpen = -1;
      for (int i = symClose - 1; i >= minSearchStart; i--) {
        if (input.codeUnitAt(i) == 0x27) {
          symOpen = i;
          break;
        }
      }
      if (symOpen < minSearchStart || symOpen + 1 >= symClose) continue;

      // Parse backwards before `symOpen`: `, <count> , <radix> , '`
      int pos = _skipWsBack(input, symOpen - 1, minSearchStart);
      if (pos < minSearchStart || input.codeUnitAt(pos) != 0x2C) continue; // ','
      pos = _skipWsBack(input, pos - 1, minSearchStart);

      final int countEnd = pos + 1;
      while (pos >= minSearchStart && _isDigit(input.codeUnitAt(pos))) {
        pos--;
      }
      final int countStart = pos + 1;
      if (countStart >= countEnd) continue;

      pos = _skipWsBack(input, pos, minSearchStart);
      if (pos < minSearchStart || input.codeUnitAt(pos) != 0x2C) continue; // ','
      pos = _skipWsBack(input, pos - 1, minSearchStart);

      final int radixEnd = pos + 1;
      while (pos >= minSearchStart && _isDigit(input.codeUnitAt(pos))) {
        pos--;
      }
      final int radixStart = pos + 1;
      if (radixStart >= radixEnd) continue;

      pos = _skipWsBack(input, pos, minSearchStart);
      if (pos < minSearchStart || input.codeUnitAt(pos) != 0x2C) continue; // ','
      pos = _skipWsBack(input, pos - 1, minSearchStart);
      if (pos < minSearchStart || input.codeUnitAt(pos) != 0x27) continue; // closing `'` of payload
      if (!_isUnescapedQuote(input, pos, minSearchStart)) continue;
      final payloadClose = pos;

      // Scan backwards to the matching unescaped opening `'` of payload.
      final int payloadOpen = _findUnescapedQuoteBack(input, payloadClose - 1, minSearchStart);
      if (payloadOpen < minSearchStart) continue;

      // Verify `}\s*\(\s*` immediately precedes `payloadOpen`.
      pos = _skipWsBack(input, payloadOpen - 1, minSearchStart);
      if (pos < minSearchStart || input.codeUnitAt(pos) != 0x28) continue; // '('
      pos = _skipWsBack(input, pos - 1, minSearchStart);
      if (pos < minSearchStart || input.codeUnitAt(pos) != 0x7D) continue; // '}'

      final int? radix = int.tryParse(input.substring(radixStart, radixEnd));
      if (radix == null) continue;

      final String rawPayload = input.substring(payloadOpen + 1, payloadClose);
      final String symtabStr = input.substring(symOpen + 1, symClose);

      minSearchStart = tupleEnd;
      scanPos = tupleEnd;
      yield _PackedTuple(
        payload: rawPayload.replaceAll(r"\'", "'").replaceAll(r'\\', r'\'),
        radix: radix,
        symtab: symtabStr.split('|'),
      );
    }
  }

  static int _matchSplitPipeCall(String input, int start) {
    int i = _skipWsForward(input, start);
    if (i >= input.length || input.codeUnitAt(i) != 0x28) return -1; // '('
    i = _skipWsForward(input, i + 1);
    if (i + 3 > input.length ||
        input.codeUnitAt(i) != 0x27 ||
        input.codeUnitAt(i + 1) != 0x7C ||
        input.codeUnitAt(i + 2) != 0x27) {
      return -1; // "'|'"
    }
    i = _skipWsForward(input, i + 3);
    if (i >= input.length || input.codeUnitAt(i) != 0x29) return -1; // ')'
    return i + 1;
  }

  static bool _isWs(int c) => c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0B || c == 0x0C;

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  static bool _isWordChar(int c) =>
      (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F;

  static int _skipWsForward(String s, int index) {
    var i = index;
    while (i < s.length && _isWs(s.codeUnitAt(i))) {
      i++;
    }
    return i;
  }

  static int _skipWsBack(String s, int index, int minIndex) {
    var i = index;
    while (i >= minIndex && _isWs(s.codeUnitAt(i))) {
      i--;
    }
    return i;
  }

  static bool _isUnescapedQuote(String s, int quoteIndex, int minIndex) {
    var backslashes = 0;
    for (int i = quoteIndex - 1; i >= minIndex && s.codeUnitAt(i) == 0x5C; i--) {
      backslashes++;
    }
    return backslashes.isEven;
  }

  static int _findUnescapedQuoteBack(String s, int start, int minIndex) {
    var i = start;
    while (i >= minIndex) {
      if (s.codeUnitAt(i) == 0x27) {
        var backslashes = 0;
        for (int j = i - 1; j >= minIndex && s.codeUnitAt(j) == 0x5C; j--) {
          backslashes++;
        }
        if (backslashes.isEven) return i;
        i -= backslashes + 1;
        continue;
      }
      i--;
    }
    return -1;
  }

  static String? _expandTuple(_PackedTuple tuple, {required int maxOutputLength}) {
    final String payload = tuple.payload;
    final int radix = tuple.radix;
    final List<String> symtab = tuple.symtab;
    if (symtab.isEmpty) return null;

    final out = StringBuffer();
    var outLen = 0;
    final int maxIndex = symtab.length - 1;
    var i = 0;
    while (i < payload.length) {
      if (_isWordChar(payload.codeUnitAt(i))) {
        final start = i;
        i++;
        while (i < payload.length && _isWordChar(payload.codeUnitAt(i))) {
          i++;
        }
        final String word = payload.substring(start, i);
        final int idx = _unbase(word, radix, maxIndex);
        final String replacement = (idx >= 0 && idx < symtab.length && symtab[idx].isNotEmpty) ? symtab[idx] : word;
        if (outLen + replacement.length > maxOutputLength) return null;
        out.write(replacement);
        outLen += replacement.length;
      } else {
        final start = i;
        i++;
        while (i < payload.length && !_isWordChar(payload.codeUnitAt(i))) {
          i++;
        }
        final int gapLen = i - start;
        if (outLen + gapLen > maxOutputLength) return null;
        out.write(payload.substring(start, i));
        outLen += gapLen;
      }
    }
    return out.toString();
  }

  static const String _alphabet62 = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';

  static int _unbase(String word, int radix, int maxIndex) {
    var result = 0;
    for (var i = 0; i < word.length; i++) {
      final int digit = _alphabet62.indexOf(word[i]);
      if (digit < 0 || digit >= radix) return -1;
      if (result > (maxIndex - digit) ~/ radix) return -1;
      result = result * radix + digit;
    }
    return result;
  }
}

final class _PackedTuple {
  const _PackedTuple({required this.payload, required this.radix, required this.symtab});

  final String payload;
  final int radix;
  final List<String> symtab;
}
