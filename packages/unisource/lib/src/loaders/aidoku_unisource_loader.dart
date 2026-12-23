import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/aidoku_plugin_loader.dart' show SourceEntry;
import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:http/http.dart' as http;
import 'package:unisource/src/loaders/bounded_http.dart';
import 'package:unisource/src/loaders/bytes_artifact.dart';
import 'package:unisource/src/loaders/package_session_closer.dart';
import 'package:unisource/src/loaders/trust_gate.dart';
import 'package:unisource_api/unisource_api.dart';

/// Unified [UnisourceLoader] for Aidoku WASM (`.aix`) extension repositories.
final class AidokuUnisourceLoader extends UnisourceLoader {
  AidokuUnisourceLoader({
    this.providerFactory = AidokuSourceProvider.new,
    this.client,
    this.maxDownloadBytes = defaultMaxDownloadBytes,
    this.downloadTimeout = defaultDownloadTimeout,
    super.cache,
    super.settingsFor,
    super.onSettings,
  }) : assert(maxDownloadBytes > 0, 'maxDownloadBytes must be positive');

  final SourceProvider Function() providerFactory;
  final http.Client? client;
  final int maxDownloadBytes;
  final Duration downloadTimeout;

  @override
  String get ecosystem => 'aidoku';

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    final entries = <UnisourceCatalogEntry>[];
    for (final url in repositoryUrls) {
      if (cancel?.isCancelled ?? false) break;
      final Uri listUri;
      try {
        listUri = Uri.parse(url);
      } on FormatException catch (e) {
        onWarning?.call('Invalid Aidoku repository URL "$url": $e');
        continue;
      }
      final SourceOutcome<Uint8List> fetched = await boundedHttpGet(
        listUri,
        client: client,
        maxBytes: maxDownloadBytes,
        timeout: downloadTimeout,
        cancel: cancel,
        label: 'Aidoku repository',
      );
      switch (fetched) {
        case SourceFailed<Uint8List>(:final SourceFailure failure):
          if (failure is CancelledFailure) return entries;
          onWarning?.call('Failed to fetch Aidoku repository $url: ${failure.message}');
        case SourceSuccess<Uint8List>(value: final Uint8List bytes):
          try {
            final Object? decoded = jsonDecode(utf8.decode(bytes));
            if (decoded is! Map<String, Object?>) {
              onWarning?.call('Failed to fetch Aidoku repository $url: expected a JSON object');
              continue;
            }
            final Object? rawSources = decoded['sources'];
            final List<Object?> sourceList = rawSources is List<Object?> ? rawSources : const <Object?>[];
            for (final rawItem in sourceList) {
              if (rawItem is! Map<String, Object?>) continue;
              final source = SourceEntry.fromJson(rawItem);
              final downloadUrl = listUri.resolve(source.downloadUrl).toString();
              final iconUrl = listUri.resolve(source.iconUrl).toString();
              entries.add(
                UnisourceCatalogEntry(
                  id: source.id,
                  name: source.name,
                  ecosystem: ecosystem,
                  version: 'v${source.version}',
                  cacheKey: 'aidoku:${source.id}:${source.version}',
                  languages: source.languages,
                  contentRating: ContentRatingLevel.fromScale(source.contentRating),
                  iconUrl: iconUrl,
                  repositoryUrl: url,
                  apiFamily: 'aidoku-wasm',
                  extra: <String, Object?>{
                    'downloadUrl': downloadUrl,
                    'numericVersion': source.version,
                    if (source.baseUrl != null) 'baseUrl': source.baseUrl,
                    if (source.altNames.isNotEmpty) 'altNames': source.altNames,
                  },
                ),
              );
            }
          } on Exception catch (e) {
            onWarning?.call('Failed to fetch Aidoku repository $url: $e');
          }
      }
    }
    return entries;
  }

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Uint8List>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final Object? rawUrl = entry.extra['downloadUrl'];
    if (rawUrl is! String || rawUrl.isEmpty) {
      return SourceFailed<Uint8List>(
        UnsupportedApiFailure('Aidoku catalog entry "${entry.id}" is missing downloadUrl'),
      );
    }
    final Uri uri;
    try {
      uri = Uri.parse(rawUrl);
    } on FormatException catch (e) {
      return SourceFailed<Uint8List>(SourceErrorFailure('Invalid download URL "$rawUrl": $e'));
    }
    return boundedHttpGet(
      uri,
      client: client,
      maxBytes: maxDownloadBytes,
      timeout: downloadTimeout,
      cancel: cancel,
    );
  }

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    final Object? baseUrl = entry.extra['baseUrl'];
    final SettingsSnapshot effectiveSettings = baseUrl is String && baseUrl.isNotEmpty
        ? settingsWithDefaults(settings, <String, Object>{'url': baseUrl})
        : settings;
    final version = '${entry.extra['numericVersion'] ?? entry.version}';
    final SourceOutcome<SourcePackage> opened = await providerFactory().openPackage(
      BytesArtifact(bytes, kind: AidokuSourceProvider.artifactKind, version: version),
      effectiveSettings,
      cancel: cancel,
    );
    return opened.map((SourcePackage package) {
      final closer = PackageSessionCloser(package.sessions.length, package.close);
      return <UnisourceSession>[
        for (final SourceSession session in package.sessions)
          SourceSessionAdapter(
            session,
            language: entry.languages.isEmpty ? null : entry.languages.first,
            onClose: closer.sessionClose(),
          ),
      ];
    });
  }
}
