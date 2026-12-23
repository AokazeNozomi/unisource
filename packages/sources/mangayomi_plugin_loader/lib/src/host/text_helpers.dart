import 'dart:convert';

import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Shared Mangayomi string, regex, URL, JSON-map, and status helpers exposed
/// to both JS and Dart extensions (`MBridge` parity).
abstract final class MangayomiTextHelpers {
  static String substringAfter(String text, String pattern) {
    final int idx = text.indexOf(pattern);
    if (idx == -1) return text;
    return text.substring(idx + pattern.length);
  }

  static String substringAfterLast(String text, String pattern) {
    final int idx = text.lastIndexOf(pattern);
    if (idx == -1) return text;
    return text.substring(idx + pattern.length);
  }

  static String substringBefore(String text, String pattern) {
    final int idx = text.indexOf(pattern);
    if (idx == -1) return text;
    return text.substring(0, idx);
  }

  static String substringBeforeLast(String text, String pattern) {
    final int idx = text.lastIndexOf(pattern);
    if (idx == -1) return text;
    return text.substring(0, idx);
  }

  static String substringBetween(String text, String left, String right) {
    final int start = text.indexOf(left);
    if (start == -1) return '';
    final int leftEnd = start + left.length;
    final int end = text.indexOf(right, leftEnd);
    if (end == -1) return '';
    return text.substring(leftEnd, end);
  }

  /// Strips scheme + authority from a URL, matching Mangayomi's
  /// `String.getUrlWithoutDomain`.
  static String getUrlWithoutDomain(String url) {
    final Uri? parsed = Uri.tryParse(url.trim());
    if (parsed == null || !parsed.hasScheme) return url;
    final buffer = StringBuffer(parsed.path.isEmpty ? '/' : parsed.path);
    if (parsed.hasQuery) buffer.write('?${parsed.query}');
    if (parsed.hasFragment) buffer.write('#${parsed.fragment}');
    return buffer.toString();
  }

  /// Reads [attr] from a JSON object string [source], matching Mangayomi's
  /// `MBridge.getMapValue`.
  static String getMapValue(String source, String attr, {bool encode = false}) {
    try {
      final Object? decoded = jsonDecode(source);
      if (decoded is! Map<Object?, Object?>) return '';
      final Object? val = decoded[attr];
      if (val == null) return '';
      return encode ? jsonEncode(val) : val.toString();
    } on Object {
      return '';
    }
  }

  /// Maps a site status label against a list of Mangayomi status lookup maps,
  /// matching `MBridge.parseStatus(status, statusList)`.
  static MStatus parseStatus(String status, List<Object?> statusList) {
    final String needle = status.trim().toLowerCase();
    for (final entry in statusList) {
      if (entry is! Map<Object?, Object?>) continue;
      for (final MapEntry<Object?, Object?> pair in entry.entries) {
        if ('${pair.key}'.trim().toLowerCase() == needle) {
          return MStatus.fromRaw(pair.value);
        }
      }
    }
    return MStatus.fromRaw(status);
  }

  /// Maximum regex pattern length allowed for host-side Dart regex evaluation.
  static const int maxRegexPatternLength = 512;

  /// Maximum input length allowed for host-side Dart regex evaluation (64 KiB).
  static const int maxRegexInputLength = 64 * 1024;

  /// Maximum number of repeating quantifiers permitted in a single host regex.
  static const int maxRepeatingQuantifiers = 4;

  /// Maximum number of non-repeating branching constructs (optional `?`/`{0,1}`
  /// quantifiers and `|` alternation operators) permitted in a single host
  /// regex, bounding worst-case non-repeating branching to 2^8 = 256 paths.
  static const int maxNonRepeatingBranching = 8;

  /// Returns `true` if [pattern] exceeds [maxRegexPatternLength] or contains
  /// common catastrophic backtracking patterns (nested quantifiers including
  /// optional inner quantifiers such as `(a+)+` or `^(a?a?a)+b$`, quantified
  /// alternations such as `(a|aa)+`, excessive non-repeating branching such as
  /// `a?`×40 or `(?:a|aa)`×35, lookarounds, numeric or named backreferences,
  /// excessive repeating quantifiers, or adjacent overlapping repeating
  /// quantifiers such as `.*.*`, `a+a+`, `\w+\w+`, or `[\s\S]*[\s\S]*`).
  static bool isPotentiallyCatastrophicRegex(String pattern) {
    if (pattern.length > maxRegexPatternLength) return true;
    final groupStack = <_RegexGroupFrame>[_RegexGroupFrame(entryReachable: <_RegexAtom>{})];
    final reachableRepeating = <_RegexAtom>{};
    var totalRepeatingQuantifiers = 0;
    var totalBranching = 0;

    /// Parses a quantifier starting at [index]. Returns
    /// `(end, repeating, nullable, branching)` or `null` if [index] does not
    /// start a quantifier.
    ({int end, bool repeating, bool nullable, bool branching, bool unsafe})? matchQuantifier(int index) {
      if (index >= pattern.length) return null;
      final String ch = pattern[index];
      if (ch == '+') {
        int next = index + 1;
        if (next < pattern.length && (pattern[next] == '?' || pattern[next] == '+')) next++;
        return (end: next, repeating: true, nullable: false, branching: false, unsafe: false);
      }
      if (ch == '*') {
        int next = index + 1;
        if (next < pattern.length && (pattern[next] == '?' || pattern[next] == '+')) next++;
        return (end: next, repeating: true, nullable: true, branching: false, unsafe: false);
      }
      if (ch == '?') {
        int next = index + 1;
        if (next < pattern.length && (pattern[next] == '?' || pattern[next] == '+')) next++;
        return (end: next, repeating: false, nullable: true, branching: true, unsafe: false);
      }
      if (ch == '{') {
        final int close = pattern.indexOf('}', index + 1);
        if (close > index + 1) {
          final String spec = pattern.substring(index + 1, close);
          final RegExpMatch? m = RegExp(r'^(\d+)(?:,(\d*))?$').firstMatch(spec);
          if (m != null) {
            final int? min = int.tryParse(m.group(1)!);
            final String? maxStr = m.group(2);
            final int? max = (maxStr != null && maxStr.isNotEmpty) ? int.tryParse(maxStr) : null;
            final bool overflow = min == null || (maxStr != null && maxStr.isNotEmpty && max == null);
            final bool repeating = overflow || (maxStr == null ? min > 1 : (maxStr.isEmpty || max! > 1));
            final nullable = min == 0;
            final bool branching = !repeating && nullable && maxStr != null && max == 1;
            int next = close + 1;
            if (next < pattern.length && (pattern[next] == '?' || pattern[next] == '+')) next++;
            return (end: next, repeating: repeating, nullable: nullable, branching: branching, unsafe: overflow);
          }
        }
      }
      return null;
    }

    bool applyQuantifier(
      _RegexAtom atom,
      ({int end, bool repeating, bool nullable, bool branching, bool unsafe}) quant,
    ) {
      if (quant.unsafe) return true;
      groupStack.last.hasQuantifier = true;
      if (quant.branching) {
        totalBranching++;
        if (totalBranching > maxNonRepeatingBranching) return true;
      }
      if (quant.repeating) {
        totalRepeatingQuantifiers++;
        if (totalRepeatingQuantifiers > maxRepeatingQuantifiers) return true;
        for (final prev in reachableRepeating) {
          if (_regexAtomsOverlap(prev, atom)) return true;
        }
        if (quant.nullable) {
          reachableRepeating.add(atom);
        } else {
          reachableRepeating
            ..clear()
            ..add(atom);
        }
      }
      // Non-repeating quantifiers (`?`, `{0,1}`, `{0}`, `{0,0}`, `{1}`, `{1,1}`)
      // preserve `reachableRepeating` unchanged.
      return false;
    }

    var i = 0;
    while (i < pattern.length) {
      final String ch = pattern[i];

      // Zero-width anchors do not act as distinguishing literal separators.
      if (ch == '^' || ch == r'$') {
        i++;
        continue;
      }

      if (ch == '|') {
        totalBranching++;
        if (totalBranching > maxNonRepeatingBranching) return true;
        final _RegexGroupFrame frame = groupStack.last;
        frame.hasAlternation = true;
        frame.branchUnionReachable.addAll(reachableRepeating);
        reachableRepeating
          ..clear()
          ..addAll(frame.entryReachable);
        i++;
        continue;
      }

      if (ch == '(') {
        groupStack.add(_RegexGroupFrame(entryReachable: Set<_RegexAtom>.of(reachableRepeating)));
        i++;
        // Skip non-capturing / named-group / modifier prefixes like `(?:`,
        // `(?<name>`, or `(?i:` so `?` is not treated as a quantifier inside
        // the group. Reject lookarounds (`(?=`, `(?!`, `(?<=`, `(?<!`) outright
        // because zero-width assertions can disguise overlapping repeating
        // quantifiers and amplify backtracking.
        if (i < pattern.length && pattern[i] == '?') {
          i++;
          if (i < pattern.length) {
            final String next = pattern[i];
            if (next == '=' || next == '!') {
              return true;
            }
            if (next == ':') {
              i++;
            } else if (next == '<') {
              i++;
              if (i < pattern.length && (pattern[i] == '=' || pattern[i] == '!')) {
                return true;
              }
              final int close = pattern.indexOf('>', i);
              if (close >= 0) i = close + 1;
            } else if (next == 'i' || next == 'm' || next == 's' || next == '-') {
              var j = i;
              while (j < pattern.length &&
                  (pattern[j] == 'i' || pattern[j] == 'm' || pattern[j] == 's' || pattern[j] == '-')) {
                j++;
              }
              if (j < pattern.length && pattern[j] == ':') {
                i = j + 1;
              }
            }
          }
        }
        continue;
      }

      if (ch == ')') {
        final _RegexGroupFrame? closed = groupStack.length > 1 ? groupStack.removeLast() : null;
        final bool innerQuant = closed?.hasQuantifier ?? false;
        final bool innerAlt = closed?.hasAlternation ?? false;
        if (closed != null) {
          closed.branchUnionReachable.addAll(reachableRepeating);
          reachableRepeating
            ..clear()
            ..addAll(closed.branchUnionReachable);
        }
        final ({int end, bool repeating, bool nullable, bool branching, bool unsafe})? outerQuant = matchQuantifier(
          i + 1,
        );
        if (outerQuant != null) {
          if (outerQuant.repeating && (innerQuant || innerAlt)) return true;
          if (applyQuantifier(_atomWildcard, outerQuant)) return true;
          if (outerQuant.nullable && closed != null) {
            reachableRepeating.addAll(closed.entryReachable);
          }
          if (innerAlt) groupStack.last.hasAlternation = true;
          i = outerQuant.end;
        } else {
          if (innerQuant) groupStack.last.hasQuantifier = true;
          if (innerAlt) groupStack.last.hasAlternation = true;
          i++;
        }
        continue;
      }

      // Parse one atom: escape sequence, character class, dot, or literal.
      _RegexAtom atom;
      if (ch == r'\') {
        if (i + 1 < pattern.length) {
          final String esc = pattern[i + 1];
          final int nextCode = pattern.codeUnitAt(i + 1);
          if ((nextCode >= 0x31 && nextCode <= 0x39) || esc == 'k') {
            return true; // Numeric and named backreferences are NP-hard in backtracking engines.
          }
          i += 2;
          if (esc == 'b' || esc == 'B') {
            // Word boundary assertion: zero-width, not a literal separator.
            continue;
          }
          switch (esc) {
            case 'd':
              atom = _atomDigit;
            case 'w':
              atom = _atomWord;
            case 's' || 't' || 'n' || 'r' || 'f' || 'v':
              atom = _atomSpace;
            case 'D' || 'W' || 'S':
              atom = _atomWildcard;
            case 'x':
              if (i + 2 <= pattern.length && _isAllHexDigits(pattern, i, i + 2)) {
                i += 2;
              }
              atom = _atomWildcard;
            case 'u':
              if (i < pattern.length && pattern[i] == '{') {
                final int close = pattern.indexOf('}', i + 1);
                if (close > i + 1 && _isAllHexDigits(pattern, i + 1, close)) {
                  i = close + 1;
                }
              } else if (i + 4 <= pattern.length && _isAllHexDigits(pattern, i, i + 4)) {
                i += 4;
              }
              atom = _atomWildcard;
            case 'c':
              if (i < pattern.length && _isAsciiLetter(pattern.codeUnitAt(i))) {
                i++;
              }
              atom = _atomWildcard;
            case 'p' || 'P':
              if (i < pattern.length && pattern[i] == '{') {
                final int close = pattern.indexOf('}', i + 1);
                if (close > i + 1 && _isUnicodePropertyBody(pattern, i + 1, close)) {
                  i = close + 1;
                }
              }
              atom = _atomWildcard;
            case '0':
              // Consume up to 2 trailing octal digits (`\0`, `\040`, `\011`)
              // and treat conservatively as wildcard.
              for (var oct = 0; oct < 2 && i < pattern.length; oct++) {
                final int c = pattern.codeUnitAt(i);
                if (c >= 0x30 && c <= 0x37) {
                  i++;
                } else {
                  break;
                }
              }
              atom = _atomWildcard;
            default:
              atom = _atomLiteral(nextCode);
          }
        } else {
          i++;
          atom = _atomLiteral(0x5C);
        }
      } else if (ch == '[') {
        i++;
        while (i < pattern.length) {
          if (pattern[i] == r'\' && i + 1 < pattern.length) {
            i += 2;
            continue;
          }
          if (pattern[i] == ']') {
            i++;
            break;
          }
          i++;
        }
        atom = _atomWildcard;
      } else if (ch == '.') {
        i++;
        atom = _atomWildcard;
      } else {
        atom = _atomLiteral(pattern.codeUnitAt(i));
        i++;
      }

      final ({int end, bool repeating, bool nullable, bool branching, bool unsafe})? quant = matchQuantifier(i);
      if (quant != null) {
        if (applyQuantifier(atom, quant)) return true;
        i = quant.end;
      } else {
        // Only remove repeating atoms provably disjoint from this required
        // atom; overlapping atoms stay reachable across intervening literals
        // (e.g. `^.*a.*a.*b$` or `^a+aa+b$`).
        reachableRepeating.removeWhere((_RegexAtom prev) => !_regexAtomsOverlap(prev, atom));
      }
    }
    return false;
  }

  static bool _isHexDigit(int c) => (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x46) || (c >= 0x61 && c <= 0x66);

  static bool _isAllHexDigits(String s, int start, int end) {
    if (start >= end) return false;
    for (var j = start; j < end; j++) {
      if (!_isHexDigit(s.codeUnitAt(j))) return false;
    }
    return true;
  }

  static bool _isAsciiLetter(int c) => (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

  static bool _isUnicodePropertyBody(String s, int start, int end) {
    if (start >= end) return false;
    for (var j = start; j < end; j++) {
      final int c = s.codeUnitAt(j);
      final bool ok = _isAsciiLetter(c) || (c >= 0x30 && c <= 0x39) || c == 0x5F /* _ */ || c == 0x3D /* = */;
      if (!ok) return false;
    }
    return true;
  }

  static bool _regexAtomsOverlap(_RegexAtom a, _RegexAtom b) {
    if (a.kind == _RegexAtomKind.wildcard || b.kind == _RegexAtomKind.wildcard) return true;
    if (a.kind == b.kind) {
      if (a.kind != _RegexAtomKind.literal) return true;
      return a.codeUnit == b.codeUnit;
    }
    if (a.kind == _RegexAtomKind.literal) return _literalInClass(a.codeUnit, b.kind);
    if (b.kind == _RegexAtomKind.literal) return _literalInClass(b.codeUnit, a.kind);
    // Remaining distinct shorthands: digit & word overlap (`\d` ⊂ `\w`);
    // space is disjoint from both digit and word.
    return (a.kind == _RegexAtomKind.digit && b.kind == _RegexAtomKind.word) ||
        (a.kind == _RegexAtomKind.word && b.kind == _RegexAtomKind.digit);
  }

  static bool _isEcmaScriptWhitespace(int c) =>
      c == 0x20 ||
      (c >= 0x09 && c <= 0x0D) ||
      c == 0xA0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200A) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202F ||
      c == 0x205F ||
      c == 0x3000 ||
      c == 0xFEFF;

  static int? _foldLiteralCodeUnit(int c) {
    if (c < 0x80) {
      return (c >= 0x41 && c <= 0x5A) ? c + 32 : c;
    }
    // Special cross-ASCII or multi-char Unicode case-folding points
    // (ß, İ, ı, ſ, Kelvin sign K) are treated conservatively as wildcard.
    if (c == 0x00DF || c == 0x0130 || c == 0x0131 || c == 0x017F || c == 0x212A) {
      return null;
    }
    final ch = String.fromCharCode(c);
    final String lower = ch.toLowerCase();
    final String upper = ch.toUpperCase();
    if (lower.length != 1 || upper.length != 1) return null;
    if (upper.toLowerCase() != lower || lower.toUpperCase() != upper) return null;
    if (lower.codeUnitAt(0) < 0x80 || upper.codeUnitAt(0) < 0x80) return null;
    return lower.codeUnitAt(0);
  }

  static bool _literalInClass(int c, _RegexAtomKind kind) => switch (kind) {
    _RegexAtomKind.digit => c >= 0x30 && c <= 0x39,
    _RegexAtomKind.word =>
      (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == 0x5F,
    _RegexAtomKind.space => _isEcmaScriptWhitespace(c),
    _RegexAtomKind.wildcard => true,
    _RegexAtomKind.literal => false,
  };

  /// Compiles [pattern] into a [RegExp] if it passes length and catastrophic
  /// backtracking checks, or returns `null` if unsafe or invalid.
  static RegExp? compileSafeRegExp(String pattern, {bool caseSensitive = true}) {
    if (isPotentiallyCatastrophicRegex(pattern)) return null;
    try {
      return RegExp(pattern, caseSensitive: caseSensitive);
    } on Object {
      return null;
    }
  }

  /// Mangayomi's `MBridge.regExp(expression, source, replace, type, group)`.
  ///
  /// `type == 0`: replace all matches with [replace].
  /// `type == 1`: extract capture [group] from first match.
  static String regExp(String expression, String source, String replace, int type, int group) {
    if (source.length > maxRegexInputLength) return '';
    final RegExp? regex = compileSafeRegExp(expression);
    if (regex == null) return '';
    try {
      if (type == 0) return source.replaceAll(regex, replace);
      final RegExpMatch? match = regex.firstMatch(source);
      if (match == null) return '';
      return group >= 0 && group <= match.groupCount ? (match.group(group) ?? '') : '';
    } on Object {
      return '';
    }
  }

  /// Sorts a list of maps by [value] key (`type == 0` ascending, else
  /// descending), matching `MBridge.sortMapList`.
  static List<Map<String, Object?>> sortMapList(List<Object?> list, String value, int type) {
    final maps = <Map<String, Object?>>[
      for (final Object? item in list)
        if (item is Map<Object?, Object?>) Map<String, Object?>.from(item),
    ];
    maps.sort((Map<String, Object?> a, Map<String, Object?> b) {
      final Object? va = a[value];
      final Object? vb = b[value];
      final int cmp;
      if (va is num && vb is num) {
        cmp = va.compareTo(vb);
      } else {
        cmp = '${va ?? ''}'.compareTo('${vb ?? ''}');
      }
      return type == 0 ? cmp : -cmp;
    });
    return maps;
  }
}

final class _RegexGroupFrame {
  _RegexGroupFrame({required this.entryReachable});

  bool hasQuantifier = false;
  bool hasAlternation = false;
  final Set<_RegexAtom> entryReachable;
  final Set<_RegexAtom> branchUnionReachable = <_RegexAtom>{};
}

enum _RegexAtomKind { wildcard, digit, word, space, literal }

typedef _RegexAtom = ({_RegexAtomKind kind, int codeUnit});

const _RegexAtom _atomWildcard = (kind: _RegexAtomKind.wildcard, codeUnit: 0);
const _RegexAtom _atomDigit = (kind: _RegexAtomKind.digit, codeUnit: 0);
const _RegexAtom _atomWord = (kind: _RegexAtomKind.word, codeUnit: 0);
const _RegexAtom _atomSpace = (kind: _RegexAtomKind.space, codeUnit: 0);

_RegexAtom _atomLiteral(int codeUnit) {
  final int? folded = MangayomiTextHelpers._foldLiteralCodeUnit(codeUnit);
  if (folded == null) return _atomWildcard;
  return (kind: _RegexAtomKind.literal, codeUnit: folded);
}
