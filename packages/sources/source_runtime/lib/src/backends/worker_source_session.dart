import 'package:source_runtime/src/backends/protocol_payloads.dart';
import 'package:source_runtime/src/backends/worker_supervisor.dart';
import 'package:source_runtime/src/backends/worker_types.dart';
import 'package:source_runtime/src/contracts/cancellation.dart';
import 'package:source_runtime/src/contracts/identity.dart';
import 'package:source_runtime/src/contracts/outcome.dart';
import 'package:source_runtime/src/contracts/reader.dart';
import 'package:source_runtime/src/contracts/source.dart';

/// A [SourceSession] backed by a source hosted in a supervised worker.
///
/// Searches for one source coalesce (newest query wins). Ephemeral session
/// handles are forwarded only within the generation that issued them; after a
/// restart the worker receives the durable native reference alone and must
/// rehydrate from it (KTD3).
///
/// [settingsRevision] follows the package's current settings in the
/// supervisor, so after [WorkerSupervisor.updateSettings] references
/// confirmed under the previous revision are stale.
class WorkerSourceSession implements ReaderSourceSession {
  WorkerSourceSession({
    required this.supervisor,
    required this.identity,
    required this.displayName,
    required this.capabilities,
    required String settingsRevision,
  }) : _initialRevision = settingsRevision;

  final WorkerSupervisor supervisor;

  @override
  final SourceIdentity identity;

  @override
  final String displayName;

  @override
  final SourceCapabilities capabilities;

  final String _initialRevision;

  @override
  String get settingsRevision => supervisor.settingsOf(identity.packageId)?.revision ?? _initialRevision;

  bool _closed = false;

  SearchPage _toSearchPage(WorkerSearchResponse ok) {
    // The reply came from the current worker, so its handles belong to the
    // current generation.
    final int replyGeneration = supervisor.generation;
    return SearchPage(
      hits: <SearchHit>[
        for (final WorkerSearchHit h in ok.hits)
          SearchHit(
            ref: h.hit.ref.withHandle(
              h.handle == null ? null : SessionHandle(generation: replyGeneration, value: h.handle!),
            ),
            title: h.hit.title,
            coverUrl: h.hit.coverUrl,
            authors: h.hit.authors,
          ),
      ],
      nextCursor: ok.nextCursor,
      warnings: ok.warnings,
    );
  }

  @override
  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel}) async {
    if (guardSessionCall<SearchPage>(this, isClosed: _closed, operation: SourceOperation.search)
        case final SourceFailed<SearchPage> failed) {
      return failed;
    }
    final SourceOutcome<WorkerSearchResponse> outcome = await supervisor.send(
      identity.packageId,
      WorkerSearchRequest(source: identity, settingsRevision: settingsRevision, request: request),
      cancel: cancel,
      coalesceKey: 'search:${identity.sourceId}',
    );
    return outcome.map(_toSearchPage);
  }

  @override
  Future<SourceOutcome<MangaSnapshot>> fetchManga(NativeMangaRef ref, {CancellationToken? cancel}) async {
    if (guardSessionCall<MangaSnapshot>(this, isClosed: _closed, operation: SourceOperation.mangaDetails, ref: ref)
        case final SourceFailed<MangaSnapshot> failed) {
      return failed;
    }
    final SessionHandle? handle = ref.handle;
    final SourceOutcome<WorkerDetailsResponse> outcome = await supervisor.send(
      identity.packageId,
      WorkerDetailsRequest(
        source: identity,
        settingsRevision: settingsRevision,
        ref: ref,
        handle: handle != null && handle.generation == supervisor.generation ? handle.value : null,
      ),
      cancel: cancel,
    );
    return outcome.map(
      (WorkerDetailsResponse ok) =>
          MangaSnapshot(ref: ref.withHandle(null), metadata: ok.metadata, chapters: ok.chapters),
    );
  }

  @override
  Future<SourceOutcome<SearchPage>> browse(BrowseRequest request, {CancellationToken? cancel}) async {
    if (guardSessionCall<SearchPage>(this, isClosed: _closed, operation: SourceOperation.browse)
        case final SourceFailed<SearchPage> failed) {
      return failed;
    }
    final SourceOutcome<WorkerSearchResponse> outcome = await supervisor.send(
      identity.packageId,
      WorkerBrowseRequest(source: identity, settingsRevision: settingsRevision, request: request),
      cancel: cancel,
      coalesceKey: 'browse:${identity.sourceId}:${request.mode.name}:${request.listingId ?? ''}',
    );
    return outcome.map(_toSearchPage);
  }

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({CancellationToken? cancel}) async {
    if (guardSessionCall<List<CatalogListing>>(this, isClosed: _closed, operation: SourceOperation.browse)
        case final SourceFailed<List<CatalogListing>> failed) {
      return failed;
    }
    return const SourceSuccess<List<CatalogListing>>(<CatalogListing>[
      CatalogListing(id: 'popular', name: 'Popular'),
      CatalogListing(id: 'latest', name: 'Latest'),
    ]);
  }

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({CancellationToken? cancel}) async {
    if (guardSessionCall<List<SourceFilterDescriptor>>(this, isClosed: _closed, operation: SourceOperation.filters)
        case final SourceFailed<List<SourceFilterDescriptor>> failed) {
      return failed;
    }
    final SourceOutcome<WorkerFiltersResponse> outcome = await supervisor.send(
      identity.packageId,
      WorkerFiltersRequest(source: identity, settingsRevision: settingsRevision),
      cancel: cancel,
    );
    return outcome.map((WorkerFiltersResponse ok) => ok.filters);
  }

  @override
  Future<SourceOutcome<ChapterPageList>> fetchChapterPages(
    NativeMangaRef manga,
    NativeChapter chapter, {
    CancellationToken? cancel,
  }) async {
    if (guardSessionCall<ChapterPageList>(
          this,
          isClosed: _closed,
          operation: SourceOperation.chapterPages,
          ref: manga,
        )
        case final SourceFailed<ChapterPageList> failed) {
      return failed;
    }
    final SourceOutcome<WorkerPageListResponse> outcome = await supervisor.send(
      identity.packageId,
      WorkerPageListRequest(source: identity, settingsRevision: settingsRevision, manga: manga, chapter: chapter),
      cancel: cancel,
    );
    return outcome.map((WorkerPageListResponse ok) => ChapterPageList(pages: ok.pages, warnings: ok.warnings));
  }

  /// Closes the session and asks the worker to drop every live object it
  /// cached for this source (`dispose`). Durable references stay valid.
  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (supervisor.state != WorkerState.ready || supervisor.settingsOf(identity.packageId) == null) return;
    // Best effort: a failed dispose only delays freeing worker memory.
    await supervisor.send(identity.packageId, DisposeRequest(source: identity));
  }
}
