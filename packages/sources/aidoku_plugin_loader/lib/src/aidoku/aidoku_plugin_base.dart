import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aix_parser.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_reader.dart';
import 'package:aidoku_plugin_loader/src/codec/postcard_writer.dart';
import 'package:aidoku_plugin_loader/src/models/filter.dart';
import 'package:aidoku_plugin_loader/src/models/filter_info.dart';
import 'package:aidoku_plugin_loader/src/models/language_info.dart';
import 'package:aidoku_plugin_loader/src/models/manga.dart';
import 'package:aidoku_plugin_loader/src/models/page.dart';
import 'package:aidoku_plugin_loader/src/models/setting_item.dart';
import 'package:aidoku_plugin_loader/src/models/source_info.dart';
import 'package:meta/meta.dart';

/// Builds the postcard-encoded initial `defaults` map for an Aidoku `.aix`
/// bundle, merging `settings.json` defaults, default languages, and caller
/// overrides. Shared between native and web plugin loaders.
Map<String, Object> buildAidokuInitialDefaults(AixBundle bundle, Map<String, dynamic>? defaults) {
  final List<SettingItem> settings = bundle.settings ?? const <SettingItem>[];
  final String sourceId = bundle.sourceInfo.id;
  final initialDefaults = Map<String, Object>.from(
    flattenSettingDefaults(settings, sourceId: sourceId),
  );
  // Mirror Swift Source.loadSettings() defaultLanguages selection.
  List<String> defaultLanguages = bundle.languageInfos
      .where((LanguageInfo l) => l.isDefault ?? false)
      .map((LanguageInfo l) => l.effectiveValue)
      .toList();
  if (defaultLanguages.isEmpty && bundle.languageInfos.isNotEmpty) {
    defaultLanguages = <String>[bundle.languageInfos.first.effectiveValue];
  }
  if (bundle.languageSelectType == 'single' && defaultLanguages.length > 1) {
    defaultLanguages = <String>[defaultLanguages.first];
  }
  if (defaultLanguages.isNotEmpty) {
    initialDefaults['$sourceId.languages'] = encodeStringList(defaultLanguages);
  }

  if (defaults != null) {
    for (final MapEntry<String, dynamic> entry in defaults.entries) {
      final key = '$sourceId.${entry.key}';
      final Object? value = entry.value;
      if (value == null) {
        // skip
      } else if (value is bool) {
        initialDefaults[key] = (PostcardWriter()..writeBool(value)).bytes;
      } else if (value is int) {
        initialDefaults[key] = (PostcardWriter()..writeSignedVarInt(value)).bytes;
      } else if (value is Uint8List) {
        initialDefaults[key] = value;
      } else if (value is String) {
        initialDefaults[key] = (PostcardWriter()..writeString(value)).bytes;
      } else {
        // double, List, Map → JSON-encoded as postcard string
        initialDefaults[key] = (PostcardWriter()..writeString(jsonEncode(value))).bytes;
      }
    }
  }
  return initialDefaults;
}

/// Shared base class for native (`aidoku_plugin_io.dart`) and web
/// (`aidoku_plugin_web.dart`) Aidoku WASM plugin hosts.
abstract base class AidokuPluginBase {
  AidokuPluginBase({
    required this.sourceInfo,
    required this.settings,
    required this.filterDefinitions,
  });

  final SourceInfo sourceInfo;

  /// Parsed settings from `settings.json`.
  final List<SettingItem> settings;

  /// Parsed filter definitions from `filters.json`.
  final List<FilterInfo> filterDefinitions;

  /// Default filters derived from `filters.json` default values.
  List<FilterValue> get defaultFilters => filterDefinitions
      .expand((FilterInfo f) => f.type == 'group' ? f.items : <FilterInfo>[f])
      .map((FilterInfo f) => f.toDefaultFilterValue())
      .whereType<FilterValue>()
      .toList();

  final List<String> _warnings = <String>[];
  final StreamController<HomePartialResult> _partialResultsController = StreamController<HomePartialResult>.broadcast();

  /// Partial results stream — pushed by `env::_send_partial_result` during
  /// `get_home` and other streaming exports.
  Stream<HomePartialResult> get partialResults => _partialResultsController.stream;

  /// Returns and clears any host-level warnings accumulated during recent
  /// WASM calls.
  List<String> drainWarnings() {
    final result = List<String>.of(_warnings);
    _warnings.clear();
    return result;
  }

  @protected
  void addWarnings(Iterable<String> warnings) => _warnings.addAll(warnings);

  @protected
  void emitPartialResult(HomePartialResult result) => _partialResultsController.add(result);

  @protected
  void closePartialResults() => _partialResultsController.close();

  /// Executes a zero-argument Aidoku WASM export returning postcard bytes.
  @protected
  Future<Uint8List?> rawGet(String funcName);

  /// Decoded filter definitions from the WASM `get_filters` export.
  Future<List<AidokuFilter>?> getFilters() async {
    final Uint8List? bytes = await rawGet('get_filters');
    return bytes == null ? null : decodeFilterListResult(bytes);
  }

  /// Decoded settings from the WASM `get_settings` export.
  Future<List<AidokuSetting>?> getSettings() async {
    final Uint8List? bytes = await rawGet('get_settings');
    return bytes == null ? null : decodeSettingListResult(bytes);
  }

  /// Decoded home layout from `get_home`, or null if not supported.
  Future<HomeLayout?> getHome() async {
    final Uint8List? bytes = await rawGet('get_home');
    return bytes == null ? null : decodeHomeLayoutResult(bytes);
  }

  /// Available source listings from `get_listings`.
  Future<List<AidokuListing>> getListings() async {
    final Uint8List? bytes = await rawGet('get_listings');
    if (bytes == null) return const <AidokuListing>[];
    try {
      return decodeListings(PostcardReader(bytes));
    } on Object {
      return const <AidokuListing>[];
    }
  }

  /// Source base URL from `get_base_url`.
  Future<String?> getBaseUrl() async {
    final Uint8List? bytes = await rawGet('get_base_url');
    return bytes == null ? null : decodeStringResult(bytes);
  }

  @protected
  MangaPageResult decodeSearchPageOrEmpty(Uint8List? data) {
    if (data == null) return const MangaPageResult(manga: <Manga>[], hasNextPage: false);
    try {
      return decodeMangaPageResult(PostcardReader(data));
    } on Object {
      return const MangaPageResult(manga: <Manga>[], hasNextPage: false);
    }
  }

  @protected
  Manga? decodeMangaOrNull(Uint8List? data) {
    if (data == null) return null;
    try {
      return decodeManga(PostcardReader(data));
    } on Object {
      return null;
    }
  }

  @protected
  List<Page> decodePageListOrEmpty(Uint8List? data) {
    if (data == null) return <Page>[];
    try {
      return decodePageList(PostcardReader(data));
    } on Object {
      return <Page>[];
    }
  }
}
