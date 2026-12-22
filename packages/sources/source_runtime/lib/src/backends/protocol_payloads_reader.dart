/// Reader operation payloads (browse, page_list, filters) for worker protocol v1.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:source_runtime/src/backends/proto/worker_rpc.pb.dart' as pb;
import 'package:source_runtime/src/backends/protocol_payloads_common.dart';
import 'package:source_runtime/src/contracts/identity.dart';
import 'package:source_runtime/src/contracts/reader.dart';
import 'package:source_runtime/src/contracts/source.dart';

final class WorkerBrowseRequest extends WorkerRequest<WorkerSearchResponse> {
  const WorkerBrowseRequest({
    required this.source,
    required this.settingsRevision,
    required this.request,
  });

  final SourceIdentity source;
  final String settingsRevision;
  final BrowseRequest request;

  @override
  WorkerOperation get operation => WorkerOperation.browse;

  @override
  Uint8List toProtoBytes() => pb.BrowseRequest(
    source: sourceIdentityToProto(source),
    settingsRevision: settingsRevision,
    mode: request.mode.name,
    listingId: request.listingId,
    cursor: request.cursor,
    filters: filterValuesToProto(request.filters),
  ).writeToBuffer();

  @override
  WorkerSearchResponse decodeResponse(Uint8List ok) {
    final p = pb.SearchResponse.fromBuffer(ok);
    return WorkerSearchResponse(
      hits: <WorkerSearchHit>[
        for (final pb.SearchHit h in p.hits)
          WorkerSearchHit(
            hit: SearchHit(
              ref: mangaRefFromProto(h.ref),
              title: h.title,
              coverUrl: h.hasCoverUrl() ? h.coverUrl : null,
              authors: h.authors,
            ),
            handle: h.hasHandle() ? h.handle : null,
          ),
      ],
      nextCursor: p.hasNextCursor() ? p.nextCursor : null,
      warnings: p.warnings,
    );
  }
}

final class WorkerPageListRequest extends WorkerRequest<WorkerPageListResponse> {
  const WorkerPageListRequest({
    required this.source,
    required this.settingsRevision,
    required this.manga,
    required this.chapter,
  });

  final SourceIdentity source;
  final String settingsRevision;
  final NativeMangaRef manga;
  final NativeChapter chapter;

  @override
  WorkerOperation get operation => WorkerOperation.pageList;

  @override
  Uint8List toProtoBytes() => pb.PageListRequest(
    source: sourceIdentityToProto(source),
    settingsRevision: settingsRevision,
    manga: mangaRefToProto(manga),
    chapter: pb.NativeChapter(
      chapterId: chapter.chapterId,
      sourceOrder: chapter.sourceOrder,
      contextJson: chapter.context.isEmpty ? '' : jsonEncode(chapter.context),
      title: chapter.title,
      chapterNumber: chapter.chapterNumber,
      volumeNumber: chapter.volumeNumber,
      scanlators: chapter.scanlators,
      language: chapter.language,
      dateUploaded: chapter.dateUploaded?.toUtc().toIso8601String(),
      url: chapter.url,
    ),
  ).writeToBuffer();

  @override
  WorkerPageListResponse decodeResponse(Uint8List ok) {
    final p = pb.PageListResponse.fromBuffer(ok);
    return WorkerPageListResponse(
      pages: <ChapterPage>[
        for (final pb.ChapterPage page in p.pages)
          ChapterPage(
            index: page.index,
            imageUrl: page.hasImageUrl() ? page.imageUrl : null,
            base64Data: page.hasBase64Data() ? page.base64Data : null,
            text: page.hasText() ? page.text : null,
            headers: Map<String, String>.unmodifiable(page.headers),
          ),
      ],
      warnings: p.warnings,
    );
  }
}

final class WorkerPageListResponse implements ProtocolPayload {
  const WorkerPageListResponse({required this.pages, this.warnings = const <String>[]});

  final List<ChapterPage> pages;
  final List<String> warnings;

  @override
  Uint8List toProtoBytes() => pb.PageListResponse(
    pages: <pb.ChapterPage>[
      for (final ChapterPage p in pages)
        pb.ChapterPage(
          index: p.index,
          imageUrl: p.imageUrl,
          base64Data: p.base64Data,
          text: p.text,
          headers: p.headers,
        ),
    ],
    warnings: warnings,
  ).writeToBuffer();
}

final class WorkerFiltersRequest extends WorkerRequest<WorkerFiltersResponse> {
  const WorkerFiltersRequest({required this.source, required this.settingsRevision});

  final SourceIdentity source;
  final String settingsRevision;

  @override
  WorkerOperation get operation => WorkerOperation.filters;

  @override
  Uint8List toProtoBytes() => pb.FiltersRequest(
    source: sourceIdentityToProto(source),
    settingsRevision: settingsRevision,
  ).writeToBuffer();

  @override
  WorkerFiltersResponse decodeResponse(Uint8List ok) {
    final p = pb.FiltersResponse.fromBuffer(ok);
    return WorkerFiltersResponse(
      filters: <SourceFilterDescriptor>[
        for (final pb.SourceFilterDescriptor f in p.filters) _filterFromProto(f),
      ],
    );
  }

  static SourceFilterDescriptor _filterFromProto(pb.SourceFilterDescriptor f) => SourceFilterDescriptor(
    id: f.id,
    title: f.title,
    kind: SourceFilterKind.values.firstWhere(
      (SourceFilterKind k) => k.name == f.kind,
      orElse: () => SourceFilterKind.text,
    ),
    options: <SourceFilterOption>[
      for (final pb.SourceFilterOption o in f.options) SourceFilterOption(id: o.id, label: o.label),
    ],
    children: <SourceFilterDescriptor>[
      for (final pb.SourceFilterDescriptor c in f.children) _filterFromProto(c),
    ],
    supportsExclude: f.supportsExclude,
  );
}

final class WorkerFiltersResponse implements ProtocolPayload {
  const WorkerFiltersResponse({required this.filters});

  final List<SourceFilterDescriptor> filters;

  @override
  Uint8List toProtoBytes() => pb.FiltersResponse(
    filters: <pb.SourceFilterDescriptor>[for (final SourceFilterDescriptor f in filters) _filterToProto(f)],
  ).writeToBuffer();

  static pb.SourceFilterDescriptor _filterToProto(SourceFilterDescriptor f) => pb.SourceFilterDescriptor(
    id: f.id,
    title: f.title,
    kind: f.kind.name,
    options: <pb.SourceFilterOption>[
      for (final SourceFilterOption o in f.options) pb.SourceFilterOption(id: o.id, label: o.label),
    ],
    children: <pb.SourceFilterDescriptor>[
      for (final SourceFilterDescriptor c in f.children) _filterToProto(c),
    ],
    supportsExclude: f.supportsExclude,
  );
}
