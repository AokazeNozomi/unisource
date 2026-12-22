import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/codec/postcard_reader.dart';

/// A filter returned by the WASM `get_filters` export.
class AidokuFilter {
  const AidokuFilter({required this.id, required this.kind, this.title, this.hideFromHeader});
  final String id;
  final String? title;
  final bool? hideFromHeader;
  final AidokuFilterKind kind;
}

/// Discriminated union for the kind of an [AidokuFilter].
sealed class AidokuFilterKind {}

final class AidokuTextFilterKind extends AidokuFilterKind {
  AidokuTextFilterKind({this.placeholder});
  final String? placeholder;
}

final class AidokuSortFilterKind extends AidokuFilterKind {
  AidokuSortFilterKind({
    required this.canAscend,
    required this.options,
    this.defaultValue,
  });
  final bool canAscend;
  final List<String> options;
  final AidokuSortFilterDefault? defaultValue;
}

class AidokuSortFilterDefault {
  const AidokuSortFilterDefault({required this.index, required this.ascending});
  final int index;
  final bool ascending;
}

final class AidokuCheckFilterKind extends AidokuFilterKind {
  AidokuCheckFilterKind({required this.canExclude, this.name, this.defaultValue});
  final String? name;
  final bool canExclude;
  final bool? defaultValue;
}

final class AidokuSelectFilterKind extends AidokuFilterKind {
  AidokuSelectFilterKind({
    required this.isGenre,
    required this.usesTagStyle,
    required this.options,
    this.ids,
    this.defaultValue,
  });
  final bool isGenre;
  final bool usesTagStyle;
  final List<String> options;
  final List<String>? ids;
  final String? defaultValue;
}

final class AidokuMultiSelectFilterKind extends AidokuFilterKind {
  AidokuMultiSelectFilterKind({
    required this.isGenre,
    required this.canExclude,
    required this.usesTagStyle,
    required this.options,
    this.ids,
    this.defaultIncluded,
    this.defaultExcluded,
  });
  final bool isGenre;
  final bool canExclude;
  final bool usesTagStyle;
  final List<String> options;
  final List<String>? ids;
  final List<String>? defaultIncluded;
  final List<String>? defaultExcluded;
}

final class AidokuNoteFilterKind extends AidokuFilterKind {
  AidokuNoteFilterKind({required this.text});
  final String text;
}

final class AidokuRangeFilterKind extends AidokuFilterKind {
  AidokuRangeFilterKind({required this.decimal, this.min, this.max});
  final double? min;
  final double? max;
  final bool decimal;
}

/// Decode a single [AidokuFilter] from postcard.
AidokuFilter decodeAidokuFilter(PostcardReader r) {
  final String id = r.readString();
  final String? title = r.readOption(r.readString);
  final bool? hideFromHeader = r.readOption(r.readBool);
  final AidokuFilterKind kind = decodeAidokuFilterKind(r);
  return AidokuFilter(id: id, title: title, hideFromHeader: hideFromHeader, kind: kind);
}

/// Decode an [AidokuFilterKind] variant.
AidokuFilterKind decodeAidokuFilterKind(PostcardReader r) {
  final int discriminant = r.readVarInt();
  switch (discriminant) {
    case 0: // Text
      return AidokuTextFilterKind(placeholder: r.readOption(r.readString));
    case 1: // Sort
      final bool canAscend = r.readBool();
      final List<String> options = r.readList(r.readString);
      final AidokuSortFilterDefault? defaultValue = r.readOption(
        () => AidokuSortFilterDefault(
          index: r.readSignedVarInt(),
          ascending: r.readBool(),
        ),
      );
      return AidokuSortFilterKind(canAscend: canAscend, options: options, defaultValue: defaultValue);
    case 2: // Check
      final String? name = r.readOption(r.readString);
      final bool canExclude = r.readBool();
      final bool? defaultValue = r.readOption(r.readBool);
      return AidokuCheckFilterKind(name: name, canExclude: canExclude, defaultValue: defaultValue);
    case 3: // Select
      final bool isGenre = r.readBool();
      final bool usesTagStyle = r.readBool();
      final List<String> options = r.readList(r.readString);
      final List<String>? ids = r.readOption(() => r.readList(r.readString));
      final String? defaultValue = r.readOption(r.readString);
      return AidokuSelectFilterKind(
        isGenre: isGenre,
        usesTagStyle: usesTagStyle,
        options: options,
        ids: ids,
        defaultValue: defaultValue,
      );
    case 4: // MultiSelect
      final bool isGenre = r.readBool();
      final bool canExclude = r.readBool();
      final bool usesTagStyle = r.readBool();
      final List<String> options = r.readList(r.readString);
      final List<String>? ids = r.readOption(() => r.readList(r.readString));
      final List<String>? defaultIncluded = r.readOption(() => r.readList(r.readString));
      final List<String>? defaultExcluded = r.readOption(() => r.readList(r.readString));
      return AidokuMultiSelectFilterKind(
        isGenre: isGenre,
        canExclude: canExclude,
        usesTagStyle: usesTagStyle,
        options: options,
        ids: ids,
        defaultIncluded: defaultIncluded,
        defaultExcluded: defaultExcluded,
      );
    case 5: // Note
      return AidokuNoteFilterKind(text: r.readString());
    case 6: // Range
      final double? min = r.readOption(r.readF32);
      final double? max = r.readOption(r.readF32);
      final bool decimal = r.readBool();
      return AidokuRangeFilterKind(min: min, max: max, decimal: decimal);
    default:
      throw FormatException('Unknown AidokuFilterKind discriminant: $discriminant');
  }
}

/// Decode a `get_filters` result payload into a list of [AidokuFilter].
List<AidokuFilter>? decodeFilterListResult(Uint8List bytes) {
  if (bytes.isEmpty) return null;
  try {
    final r = PostcardReader(bytes);
    return r.readList(() => decodeAidokuFilter(r));
  } on Object {
    return null;
  }
}

// ---------------------------------------------------------------------------
// AidokuSetting — returned by get_settings export
// ---------------------------------------------------------------------------
