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

  /// Mangayomi's `MBridge.regExp(expression, source, replace, type, group)`.
  ///
  /// `type == 0`: replace all matches with [replace].
  /// `type == 1`: extract capture [group] from first match.
  static String regExp(String expression, String source, String replace, int type, int group) {
    try {
      final regex = RegExp(expression);
      if (type == 0) return source.replaceAll(regex, replace);
      final RegExpMatch? match = regex.firstMatch(source);
      if (match == null) return '';
      return group <= match.groupCount ? (match.group(group) ?? '') : '';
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
