/// Content category targeted by a Mangayomi extension (`itemType` in
/// `index.json`).
enum MangayomiItemType {
  manga(0, 'manga'),
  anime(1, 'anime'),
  novel(2, 'novel'),
  game(4, 'game');

  const MangayomiItemType(this.code, this.wire);

  final int code;
  final String wire;

  /// Parses an integer code or string name; falls back to [manga] when
  /// [isManga] is `true` and [raw] is absent.
  static MangayomiItemType? fromRaw(Object? raw, {bool? isManga}) {
    if (raw is num) {
      final int code = raw.toInt();
      for (final MangayomiItemType t in values) {
        if (t.code == code) return t;
      }
      return null;
    }
    if (raw is String) {
      final String normalized = raw.trim().toLowerCase();
      final int? numeric = int.tryParse(normalized);
      if (numeric != null) return fromRaw(numeric, isManga: isManga);
      for (final MangayomiItemType t in values) {
        if (t.wire == normalized) return t;
      }
      return null;
    }
    if (raw == null && isManga == true) return manga;
    return null;
  }
}

/// Implementation language of a Mangayomi extension (`sourceCodeLanguage` in
/// `index.json`).
enum MangayomiSourceLanguage {
  dart(0, 'mangayomi-dart', 'mangayomi-dart'),
  javascript(1, 'mangayomi-js', 'mangayomi-js');

  const MangayomiSourceLanguage(this.code, this.wire, this.artifactKind);

  final int code;
  final String wire;
  final String artifactKind;

  static MangayomiSourceLanguage? fromRaw(Object? raw) {
    if (raw is num) {
      final int code = raw.toInt();
      for (final MangayomiSourceLanguage l in values) {
        if (l.code == code) return l;
      }
      return null;
    }
    if (raw is String) {
      final String normalized = raw.trim().toLowerCase();
      final int? numeric = int.tryParse(normalized);
      if (numeric != null) return fromRaw(numeric);
      return switch (normalized) {
        'dart' || 'mangayomi-dart' => dart,
        'js' || 'javascript' || 'mangayomi-js' => javascript,
        _ => null,
      };
    }
    return null;
  }

  static MangayomiSourceLanguage? fromArtifactKind(String kind) {
    for (final MangayomiSourceLanguage l in values) {
      if (l.artifactKind == kind) return l;
    }
    return null;
  }
}
