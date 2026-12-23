import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:unisource/src/loaders/bounded_http.dart';
import 'package:unisource/src/loaders/package_session_closer.dart';
import 'package:unisource/src/loaders/trust_gate.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Unified [UnisourceLoader] for Mangayomi JS and Dart multi-content
/// repositories (`manga`, `anime`, `novel`, `game`).
final class MangayomiUnisourceLoader extends UnisourceLoader {
  MangayomiUnisourceLoader({
    required this.client,
    required ArtifactCache artifacts,
    http.Client? siteClient,
    BrowserPort? browserPort,
    Duration? interactionTimeout,
    JsRuntimeLimits? limits,
    BackgroundGate? gate,
    void Function(String line)? onLog,
    void Function(String secret)? onSecret,
    UnisourceTrustGate trust = const AllowAllTrustGate(),
    this.itemTypes = const <MangayomiItemType>[MangayomiItemType.manga],
    this.maxDownloadBytes = defaultMaxDownloadBytes,
    this.downloadTimeout = defaultDownloadTimeout,
    super.cache,
    super.settingsFor,
    super.onSettings,
  }) : assert(maxDownloadBytes > 0, 'maxDownloadBytes must be positive'),
       _gate = gate {
    final boundedClient = BoundedHttpClient(
      client,
      maxBytes: maxDownloadBytes,
      timeout: downloadTimeout,
    );
    _rawProvider = MangayomiSourceProvider(
      client: boundedClient,
      siteClient: siteClient ?? client,
      cache: artifacts,
      browserPort: browserPort,
      interactionTimeout: interactionTimeout,
      limits: limits,
      onLog: onLog,
      onSecret: onSecret,
      trust: (Uri key, String fingerprint) => trust.check(ecosystem, key, fingerprint),
    );
    _openProvider = gate == null ? _rawProvider : gate.provider(_rawProvider);
  }

  final http.Client client;
  final List<MangayomiItemType> itemTypes;
  final int maxDownloadBytes;
  final Duration downloadTimeout;
  final BackgroundGate? _gate;
  late final MangayomiSourceProvider _rawProvider;
  late final SourceProvider _openProvider;

  @override
  String get ecosystem => 'mangayomi';

  static ContentKind contentKindFor(MangayomiItemType type) => switch (type) {
    MangayomiItemType.manga => ContentKind.manga,
    MangayomiItemType.anime => ContentKind.anime,
    MangayomiItemType.novel => ContentKind.novel,
    MangayomiItemType.game => ContentKind.game,
  };

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    final entries = <UnisourceCatalogEntry>[];
    for (final url in repositoryUrls) {
      if (cancel?.isCancelled ?? false) break;
      final Uri uri;
      try {
        uri = Uri.parse(url);
      } on FormatException catch (e) {
        onWarning?.call('Invalid Mangayomi catalog URL "$url": $e');
        continue;
      }
      if (!isAllowedHttpUri(uri)) {
        onWarning?.call('Disallowed Mangayomi catalog URL "$url": only http and https URLs with a host are allowed');
        continue;
      }
      for (final MangayomiItemType itemType in itemTypes) {
        if (cancel?.isCancelled ?? false) break;
        final SourceOutcome<MangayomiCatalog> catalog = await _rawProvider.fetchCatalog(
          uri,
          itemType: itemType,
          cancel: cancel,
        );
        switch (catalog) {
          case SourceFailed<MangayomiCatalog>(:final SourceFailure failure):
            onWarning?.call('Failed to fetch Mangayomi ${itemType.wire} catalog $url: ${failure.message}');
          case SourceSuccess<MangayomiCatalog>(:final MangayomiCatalog value):
            for (final MangayomiCatalogEntry item in value.entries) {
              entries.add(_toCatalogEntry(item));
            }
        }
      }
    }
    return entries;
  }

  static UnisourceCatalogEntry _toCatalogEntry(MangayomiCatalogEntry item) => UnisourceCatalogEntry(
    id: item.packageId,
    name: item.name,
    ecosystem: 'mangayomi',
    version: item.version.startsWith('v') ? item.version : 'v${item.version}',
    cacheKey: 'mangayomi:${item.repository}:${item.sourceId}:${item.version}',
    languages: <String>[item.lang],
    contentKinds: <ContentKind>{contentKindFor(item.itemType)},
    contentRating: item.contentRating,
    iconUrl: item.iconUrl,
    repositoryUrl: item.repository.toString(),
    apiFamily: item.language.wire,
    sourceIds: <String>[item.sourceId],
    extra: <String, Object?>{
      'sourceId': item.sourceId,
      'sourceCodeUrl': item.sourceCodeUrl.toString(),
      'itemType': item.itemType.wire,
      'rawVersion': item.version,
    },
  );

  MangayomiCatalogEntry? _resolveEntry(UnisourceCatalogEntry entry) => _rawProvider.entryFor(entry.id);

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Uint8List>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final MangayomiCatalogEntry? resolved = _resolveEntry(entry);
    final Uri uri;
    if (resolved != null) {
      uri = resolved.sourceCodeUrl;
    } else {
      final Object? rawUrl = entry.extra['sourceCodeUrl'];
      if (rawUrl is! String || rawUrl.isEmpty) {
        return SourceFailed<Uint8List>(
          UnsupportedApiFailure('Mangayomi catalog entry "${entry.id}" is missing sourceCodeUrl'),
        );
      }
      try {
        uri = Uri.parse(rawUrl);
      } on FormatException catch (e) {
        return SourceFailed<Uint8List>(SourceErrorFailure('Invalid download URL "$rawUrl": $e'));
      }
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
    final MangayomiCatalogEntry? resolved = _resolveEntry(entry);
    if (resolved == null) {
      return SourceFailed<List<UnisourceSession>>(
        UnsupportedApiFailure('Mangayomi entry "${entry.id}" must be fetched via fetchCatalogs before opening'),
      );
    }
    return _rawProvider
        .admit(resolved, bytes)
        .andThen((MangayomiAdmittedArtifact admitted) => _openAdmitted(entry, admitted, settings, cancel));
  }

  Future<SourceOutcome<List<UnisourceSession>>> _openAdmitted(
    UnisourceCatalogEntry entry,
    MangayomiAdmittedArtifact admitted,
    SettingsSnapshot settings,
    CancellationToken? cancel,
  ) async {
    switch (await _openProvider.openPackage(admitted, settings, cancel: cancel)) {
      case SourceFailed<SourcePackage>(:final SourceFailure failure):
        admitted.lease.release();
        return SourceFailed<List<UnisourceSession>>(failure);
      case SourceSuccess<SourcePackage>(value: final SourcePackage package):
        final closer = PackageSessionCloser(package.sessions.length, () async {
          await package.close();
          admitted.lease.release();
        });
        return SourceSuccess<List<UnisourceSession>>(<UnisourceSession>[
          for (final SourceSession session in package.sessions) _adaptSession(entry, session, closer.sessionClose()),
        ]);
    }
  }

  UnisourceSession _adaptSession(
    UnisourceCatalogEntry entry,
    SourceSession session,
    Future<void> Function() onClose,
  ) {
    final SourceSession unwrapped = BackgroundGate.unwrapSession(session);
    final ContentKind kind = unwrapped is MangayomiSourceSession
        ? contentKindFor(unwrapped.itemType)
        : (entry.contentKinds.isEmpty ? ContentKind.manga : entry.contentKinds.first);
    return SourceSessionAdapter(
      session,
      contentKinds: <ContentKind>{kind},
      language: entry.languages.isEmpty ? null : entry.languages.first,
      onClose: onClose,
      unitContentFetcher: unwrapped is MangayomiSourceSession
          ? (ItemRef item, ContentUnit unit, {CancellationToken? cancel}) {
              final BackgroundGate? gate = _gate;
              if (gate != null) {
                return gate.run(
                  cancel,
                  (CancellationToken c) => _fetchMangayomiUnitContent(unwrapped, item, unit, cancel: c),
                );
              }
              return _fetchMangayomiUnitContent(unwrapped, item, unit, cancel: cancel);
            }
          : null,
    );
  }

  Future<SourceOutcome<UnitContent>> _fetchMangayomiUnitContent(
    MangayomiSourceSession session,
    ItemRef item,
    ContentUnit unit, {
    CancellationToken? cancel,
  }) async {
    final String unitUrl = (unit.context['url'] as String?) ?? unit.url ?? unit.unitId;
    return switch (session.itemType) {
      MangayomiItemType.anime => (await session.fetchVideos(unitUrl, cancel: cancel)).map(
        (List<MVideo> videos) => StreamListContent(
          streams: <MediaStream>[
            for (final MVideo v in videos)
              MediaStream(
                url: v.url,
                quality: v.quality,
                originalUrl: v.originalUrl,
                headers: v.headers ?? const <String, String>{},
                subtitles: <MediaTrack>[
                  for (final MTrack t in v.subtitles ?? const <MTrack>[])
                    if ((t.file ?? '').isNotEmpty) MediaTrack(url: t.file!, label: t.label),
                ],
                audioTracks: <MediaTrack>[
                  for (final MTrack t in v.audios ?? const <MTrack>[])
                    if ((t.file ?? '').isNotEmpty) MediaTrack(url: t.file!, label: t.label),
                ],
              ),
          ],
        ),
      ),
      MangayomiItemType.novel => (await session.fetchHtmlContent(unit.title ?? '', unitUrl, cancel: cancel)).map(
        (String html) => TextContent(body: html),
      ),
      MangayomiItemType.manga || MangayomiItemType.game => (await session.fetchChapterPages(
        item.toNativeMangaRef(),
        unit.toNativeChapter(),
        cancel: cancel,
      )).map(PageListContent.fromChapterPageList),
    };
  }
}
