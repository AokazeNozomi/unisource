import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:source_runtime/src/contracts/cancellation.dart';
import 'package:source_runtime/src/contracts/identity.dart';
import 'package:source_runtime/src/contracts/outcome.dart';

/// Operations a source session may support. Capability discovery covers the
/// requested operation, not every method in the ecosystem.
enum SourceOperation { search, mangaDetails, chapterList, chapterPages, browse, filters, settings, browser }

/// What a source session can do on this host.
@immutable
final class SourceCapabilities {
  SourceCapabilities({
    required Set<SourceOperation> operations,
    Set<String> apiFamilies = const <String>{},
    this.requiresBrowser = false,
  }) : operations = Set<SourceOperation>.unmodifiable(operations),
       apiFamilies = Set<String>.unmodifiable(apiFamilies);

  factory SourceCapabilities.fromJson(Map<String, Object?> json) => SourceCapabilities(
    operations: <SourceOperation>{
      for (final Object? o in json['operations']! as List<Object?>) SourceOperation.values.byName(o! as String),
    },
    apiFamilies: <String>{
      for (final Object? f in json['apiFamilies'] as List<Object?>? ?? const <Object?>[]) f! as String,
    },
    requiresBrowser: json['requiresBrowser'] as bool? ?? false,
  );

  final Set<SourceOperation> operations;

  /// Host API families the source uses, for example `paperback-0.8`.
  final Set<String> apiFamilies;

  /// Whether the source needs a `BrowserPort`.
  final bool requiresBrowser;

  bool supports(SourceOperation operation) => operations.contains(operation);

  /// The typed failure for an unsupported [operation] (KTD15).
  CapabilityUnavailableFailure unavailable(SourceOperation operation) =>
      CapabilityUnavailableFailure(operation.name, 'Source does not support ${operation.name} on this host');

  Map<String, Object?> toJson() => <String, Object?>{
    'operations': <String>[for (final SourceOperation o in operations) o.name],
    'apiFamilies': apiFamilies.toList(),
    'requiresBrowser': requiresBrowser,
  };
}

/// One filter selection supplied to [SearchRequest] or `BrowseRequest`.
///
/// Canonical [value] shapes by `SourceFilterKind`:
/// - `text`: [String]
/// - `toggle`: [bool] (or `'include'` / `'exclude'` / `'ignore'` when
///   `supportsExclude` is true)
/// - `select`: [String] option ID
/// - `multiSelect`: `List<String>` of included option IDs, or
///   `{'include': List<String>, 'exclude': List<String>}` when
///   `supportsExclude` is true
/// - `sort`: `{'id': String}` / `{'index': int}` with optional
///   `'ascending': bool`
/// - `group`: child selections supplied by their hierarchical child IDs or as
///   a nested list of [FilterValue] JSON objects
@immutable
final class FilterValue {
  const FilterValue({required this.id, required this.value});

  factory FilterValue.fromJson(Map<String, Object?> json) =>
      FilterValue(id: json['id']! as String, value: json['value']);

  final String id;
  final Object? value;

  Map<String, Object?> toJson() => <String, Object?>{'id': id, 'value': value};
}

/// Search input. [cursor] is the source's opaque pagination token from a
/// previous [SearchPage.nextCursor]; `null` requests the first page.
@immutable
final class SearchRequest {
  const SearchRequest({required this.query, this.cursor, this.filters = const <FilterValue>[]});

  factory SearchRequest.fromJson(Map<String, Object?> json) => SearchRequest(
    query: json['query']! as String,
    cursor: json['cursor'] as String?,
    filters: <FilterValue>[
      for (final Object? f in json['filters'] as List<Object?>? ?? const <Object?>[])
        FilterValue.fromJson(f! as Map<String, Object?>),
    ],
  );

  final String query;
  final String? cursor;

  /// Active filter values applied alongside [query].
  final List<FilterValue> filters;

  Map<String, Object?> toJson() => <String, Object?>{
    'query': query,
    'cursor': cursor,
    if (filters.isNotEmpty) 'filters': <Map<String, Object?>>[for (final FilterValue f in filters) f.toJson()],
  };
}

/// One search result, carrying the durable reference to confirm it with.
@immutable
final class SearchHit {
  const SearchHit({required this.ref, required this.title, this.coverUrl, this.authors = const <String>[]});

  factory SearchHit.fromJson(Map<String, Object?> json, {SessionHandle? handle}) => SearchHit(
    ref: NativeMangaRef.fromJson(json['ref']! as Map<String, Object?>).withHandle(handle),
    title: json['title']! as String,
    coverUrl: json['coverUrl'] as String?,
    authors: _strings(json['authors']),
  );

  final NativeMangaRef ref;
  final String title;
  final String? coverUrl;
  final List<String> authors;

  Map<String, Object?> toJson() => <String, Object?>{
    'ref': ref.toJson(),
    'title': title,
    'coverUrl': coverUrl,
    'authors': authors,
  };
}

/// A page of search results. An empty [hits] list is a successful empty
/// result, not a failure.
@immutable
final class SearchPage {
  const SearchPage({required this.hits, this.nextCursor, this.warnings = const <String>[]});

  final List<SearchHit> hits;

  /// Opaque token for the next page; `null` when there is none.
  final String? nextCursor;

  /// Non-fatal host diagnostics produced while searching.
  final List<String> warnings;
}

enum PublishingStatus { unknown, ongoing, completed, cancelled, hiatus }

/// A source's or manga's content rating. [unknown] is never guessed into
/// another level; the adult-source policy treats it like [nsfw].
enum ContentRatingLevel {
  unknown,
  safe,
  suggestive,
  nsfw;

  /// The level of the 0 safe / 1 suggestive / 2 NSFW scale Aidoku
  /// repositories publish; a missing or out-of-range value is [unknown].
  static ContentRatingLevel fromScale(int? rating) => switch (rating) {
    0 => safe,
    1 => suggestive,
    2 => nsfw,
    _ => unknown,
  };
}

/// One tag as the source reported it: the source's own [id] and its display
/// [title].
@immutable
final class MangaTag {
  const MangaTag({required this.id, required this.title});

  factory MangaTag.fromJson(Map<String, Object?> json) =>
      MangaTag(id: json['id']! as String, title: json['title']! as String);

  final String id;
  final String title;

  Map<String, Object?> toJson() => <String, Object?>{'id': id, 'title': title};
}

/// A group of tags as the source reported it (Paperback's tag sections),
/// keeping the source's own group and tag IDs.
@immutable
final class MangaTagGroup {
  MangaTagGroup({required this.id, required this.title, List<MangaTag> tags = const <MangaTag>[]})
    : tags = List<MangaTag>.unmodifiable(tags);

  factory MangaTagGroup.fromJson(Map<String, Object?> json) => MangaTagGroup(
    id: json['id']! as String,
    title: json['title']! as String,
    tags: <MangaTag>[
      for (final Object? t in json['tags'] as List<Object?>? ?? const <Object?>[])
        MangaTag.fromJson(t! as Map<String, Object?>),
    ],
  );

  final String id;
  final String title;
  final List<MangaTag> tags;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'title': title,
    'tags': <Map<String, Object?>>[for (final MangaTag t in tags) t.toJson()],
  };
}

/// Manga metadata as fetched from the destination source.
///
/// [tags] are the display names every writer can use; [tagGroups] keep the
/// source's own tag IDs when the ecosystem has them (Paperback), and are
/// empty otherwise.
@immutable
final class MangaMetadata {
  const MangaMetadata({
    required this.title,
    this.altTitles = const <String>[],
    this.authors = const <String>[],
    this.artists = const <String>[],
    this.description,
    this.tags = const <String>[],
    this.tagGroups = const <MangaTagGroup>[],
    this.status = PublishingStatus.unknown,
    this.contentRating = ContentRatingLevel.unknown,
    this.url,
    this.coverUrl,
  });

  factory MangaMetadata.fromJson(Map<String, Object?> json) => MangaMetadata(
    title: json['title']! as String,
    altTitles: _strings(json['altTitles']),
    authors: _strings(json['authors']),
    artists: _strings(json['artists']),
    description: json['description'] as String?,
    tags: _strings(json['tags']),
    tagGroups: <MangaTagGroup>[
      for (final Object? g in json['tagGroups'] as List<Object?>? ?? const <Object?>[])
        MangaTagGroup.fromJson(g! as Map<String, Object?>),
    ],
    status: PublishingStatus.values.byName(json['status'] as String? ?? 'unknown'),
    contentRating: ContentRatingLevel.values.byName(json['contentRating'] as String? ?? 'unknown'),
    url: json['url'] as String?,
    coverUrl: json['coverUrl'] as String?,
  );

  final String title;
  final List<String> altTitles;
  final List<String> authors;
  final List<String> artists;
  final String? description;
  final List<String> tags;
  final List<MangaTagGroup> tagGroups;
  final PublishingStatus status;
  final ContentRatingLevel contentRating;
  final String? url;
  final String? coverUrl;

  Map<String, Object?> toJson() => <String, Object?>{
    'title': title,
    'altTitles': altTitles,
    'authors': authors,
    'artists': artists,
    'description': description,
    'tags': tags,
    // Omitted when empty, so metadata without groups keeps its wire form.
    if (tagGroups.isNotEmpty) 'tagGroups': <Map<String, Object?>>[for (final MangaTagGroup g in tagGroups) g.toJson()],
    'status': status.name,
    'contentRating': contentRating.name,
    'url': url,
    'coverUrl': coverUrl,
  };
}

/// A chapter exactly as the source returned it. All scanlators are kept.
@immutable
final class NativeChapter {
  const NativeChapter({
    required this.chapterId,
    required this.sourceOrder,
    this.context = const <String, Object?>{},
    this.title,
    this.chapterNumber,
    this.volumeNumber,
    this.scanlators = const <String>[],
    this.language,
    this.dateUploaded,
    this.url,
  });

  factory NativeChapter.fromJson(Map<String, Object?> json) => NativeChapter(
    chapterId: json['chapterId']! as String,
    sourceOrder: json['sourceOrder']! as int,
    context: (json['context'] as Map<String, Object?>?) ?? const <String, Object?>{},
    title: json['title'] as String?,
    chapterNumber: (json['chapterNumber'] as num?)?.toDouble(),
    volumeNumber: (json['volumeNumber'] as num?)?.toDouble(),
    scanlators: _strings(json['scanlators']),
    language: json['language'] as String?,
    dateUploaded: json['dateUploaded'] == null ? null : DateTime.parse(json['dateUploaded']! as String),
    url: json['url'] as String?,
  );

  final String chapterId;

  /// Position in the source's own chapter ordering.
  final int sourceOrder;
  final Map<String, Object?> context;
  final String? title;
  final double? chapterNumber;
  final double? volumeNumber;
  final List<String> scanlators;
  final String? language;
  final DateTime? dateUploaded;
  final String? url;

  Map<String, Object?> toJson() => <String, Object?>{
    'chapterId': chapterId,
    'sourceOrder': sourceOrder,
    'context': context,
    'title': title,
    'chapterNumber': chapterNumber,
    'volumeNumber': volumeNumber,
    'scanlators': scanlators,
    'language': language,
    'dateUploaded': dateUploaded?.toUtc().toIso8601String(),
    'url': url,
  };
}

/// A complete, immutable fetch of one manga: metadata and its full chapter
/// list, bound to the reference it was fetched by. A failed or incomplete
/// fetch is a [SourceFailed] outcome, never an empty snapshot.
@immutable
final class MangaSnapshot {
  MangaSnapshot({required this.ref, required this.metadata, required List<NativeChapter> chapters})
    : chapters = List<NativeChapter>.unmodifiable(chapters);

  final NativeMangaRef ref;
  final MangaMetadata metadata;
  final List<NativeChapter> chapters;
}

/// Artifact bytes that passed integrity checks. [readVerified] re-checks the
/// digest so the bytes checked are the bytes executed.
abstract interface class VerifiedArtifact {
  ArtifactBinding get binding;

  /// Returns the artifact bytes after re-verifying their SHA-256, or throws
  /// if they no longer match [binding].
  Future<Uint8List> readVerified();
}

/// An ecosystem's source loader (Aidoku, Paperback, Tachi).
abstract interface class SourceProvider {
  /// Ecosystem name used in [SourceIdentity.ecosystem].
  String get ecosystem;

  /// Opens a verified package and enumerates its sources. A factory package
  /// may expose several source identities; Aidoku yields one.
  Future<SourceOutcome<SourcePackage>> openPackage(
    VerifiedArtifact artifact,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  });
}

/// An opened package and the sessions for the sources it hosts.
abstract interface class SourcePackage {
  String get packageId;

  List<SourceSession> get sessions;

  /// Closes every session and releases the package.
  Future<void> close();
}

/// A logical session with one running source (KTD12). Calls to one package
/// are serialised; every operation returns a typed outcome.
abstract interface class SourceSession {
  SourceIdentity get identity;

  String get displayName;

  SourceCapabilities get capabilities;

  /// Revision of the settings snapshot the session runs with.
  String get settingsRevision;

  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel});

  /// Fetches metadata and the complete chapter list for [ref]. A reference
  /// bound to another source, artifact or settings revision fails with
  /// [StaleReferenceFailure].
  Future<SourceOutcome<MangaSnapshot>> fetchManga(NativeMangaRef ref, {CancellationToken? cancel});

  Future<void> close();
}

/// Checks that [ref] belongs to [session]'s current source and settings.
StaleReferenceFailure? staleReferenceFor(SourceSession session, NativeMangaRef ref) {
  if (ref.source != session.identity) {
    return StaleReferenceFailure('Reference is bound to ${ref.source}, session is ${session.identity}');
  }
  if (ref.settingsRevision != session.settingsRevision) {
    return const StaleReferenceFailure('Reference was confirmed under a different settings revision');
  }
  return null;
}

/// Shared pre-call guard for [SourceSession] implementations.
///
/// Checks in order:
/// 1. [isClosed] -> [closedFailure] (defaults to `RuntimeUnavailableFailure('Session closed')`).
/// 2. [operation] -> `session.capabilities.unavailable(operation)` when unsupported.
/// 3. [ref] -> `staleReferenceFor(session, ref)` when bound to another source or revision.
SourceFailed<T>? guardSessionCall<T>(
  SourceSession session, {
  required bool isClosed,
  SourceOperation? operation,
  NativeMangaRef? ref,
  SourceFailure closedFailure = const RuntimeUnavailableFailure('Session closed'),
}) {
  if (isClosed) return SourceFailed<T>(closedFailure);
  if (operation != null && !session.capabilities.supports(operation)) {
    return SourceFailed<T>(session.capabilities.unavailable(operation));
  }
  if (ref != null) {
    final StaleReferenceFailure? stale = staleReferenceFor(session, ref);
    if (stale != null) return SourceFailed<T>(stale);
  }
  return null;
}

/// Parses a 1-based positive integer page cursor (`null` -> page `1`).
///
/// Non-numeric or `< 1` cursors fail with [StaleReferenceFailure].
SourceOutcome<int> parsePositivePageCursor(String? cursor, {String ecosystem = 'source'}) {
  if (cursor == null) return const SourceSuccess<int>(1);
  final int? page = int.tryParse(cursor);
  if (page == null || page < 1) {
    return SourceFailed<int>(StaleReferenceFailure('Invalid $ecosystem page cursor "$cursor"'));
  }
  return SourceSuccess<int>(page);
}

List<String> _strings(Object? json) =>
    json == null ? const <String>[] : <String>[for (final Object? s in json as List<Object?>) s! as String];
