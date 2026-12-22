import 'dart:convert';

import 'package:mangayomi_plugin_loader/src/models/item_type.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:meta/meta.dart';
import 'package:source_runtime/source_contracts.dart';

/// Upstream Mangayomi app version targeted by this host's JS and Dart bridges.
///
/// Extensions declaring a newer `appMinVerReq` still load (forward-compatible)
/// and surface a diagnostic warning rather than failing silently.
const String supportedMangayomiVersion = '0.6.0';

/// One source listed in a Mangayomi repository catalog (`index.json`,
/// `anime_index.json`, or `novel_index.json`).
@immutable
final class MangayomiCatalogEntry {
  const MangayomiCatalogEntry({
    required this.repository,
    required this.sourceId,
    required this.name,
    required this.version,
    required this.sourceCodeUrl,
    required this.language,
    required this.itemType,
    required this.contentRating,
    required this.baseUrl,
    required this.lang,
    this.numericId,
    this.apiUrl = '',
    this.iconUrl = '',
    this.typeSource = 'single',
    this.dateFormat = '',
    this.dateFormatLocale = '',
    this.hasCloudflare = false,
    this.isFullData = false,
    this.additionalParams = '',
    this.headers,
    this.appMinVerReq = '',
    this.pkgName = '',
    this.notes = '',
  });

  final Uri repository;

  /// Canonical string source ID (decimal string of [numericId] when numeric).
  final String sourceId;
  final int? numericId;
  final String name;
  final String version;
  final Uri sourceCodeUrl;
  final MangayomiSourceLanguage language;
  final MangayomiItemType itemType;
  final ContentRatingLevel contentRating;
  final String baseUrl;
  final String lang;
  final String apiUrl;
  final String iconUrl;
  final String typeSource;
  final String dateFormat;
  final String dateFormatLocale;
  final bool hasCloudflare;
  final bool isFullData;
  final String additionalParams;
  final String? headers;
  final String appMinVerReq;
  final String pkgName;
  final String notes;

  /// Unique package ID per repository and source, stable across versions.
  String get packageId => '$repository#$sourceId';

  /// Builds the [MSource] descriptor injected into JS (`this.source`) and Dart
  /// (`main(MSource source)`) extensions.
  MSource toMSource() => MSource(
    id: numericId ?? int.tryParse(sourceId),
    name: name,
    baseUrl: baseUrl,
    lang: lang,
    isFullData: isFullData,
    hasCloudflare: hasCloudflare,
    dateFormat: dateFormat,
    dateFormatLocale: dateFormatLocale,
    apiUrl: apiUrl,
    additionalParams: additionalParams,
    headers: headers,
  );

  /// Non-null diagnostic warning when [appMinVerReq] exceeds
  /// [supportedMangayomiVersion].
  String? compatibilityWarning({String hostVersion = supportedMangayomiVersion}) {
    if (appMinVerReq.trim().isEmpty) return null;
    if (compareMangayomiVersions(appMinVerReq, hostVersion) > 0) {
      return 'Extension "$name" requires Mangayomi $appMinVerReq, host baseline is $hostVersion';
    }
    return null;
  }
}

/// A parsed Mangayomi repository catalog.
@immutable
final class MangayomiCatalog {
  const MangayomiCatalog({
    required this.repository,
    required this.entries,
    this.name,
    this.website,
    this.warnings = const <String>[],
  });

  final Uri repository;
  final List<MangayomiCatalogEntry> entries;
  final String? name;
  final String? website;
  final List<String> warnings;

  /// Default catalog URL for [itemType] when [repository] is a directory URL;
  /// if [repository] already ends in `.json`, returns it directly.
  static Uri catalogUrl(Uri repository, {MangayomiItemType itemType = MangayomiItemType.manga}) {
    if (repository.path.toLowerCase().endsWith('.json')) return repository;
    final String fileName = switch (itemType) {
      MangayomiItemType.manga => 'index.json',
      MangayomiItemType.anime => 'anime_index.json',
      MangayomiItemType.novel => 'novel_index.json',
      MangayomiItemType.game => 'index.json',
    };
    return normalizeRepository(repository).resolve(fileName);
  }

  /// Repository base URL with a trailing slash (stripping a trailing `*.json`).
  static Uri normalizeRepository(Uri repository) {
    String path = repository.path;
    final int slash = path.lastIndexOf('/');
    if (path.toLowerCase().endsWith('.json') && slash >= 0) {
      path = path.substring(0, slash + 1);
    }
    if (!path.endsWith('/')) path = '$path/';
    return Uri(
      scheme: repository.scheme,
      host: repository.host,
      port: repository.hasPort ? repository.port : null,
      path: path,
    );
  }

  /// Parses a Mangayomi catalog JSON array (`index.json`, `anime_index.json`,
  /// `novel_index.json`) and optional `repo.json` metadata.
  // A parser with validation; a factory constructor would hide the throw.
  // ignore: prefer_constructors_over_static_methods
  static MangayomiCatalog parse(
    Uri repository,
    String json, {
    String? repoJson,
    MangayomiItemType defaultItemType = MangayomiItemType.manga,
  }) {
    final Object? decoded = jsonDecode(json);
    if (decoded is! List<Object?>) {
      throw const FormatException('Mangayomi catalog JSON must be a top-level array');
    }
    final Uri base = normalizeRepository(repository);
    String? repoName;
    String? repoWebsite;
    if (repoJson != null && repoJson.trim().isNotEmpty) {
      final Object? parsedRepo = jsonDecode(repoJson);
      if (parsedRepo is Map<Object?, Object?>) {
        repoName = parsedRepo['name']?.toString();
        repoWebsite = parsedRepo['website']?.toString();
      }
    }
    final entries = <MangayomiCatalogEntry>[];
    final warnings = <String>[];
    for (final Object? raw in decoded) {
      if (raw is! Map<Object?, Object?>) continue;
      final item = Map<String, Object?>.from(raw);
      final rawCodeUrl = item['sourceCodeUrl']?.toString();
      if (rawCodeUrl == null || rawCodeUrl.trim().isEmpty) continue;
      final Uri? codeUrl = Uri.tryParse(rawCodeUrl.trim());
      if (codeUrl == null) continue;
      final Uri resolvedCodeUrl = codeUrl.hasScheme ? codeUrl : base.resolveUri(codeUrl);

      final Object? rawId = item['id'];
      final int? numericId = rawId is num ? rawId.toInt() : int.tryParse(rawId?.toString() ?? '');
      final String name = (item['name']?.toString() ?? '').trim();
      final String pkgName = (item['pkgName']?.toString() ?? '').trim();
      final String sourceId = numericId != null
          ? Int64Id.parse('$numericId').decimal
          : (rawId?.toString().trim().isNotEmpty ?? false)
          ? rawId!.toString().trim()
          : (pkgName.isNotEmpty ? pkgName : name);
      if (sourceId.isEmpty) continue;

      final MangayomiSourceLanguage? lang = MangayomiSourceLanguage.fromRaw(item['sourceCodeLanguage']);
      if (lang == null) {
        warnings.add('Skipping "$name" ($sourceId): unsupported sourceCodeLanguage "${item['sourceCodeLanguage']}"');
        continue;
      }
      final MangayomiItemType? itemType = MangayomiItemType.fromRaw(
        item['itemType'],
        isManga: item['isManga'] as bool?,
      );
      final MangayomiItemType effectiveType = itemType ?? defaultItemType;
      final entry = MangayomiCatalogEntry(
        repository: base,
        sourceId: sourceId,
        numericId: numericId,
        name: name.isNotEmpty ? name : sourceId,
        version: (item['version']?.toString() ?? '0.0.1').trim(),
        sourceCodeUrl: resolvedCodeUrl,
        language: lang,
        itemType: effectiveType,
        contentRating: ratingOf(item['isNsfw']),
        baseUrl: (item['baseUrl']?.toString() ?? '').trim(),
        lang: (item['lang']?.toString() ?? 'en').trim(),
        apiUrl: (item['apiUrl']?.toString() ?? '').trim(),
        iconUrl: (item['iconUrl']?.toString() ?? '').trim(),
        typeSource: (item['typeSource']?.toString() ?? 'single').trim(),
        dateFormat: (item['dateFormat']?.toString() ?? '').trim(),
        dateFormatLocale: (item['dateFormatLocale']?.toString() ?? '').trim(),
        hasCloudflare: item['hasCloudflare'] == true,
        isFullData: item['isFullData'] == true,
        additionalParams: (item['additionalParams']?.toString() ?? '').trim(),
        headers: item['headers']?.toString(),
        appMinVerReq: (item['appMinVerReq']?.toString() ?? '').trim(),
        pkgName: pkgName,
        notes: (item['notes']?.toString() ?? '').trim(),
      );
      final String? compatWarning = entry.compatibilityWarning();
      if (compatWarning != null) warnings.add(compatWarning);
      entries.add(entry);
    }
    return MangayomiCatalog(
      repository: base,
      entries: List<MangayomiCatalogEntry>.unmodifiable(entries),
      name: repoName,
      website: repoWebsite,
      warnings: List<String>.unmodifiable(warnings),
    );
  }

  /// Maps Mangayomi's boolean `isNsfw` flag to [ContentRatingLevel].
  static ContentRatingLevel ratingOf(Object? isNsfw) => switch (isNsfw) {
    false => ContentRatingLevel.safe,
    true => ContentRatingLevel.nsfw,
    _ => ContentRatingLevel.unknown,
  };
}

/// Compares two dotted numeric version strings (e.g. `0.5.0` vs `0.6.0`).
int compareMangayomiVersions(String a, String b) {
  List<int> parts(String v) =>
      v.split(RegExp('[^0-9]+')).where((String s) => s.isNotEmpty).map((String s) => int.tryParse(s) ?? 0).toList();
  final List<int> pa = parts(a);
  final List<int> pb = parts(b);
  final int len = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < len; i++) {
    final int va = i < pa.length ? pa[i] : 0;
    final int vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}
