import 'dart:typed_data';

import 'package:aidoku_plugin_loader/aidoku_plugin_loader.dart' show RemoteSourceList, SourceEntry, SourceListManager;
import 'package:aidoku_plugin_loader/source_adapter.dart' show AidokuSourceProvider;
import 'package:http/http.dart' as http;
import 'package:unisource/src/loaders/bytes_artifact.dart';
import 'package:unisource/src/loaders/package_session_closer.dart';
import 'package:unisource/src/loaders/trust_gate.dart';
import 'package:unisource_api/unisource_api.dart';

/// Unified [UnisourceLoader] for Aidoku WASM (`.aix`) extension repositories.
final class AidokuUnisourceLoader extends UnisourceLoader {
  AidokuUnisourceLoader({
    this.providerFactory = AidokuSourceProvider.new,
    this.client,
    super.cache,
    super.settingsFor,
    super.onSettings,
  });

  final SourceProvider Function() providerFactory;
  final http.Client? client;

  @override
  String get ecosystem => 'aidoku';

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    final entries = <UnisourceCatalogEntry>[];
    final manager = SourceListManager(httpClient: client);
    for (final url in repositoryUrls) {
      if (cancel?.isCancelled ?? false) break;
      try {
        final RemoteSourceList list = await manager.fetchRemoteSourceList(url);
        final Uri listUri = Uri.parse(list.url);
        for (final SourceEntry source in list.sources) {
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
    return entries;
  }

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    final Object? rawUrl = entry.extra['downloadUrl'];
    if (rawUrl is! String || rawUrl.isEmpty) {
      return SourceFailed<Uint8List>(
        UnsupportedApiFailure('Aidoku catalog entry "${entry.id}" is missing downloadUrl'),
      );
    }
    try {
      final Uri uri = Uri.parse(rawUrl);
      final http.Response response = await (client?.get(uri) ?? http.get(uri));
      if (response.statusCode != 200) {
        return SourceFailed<Uint8List>(
          SourceErrorFailure('Download of $uri failed: HTTP ${response.statusCode}'),
        );
      }
      return SourceSuccess<Uint8List>(Uint8List.fromList(response.bodyBytes));
    } on Exception catch (e) {
      return SourceFailed<Uint8List>(SourceErrorFailure('Download of $rawUrl failed: $e'));
    }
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
