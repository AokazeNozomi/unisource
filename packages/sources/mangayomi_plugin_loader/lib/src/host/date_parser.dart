import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart';

/// Mangayomi `parseDates(values, dateFormat, dateFormatLocale)` implementation.
///
/// Converts absolute and relative date strings into epoch-millisecond strings
/// (matching Mangayomi's `MBridge.parseDates`). Accepts an optional `now` clock
/// so tests remain deterministic.
abstract final class MangayomiDateParser {
  static bool _localesInitialized = false;

  static const List<String> _numericFormats = <String>[
    'yyyy-MM-dd',
    'dd/MM/yyyy',
    'MM/dd/yyyy',
    'yyyy/MM/dd',
    'dd-MM-yyyy',
    'MM-dd-yyyy',
    'dd.MM.yyyy',
    'MM.dd.yyyy',
    'yyyy.MM.dd',
    'd/M/yyyy',
    'M/d/yyyy',
    'yyyy/M/d',
    'd-M-yyyy',
    'M-d-yyyy',
    'yyyy-M-d',
    'd.M.yyyy',
    'M.d.yyyy',
    'yyyy.M.d',
  ];

  static const List<String> _textualFormats = <String>[
    'dd MMMM yyyy',
    'MMMM dd, yyyy',
    'MMMM d, yyyy',
    'yyyy MMMM dd',
    'dd MMM yyyy',
    'MMM dd, yyyy',
    'MMM d, yyyy',
    'MMM dd yyyy',
    'yyyy MMM dd',
    'd MMMM yyyy',
    'd MMM yyyy',
    'dd MMMM, yyyy',
    'd MMMM, yyyy',
    "dd 'de' MMMM 'de' yyyy",
  ];

  /// Parses [values] into epoch-millisecond decimal strings.
  static List<String> parseDates(
    List<Object?> values,
    String dateFormat,
    String dateFormatLocale, {
    DateTime? now,
  }) {
    _ensureLocales();
    final DateTime reference = (now ?? DateTime.now()).toUtc();
    return <String>[
      for (final Object? raw in values)
        _parseSingle('${raw ?? ''}'.trim(), dateFormat.trim(), dateFormatLocale.trim(), reference),
    ];
  }

  static String _parseSingle(String input, String format, String locale, DateTime reference) {
    if (input.isEmpty) return reference.millisecondsSinceEpoch.toString();

    // Pure epoch seconds or milliseconds.
    final int? numeric = int.tryParse(input);
    if (numeric != null) {
      final int ms = numeric.abs() < 100000000000 ? numeric * 1000 : numeric;
      return ms.toString();
    }

    // ISO-8601 fast path.
    final DateTime? iso = DateTime.tryParse(input);
    if (iso != null) return iso.toUtc().millisecondsSinceEpoch.toString();

    // Explicit source format before relative heuristics so strings matching
    // the source's declared format are never hijacked by short unit letters.
    if (format.isNotEmpty) {
      final DateTime? parsed = _tryDateFormat(input, format, locale);
      if (parsed != null) return parsed.toUtc().millisecondsSinceEpoch.toString();
    }

    // Relative time ("2 hours ago", "yesterday", "just now", etc.).
    final DateTime? relative = _parseRelative(input, reference);
    if (relative != null) return relative.millisecondsSinceEpoch.toString();

    // Common fallback formats.
    for (final candidate in <String>[..._numericFormats, ..._textualFormats]) {
      final DateTime? parsed = _tryDateFormat(input, candidate, locale);
      if (parsed != null) return parsed.toUtc().millisecondsSinceEpoch.toString();
    }

    return reference.millisecondsSinceEpoch.toString();
  }

  static DateTime? _tryDateFormat(String input, String pattern, String locale) {
    final localesToTry = <String?>[
      if (locale.isNotEmpty) locale,
      if (locale.contains('_')) locale.split('_').first,
      'en_US',
      null,
    ];
    for (final loc in localesToTry) {
      try {
        final df = loc == null ? DateFormat(pattern) : DateFormat(pattern, loc);
        return df.parseStrict(input, true);
      } on Object {
        // Try next locale/pattern.
      }
    }
    return null;
  }

  static DateTime? _parseRelative(String input, DateTime reference) {
    final String lower = input.toLowerCase();
    if (lower.contains('just now') || lower == 'now' || lower == 'today' || lower == 'hoy' || lower == "aujourd'hui") {
      return reference;
    }
    if (lower.contains('yesterday') || lower == 'ayer' || lower == 'hier') {
      return reference.subtract(const Duration(days: 1));
    }

    int? matchAmount(RegExp pattern) {
      final RegExpMatch? m = pattern.firstMatch(lower);
      if (m == null) return null;
      final int? n = int.tryParse(m.group(1)!);
      return (n != null && n > 0) ? n : null;
    }

    if (matchAmount(RegExp(r'\b(\d+)\s*(?:seconds?|secs?|seg|s)\b')) case final int n) {
      return reference.subtract(Duration(seconds: n));
    }
    if (matchAmount(RegExp(r'\b(\d+)\s*(?:minutes?|mins?|min|m)\b')) case final int n) {
      return reference.subtract(Duration(minutes: n));
    }
    if (matchAmount(RegExp(r'\b(\d+)\s*(?:hours?|hrs?|hr|horas?|heures?|h)\b')) case final int n) {
      return reference.subtract(Duration(hours: n));
    }
    if (matchAmount(RegExp(r'\b(\d+)\s*(?:days?|d[ií]as?|jours?|d)\b')) case final int n) {
      return reference.subtract(Duration(days: n));
    }
    if (matchAmount(RegExp(r'\b(\d+)\s*(?:weeks?|wks?|wk|semanas?|semaines?|w)\b')) case final int n) {
      return reference.subtract(Duration(days: n * 7));
    }
    if (matchAmount(RegExp(r'\b(\d+)\s*(?:months?|mos?|mo|mes(?:es)?|mois)\b')) case final int n) {
      return reference.subtract(Duration(days: n * 30));
    }
    if (matchAmount(RegExp(r'\b(\d+)\s*(?:years?|yrs?|yr|a[ñn]os?|ans?|y)\b')) case final int n) {
      return reference.subtract(Duration(days: n * 365));
    }
    return null;
  }

  static void _ensureLocales() {
    if (_localesInitialized) return;
    _localesInitialized = true;
    // Initialize formatting symbols synchronously for common locales via
    // initializeDateFormatting (which completes synchronously for in-memory
    // built-in locale data on Dart VM).
    initializeDateFormatting();
  }
}
