import 'dart:async';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:unisource_api/src/contracts/cancellation.dart';
import 'package:unisource_api/src/contracts/content.dart';
import 'package:unisource_api/src/contracts/identity.dart';
import 'package:unisource_api/src/contracts/outcome.dart';
import 'package:unisource_api/src/contracts/reader.dart';
import 'package:unisource_api/src/contracts/source.dart';

/// Unified, media-agnostic session over any extension ecosystem (Aidoku,
/// Paperback, Mangayomi, Tachiyomi/Mihon/Aniyomi, and future runtimes).
abstract interface class UnisourceSession {
  SourceIdentity get identity;

  String get displayName;

  /// Content categories this session serves (e.g. `{ContentKind.manga}`,
  /// `{ContentKind.anime}`, `{ContentKind.novel}`).
  Set<ContentKind> get contentKinds;

  SourceCapabilities get capabilities;

  String get settingsRevision;

  /// Primary language tag if declared by the extension (e.g. `'en'`, `'ja'`).
  String? get language;

  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel});

  Future<SourceOutcome<SearchPage>> browse(BrowseRequest request, {CancellationToken? cancel});

  Future<SourceOutcome<List<CatalogListing>>> fetchListings({CancellationToken? cancel});

  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({CancellationToken? cancel});

  Future<SourceOutcome<ItemSnapshot>> fetchItem(ItemRef ref, {CancellationToken? cancel});

  Future<SourceOutcome<UnitContent>> fetchUnitContent(
    ItemRef item,
    ContentUnit unit, {
    CancellationToken? cancel,
  });

  Future<void> close();
}

/// Optional callback allowing ecosystems with non-page payloads (such as
/// Mangayomi anime/novel sources) to supply [UnitContent] directly.
typedef UnitContentFetcher = Future<SourceOutcome<UnitContent>> Function(
  ItemRef item,
  ContentUnit unit, {
  CancellationToken? cancel,
});

/// Adapts any [SourceSession] (including [ReaderSourceSession]) into the
/// unified [UnisourceSession] surface with zero boilerplate.
final class SourceSessionAdapter implements UnisourceSession {
  SourceSessionAdapter(
    this.session, {
    Set<ContentKind> contentKinds = const <ContentKind>{ContentKind.manga},
    this.language,
    UnitContentFetcher? unitContentFetcher,
    FutureOr<void> Function()? onClose,
  }) : contentKinds = Set<ContentKind>.unmodifiable(contentKinds),
       _unitContentFetcher = unitContentFetcher, // ignore: prefer_initializing_formals
       _onClose = onClose; // ignore: prefer_initializing_formals

  final SourceSession session;
  @override
  final Set<ContentKind> contentKinds;
  @override
  final String? language;
  final UnitContentFetcher? _unitContentFetcher;
  final FutureOr<void> Function()? _onClose;
  Future<void>? _closing;

  ContentKind get _primaryKind => contentKinds.isEmpty ? ContentKind.manga : contentKinds.first;

  @override
  SourceIdentity get identity => session.identity;

  @override
  String get displayName => session.displayName;

  @override
  SourceCapabilities get capabilities => session.capabilities;

  @override
  String get settingsRevision => session.settingsRevision;

  @override
  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel}) {
    if (!capabilities.supports(SourceOperation.search)) {
      return Future<SourceOutcome<SearchPage>>.value(
        SourceFailed<SearchPage>(capabilities.unavailable(SourceOperation.search)),
      );
    }
    return session.search(request, cancel: cancel);
  }

  @override
  Future<SourceOutcome<SearchPage>> browse(BrowseRequest request, {CancellationToken? cancel}) {
    final SourceSession inner = session;
    if (inner is ReaderSourceSession && capabilities.supports(SourceOperation.browse)) {
      return inner.browse(request, cancel: cancel);
    }
    return Future<SourceOutcome<SearchPage>>.value(
      SourceFailed<SearchPage>(capabilities.unavailable(SourceOperation.browse)),
    );
  }

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({CancellationToken? cancel}) {
    final SourceSession inner = session;
    if (inner is ReaderSourceSession && capabilities.supports(SourceOperation.browse)) {
      return inner.fetchListings(cancel: cancel);
    }
    return Future<SourceOutcome<List<CatalogListing>>>.value(
      SourceFailed<List<CatalogListing>>(capabilities.unavailable(SourceOperation.browse)),
    );
  }

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({CancellationToken? cancel}) {
    final SourceSession inner = session;
    if (inner is ReaderSourceSession && capabilities.supports(SourceOperation.filters)) {
      return inner.fetchFilters(cancel: cancel);
    }
    return Future<SourceOutcome<List<SourceFilterDescriptor>>>.value(
      SourceFailed<List<SourceFilterDescriptor>>(capabilities.unavailable(SourceOperation.filters)),
    );
  }

  @override
  Future<SourceOutcome<ItemSnapshot>> fetchItem(ItemRef ref, {CancellationToken? cancel}) async {
    final NativeMangaRef nativeRef = ref.toNativeMangaRef();
    final StaleReferenceFailure? stale = staleReferenceFor(session, nativeRef);
    if (stale != null) return SourceFailed<ItemSnapshot>(stale);
    final SourceOutcome<MangaSnapshot> outcome = await session.fetchManga(nativeRef, cancel: cancel);
    return outcome.map(
      (MangaSnapshot snapshot) => ItemSnapshot.fromMangaSnapshot(snapshot, contentKind: _primaryKind),
    );
  }

  @override
  Future<SourceOutcome<UnitContent>> fetchUnitContent(
    ItemRef item,
    ContentUnit unit, {
    CancellationToken? cancel,
  }) async {
    if (_unitContentFetcher != null) {
      return _unitContentFetcher(item, unit, cancel: cancel);
    }
    final SourceSession inner = session;
    if (inner is ReaderSourceSession && capabilities.supports(SourceOperation.chapterPages)) {
      final SourceOutcome<ChapterPageList> pages = await inner.fetchChapterPages(
        item.toNativeMangaRef(),
        unit.toNativeChapter(),
        cancel: cancel,
      );
      return pages.map(PageListContent.fromChapterPageList);
    }
    return SourceFailed<UnitContent>(capabilities.unavailable(SourceOperation.chapterPages));
  }

  @override
  Future<void> close() => _closing ??= () async {
    await session.close();
    await _onClose?.call();
  }();
}

/// Ecosystem-agnostic catalog entry returned by a [UnisourceLoader] when
/// fetching third-party extension repository indexes.
@immutable
final class UnisourceCatalogEntry {
  UnisourceCatalogEntry({
    required this.id,
    required this.name,
    required this.ecosystem,
    required this.version,
    required this.cacheKey,
    List<String> languages = const <String>[],
    Set<ContentKind> contentKinds = const <ContentKind>{ContentKind.manga},
    this.contentRating = ContentRatingLevel.unknown,
    this.iconUrl,
    this.repositoryUrl,
    this.apiFamily,
    List<String> sourceIds = const <String>[],
    Map<String, Object?> extra = const <String, Object?>{},
  }) : languages = List<String>.unmodifiable(languages),
       contentKinds = Set<ContentKind>.unmodifiable(contentKinds),
       sourceIds = List<String>.unmodifiable(sourceIds),
       extra = Map<String, Object?>.unmodifiable(extra);

  final String id;
  final String name;
  final String ecosystem;
  final String version;
  final String cacheKey;
  final List<String> languages;
  final Set<ContentKind> contentKinds;
  final ContentRatingLevel contentRating;
  final String? iconUrl;
  final String? repositoryUrl;
  final String? apiFamily;
  final List<String> sourceIds;
  final Map<String, Object?> extra;

  bool get isNsfw => contentRating == ContentRatingLevel.nsfw || contentRating == ContentRatingLevel.unknown;
}

/// Verified extension artifact byte store kept locally between runs so apps
/// reuse downloaded extensions and detect version updates cleanly.
abstract interface class ArtifactByteCache {
  Uint8List? get(String cacheKey);
  void put(String cacheKey, Uint8List bytes);
  void remove(String cacheKey);
  bool contains(String cacheKey);
}

/// Typed load failure reported per extension while opening a batch.
@immutable
final class ExtensionLoadFailure {
  const ExtensionLoadFailure({
    required this.extensionId,
    required this.failure,
  });

  final String extensionId;
  final SourceFailure failure;
}

/// Callback supplying per-extension [SettingsSnapshot]s when opening artifacts.
typedef ExtensionSettingsResolver = SettingsSnapshot Function(UnisourceCatalogEntry entry);

SettingsSnapshot defaultExtensionSettings(UnisourceCatalogEntry entry) => SettingsSnapshot();

/// Unified repository catalog + cached download + session loader for one
/// extension ecosystem.
abstract class UnisourceLoader {
  UnisourceLoader({
    this.cache,
    this.settingsFor = defaultExtensionSettings,
    this.onSettings,
  });

  final ArtifactByteCache? cache;
  final ExtensionSettingsResolver settingsFor;
  final void Function(SettingsSnapshot settings)? onSettings;

  /// Ecosystem key (e.g. `'aidoku'`, `'paperback'`, `'mangayomi'`, `'tachi'`).
  String get ecosystem;

  /// Fetches extension catalog listings from [repositoryUrls].
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  });

  /// Downloads raw extension artifact bytes for [entry].
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  });

  /// Opens raw artifact [bytes] for [entry] and returns all hosted sessions.
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  });

  /// Downloads (or reads from [cache]) and opens every extension in [entries].
  /// Failed extensions are reported via [onFailure] and never abort the rest.
  @nonVirtual
  Future<List<UnisourceSession>> loadExtensions(
    List<UnisourceCatalogEntry> entries, {
    void Function(int current, int total, String message)? onProgress,
    void Function(ExtensionLoadFailure failure)? onFailure,
    CancellationToken? cancel,
  }) async {
    final sessions = <UnisourceSession>[];
    for (final (int i, UnisourceCatalogEntry entry) in entries.indexed) {
      if (cancel?.isCancelled ?? false) break;
      void reportFailure(SourceFailure failure) {
        onFailure?.call(ExtensionLoadFailure(extensionId: entry.id, failure: failure));
        onProgress?.call(i + 1, entries.length, 'Warning: failed to load ${entry.name}: ${failure.message}');
      }

      try {
        final Uint8List? cached = cache?.get(entry.cacheKey);
        onProgress?.call(
          i + 1,
          entries.length,
          'Loading ${entry.name}${cached != null ? ' (cached)' : ''}',
        );
        final SourceOutcome<Uint8List> bytesOutcome = cached != null
            ? SourceSuccess<Uint8List>(cached)
            : await downloadArtifact(entry, cancel: cancel);
        final SettingsSnapshot settings = settingsFor(entry);
        onSettings?.call(settings);
        final SourceOutcome<List<UnisourceSession>> opened = await bytesOutcome.andThen(
          (Uint8List bytes) => openArtifact(entry, bytes, settings, cancel: cancel),
        );
        switch (opened) {
          case SourceSuccess<List<UnisourceSession>>(:final List<UnisourceSession> value):
            if (cached == null) {
              final Uint8List? downloaded = bytesOutcome.valueOrNull;
              if (downloaded != null) {
                try {
                  cache?.put(entry.cacheKey, downloaded);
                } on Object {
                  // Best-effort cache write; keep opened sessions usable without leaking them.
                }
              }
            }
            sessions.addAll(value);
          case SourceFailed<List<UnisourceSession>>(:final SourceFailure failure):
            final bool evictCached =
                cached != null &&
                (failure is ArtifactIncompatibleFailure || failure is TrustFailure || failure is UnsupportedApiFailure);
            if (evictCached) cache?.remove(entry.cacheKey);
            reportFailure(failure);
        }
      } on Exception catch (e) {
        reportFailure(SourceErrorFailure('$e'));
      }
    }
    return sessions;
  }
}

/// Registry mapping ecosystem keys to their configured [UnisourceLoader].
final class UnisourceRegistry {
  UnisourceRegistry(Iterable<UnisourceLoader> loaders)
    : _byEcosystem = Map<String, UnisourceLoader>.unmodifiable(<String, UnisourceLoader>{
        for (final UnisourceLoader loader in loaders) loader.ecosystem: loader,
      });

  final Map<String, UnisourceLoader> _byEcosystem;

  Iterable<String> get ecosystems => _byEcosystem.keys;

  bool supports(String ecosystem) => _byEcosystem.containsKey(ecosystem);

  UnisourceLoader? loaderFor(String ecosystem) => _byEcosystem[ecosystem];
}
