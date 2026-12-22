import 'package:meta/meta.dart';
import 'package:source_runtime/src/contracts/identity.dart';
import 'package:source_runtime/src/contracts/reader.dart';
import 'package:source_runtime/src/contracts/source.dart';

/// Media category produced or served by an extension source.
enum ContentKind {
  manga,
  comic,
  novel,
  anime,
  video,
  audio,
  game,
  other;

  static ContentKind fromWire(String? raw) {
    final String normalized = (raw ?? '').trim().toLowerCase();
    for (final ContentKind kind in values) {
      if (kind.name == normalized) return kind;
    }
    return other;
  }
}

/// Format of a [TextContent] body returned by novel or text extensions.
enum TextContentFormat { plain, html, markdown }

/// Durable, media-agnostic reference to an item returned by a source
/// (manga series, anime title, light novel, comic, audio series, or game).
@immutable
final class ItemRef {
  const ItemRef({
    required this.source,
    required this.itemId,
    required this.settingsRevision,
    this.contentKind = ContentKind.manga,
    this.context = const <String, Object?>{},
    this.handle,
  });

  factory ItemRef.fromNativeMangaRef(
    NativeMangaRef ref, {
    ContentKind contentKind = ContentKind.manga,
  }) => ItemRef(
    source: ref.source,
    itemId: ref.mangaId,
    settingsRevision: ref.settingsRevision,
    contentKind: contentKind,
    context: ref.context,
    handle: ref.handle,
  );

  factory ItemRef.fromJson(Map<String, Object?> json) => ItemRef(
    source: SourceIdentity.fromJson(json['source']! as Map<String, Object?>),
    itemId: (json['itemId'] ?? json['mangaId'])! as String,
    settingsRevision: json['settingsRevision']! as String,
    contentKind: json['contentKind'] == null ? ContentKind.manga : ContentKind.fromWire(json['contentKind'] as String?),
    context: (json['context'] as Map<String, Object?>?) ?? const <String, Object?>{},
  );

  final SourceIdentity source;
  final String itemId;
  final String settingsRevision;
  final ContentKind contentKind;
  final Map<String, Object?> context;
  final SessionHandle? handle;

  NativeMangaRef toNativeMangaRef() => NativeMangaRef(
    source: source,
    mangaId: itemId,
    settingsRevision: settingsRevision,
    context: context,
    handle: handle,
  );

  ItemRef withHandle(SessionHandle? handle) => ItemRef(
    source: source,
    itemId: itemId,
    settingsRevision: settingsRevision,
    contentKind: contentKind,
    context: context,
    handle: handle,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'source': source.toJson(),
    'itemId': itemId,
    'settingsRevision': settingsRevision,
    'contentKind': contentKind.name,
    'context': context,
  };
}

/// Media-agnostic metadata for a catalog item.
@immutable
final class ItemMetadata {
  const ItemMetadata({
    required this.title,
    this.contentKind = ContentKind.manga,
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

  factory ItemMetadata.fromMangaMetadata(
    MangaMetadata metadata, {
    ContentKind contentKind = ContentKind.manga,
  }) => ItemMetadata(
    title: metadata.title,
    contentKind: contentKind,
    altTitles: metadata.altTitles,
    authors: metadata.authors,
    artists: metadata.artists,
    description: metadata.description,
    tags: metadata.tags,
    tagGroups: metadata.tagGroups,
    status: metadata.status,
    contentRating: metadata.contentRating,
    url: metadata.url,
    coverUrl: metadata.coverUrl,
  );

  final String title;
  final ContentKind contentKind;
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

  MangaMetadata toMangaMetadata() => MangaMetadata(
    title: title,
    altTitles: altTitles,
    authors: authors,
    artists: artists,
    description: description,
    tags: tags,
    tagGroups: tagGroups,
    status: status,
    contentRating: contentRating,
    url: url,
    coverUrl: coverUrl,
  );
}

/// One ordered consumable unit of an item: a manga chapter, anime episode,
/// light-novel chapter, comic issue, or audio track.
@immutable
final class ContentUnit {
  const ContentUnit({
    required this.unitId,
    required this.sourceOrder,
    this.context = const <String, Object?>{},
    this.title,
    this.unitNumber,
    this.volumeNumber,
    this.creators = const <String>[],
    this.language,
    this.dateUploaded,
    this.url,
  });

  factory ContentUnit.fromNativeChapter(NativeChapter chapter) => ContentUnit(
    unitId: chapter.chapterId,
    sourceOrder: chapter.sourceOrder,
    context: chapter.context,
    title: chapter.title,
    unitNumber: chapter.chapterNumber,
    volumeNumber: chapter.volumeNumber,
    creators: chapter.scanlators,
    language: chapter.language,
    dateUploaded: chapter.dateUploaded,
    url: chapter.url,
  );

  final String unitId;
  final int sourceOrder;
  final Map<String, Object?> context;
  final String? title;
  final double? unitNumber;
  final double? volumeNumber;
  final List<String> creators;
  final String? language;
  final DateTime? dateUploaded;
  final String? url;

  NativeChapter toNativeChapter() => NativeChapter(
    chapterId: unitId,
    sourceOrder: sourceOrder,
    context: context,
    title: title,
    chapterNumber: unitNumber,
    volumeNumber: volumeNumber,
    scanlators: creators,
    language: language,
    dateUploaded: dateUploaded,
    url: url,
  );
}

/// Complete, immutable fetch of one item: its [metadata] and full ordered
/// [units] list (chapters, episodes, tracks, or issues).
@immutable
final class ItemSnapshot {
  ItemSnapshot({
    required this.ref,
    required this.metadata,
    required List<ContentUnit> units,
  }) : units = List<ContentUnit>.unmodifiable(units);

  factory ItemSnapshot.fromMangaSnapshot(
    MangaSnapshot snapshot, {
    ContentKind contentKind = ContentKind.manga,
  }) => ItemSnapshot(
    ref: ItemRef.fromNativeMangaRef(snapshot.ref, contentKind: contentKind),
    metadata: ItemMetadata.fromMangaMetadata(snapshot.metadata, contentKind: contentKind),
    units: <ContentUnit>[
      for (final NativeChapter chapter in snapshot.chapters) ContentUnit.fromNativeChapter(chapter),
    ],
  );

  final ItemRef ref;
  final ItemMetadata metadata;
  final List<ContentUnit> units;

  MangaSnapshot toMangaSnapshot() => MangaSnapshot(
    ref: ref.toNativeMangaRef(),
    metadata: metadata.toMangaMetadata(),
    chapters: <NativeChapter>[for (final ContentUnit unit in units) unit.toNativeChapter()],
  );
}

/// Subtitle or alternate audio track attached to a [MediaStream].
@immutable
final class MediaTrack {
  const MediaTrack({
    required this.url,
    this.label,
    this.language,
  });

  final String url;
  final String? label;
  final String? language;
}

/// Playable video or audio stream returned by anime, video, or audio sources.
@immutable
final class MediaStream {
  MediaStream({
    required this.url,
    required this.quality,
    this.originalUrl,
    Map<String, String> headers = const <String, String>{},
    List<MediaTrack> subtitles = const <MediaTrack>[],
    List<MediaTrack> audioTracks = const <MediaTrack>[],
  }) : headers = Map<String, String>.unmodifiable(headers),
       subtitles = List<MediaTrack>.unmodifiable(subtitles),
       audioTracks = List<MediaTrack>.unmodifiable(audioTracks);

  final String url;
  final String quality;
  final String? originalUrl;
  final Map<String, String> headers;
  final List<MediaTrack> subtitles;
  final List<MediaTrack> audioTracks;
}

/// Typed content payload for a single [ContentUnit]:
/// - [PageListContent] for image-based manga and comics
/// - [TextContent] for light novels and text readers
/// - [StreamListContent] for anime, video, and audio streams
@immutable
sealed class UnitContent {
  const UnitContent({this.warnings = const <String>[]});

  final List<String> warnings;
}

@immutable
final class PageListContent extends UnitContent {
  PageListContent({
    required List<ChapterPage> pages,
    super.warnings = const <String>[],
  }) : pages = List<ChapterPage>.unmodifiable(pages);

  factory PageListContent.fromChapterPageList(ChapterPageList list) =>
      PageListContent(pages: list.pages, warnings: list.warnings);

  final List<ChapterPage> pages;
}

@immutable
final class TextContent extends UnitContent {
  TextContent({
    required this.body,
    this.format = TextContentFormat.html,
    Map<String, String> headers = const <String, String>{},
    super.warnings = const <String>[],
  }) : headers = Map<String, String>.unmodifiable(headers);

  final String body;
  final TextContentFormat format;
  final Map<String, String> headers;
}

@immutable
final class StreamListContent extends UnitContent {
  StreamListContent({
    required List<MediaStream> streams,
    super.warnings = const <String>[],
  }) : streams = List<MediaStream>.unmodifiable(streams);

  final List<MediaStream> streams;
}
