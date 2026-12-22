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

    // Relative time ("2 hours ago", "yesterday", "just now", etc.).
    final DateTime? relative = _parseRelative(input, reference);
    if (relative != null) return relative.millisecondsSinceEpoch.toString();

    // Explicit source format first.
    if (format.isNotEmpty) {
      final DateTime? parsed = _tryDateFormat(input, format, locale);
      if (parsed != null) return parsed.toUtc().millisecondsSinceEpoch.toString();
    }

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
        return df.parseLoose(input, true);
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
    final RegExpMatch? match = RegExp(r'(\d+)').firstMatch(lower);
    if (match == null) return null;
    final int amount = int.tryParse(match.group(1)!) ?? 0;
    if (amount <= 0) return null;
    if (RegExp(r'\b(sec|second|seconds|s|seg)\b').hasMatch(lower)) {
      return reference.subtract(Duration(seconds: amount));
    }
    if (RegExp(r'\b(min|mins|minute|minutes|m)\b').hasMatch(lower)) {
      return reference.subtract(Duration(minutes: amount));
    }
    if (RegExp(r'\b(hr|hrs|hour|hours|h|hora|horas|heure|heures)\b').hasMatch(lower)) {
      return reference.subtract(Duration(hours: amount));
    }
    if (RegExp(r'\b(day|days|d|dia|dias|día|días|jour|jours)\b').hasMatch(lower)) {
      return reference.subtract(Duration(days: amount));
    }
    if (RegExp(r'\b(week|weeks|wk|wks|w|semana|semanas|semaine|semaines)\b').hasMatch(lower)) {
      return reference.subtract(Duration(days: amount * 7));
    }
    if (RegExp(r'\b(month|months|mo|mos|mes|meses|mois)\b').hasMatch(lower)) {
      return reference.subtract(Duration(days: amount * 30));
    }
    if (RegExp(r'\b(year|years|yr|yrs|y|año|años|an|ans)\b').hasMatch(lower)) {
      return reference.subtract(Duration(days: amount * 365));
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
