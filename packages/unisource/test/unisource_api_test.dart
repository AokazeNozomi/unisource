import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:unisource/unisource.dart';

const _identity = SourceIdentity(
  ecosystem: 'test',
  packageId: 'pkg.demo',
  sourceId: 'demo',
  artifact: ArtifactBinding(sha256: 'abc', kind: 'test', version: '1.0.0'),
);

final class _FakeReaderSession implements ReaderSourceSession {
  @override
  SourceIdentity get identity => _identity;

  @override
  String get displayName => 'Demo Source';

  @override
  String get settingsRevision => 'rev-1';

  @override
  SourceCapabilities get capabilities => SourceCapabilities(
    operations: const <SourceOperation>{
      SourceOperation.search,
      SourceOperation.mangaDetails,
      SourceOperation.chapterList,
      SourceOperation.chapterPages,
      SourceOperation.browse,
      SourceOperation.filters,
    },
  );

  @override
  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel}) async =>
      const SourceSuccess<SearchPage>(
        SearchPage(
          hits: <SearchHit>[
            SearchHit(
              ref: NativeMangaRef(source: _identity, mangaId: 'item-1', settingsRevision: 'rev-1'),
              title: 'Demo Title',
            ),
          ],
        ),
      );

  @override
  Future<SourceOutcome<SearchPage>> browse(BrowseRequest request, {CancellationToken? cancel}) async =>
      const SourceSuccess<SearchPage>(SearchPage(hits: <SearchHit>[]));

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({CancellationToken? cancel}) async =>
      const SourceSuccess<List<CatalogListing>>(<CatalogListing>[CatalogListing(id: 'popular', name: 'Popular')]);

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({CancellationToken? cancel}) async =>
      const SourceSuccess<List<SourceFilterDescriptor>>(<SourceFilterDescriptor>[]);

  @override
  Future<SourceOutcome<MangaSnapshot>> fetchManga(NativeMangaRef ref, {CancellationToken? cancel}) async =>
      SourceSuccess<MangaSnapshot>(
        MangaSnapshot(
          ref: ref,
          metadata: const MangaMetadata(title: 'Demo Title'),
          chapters: const <NativeChapter>[
            NativeChapter(chapterId: 'u-1', sourceOrder: 0, title: 'Unit 1', chapterNumber: 1),
          ],
        ),
      );

  @override
  Future<SourceOutcome<ChapterPageList>> fetchChapterPages(
    NativeMangaRef manga,
    NativeChapter chapter, {
    CancellationToken? cancel,
  }) async => SourceSuccess<ChapterPageList>(
    ChapterPageList(pages: const <ChapterPage>[ChapterPage(index: 0, imageUrl: 'https://example.invalid/1.png')]),
  );

  @override
  Future<void> close() async {}
}

void main() {
  test('SourceSessionAdapter exposes media-agnostic ItemSnapshot and sealed UnitContent', () async {
    final UnisourceSession session = SourceSessionAdapter(
      _FakeReaderSession(),
      language: 'en',
    );

    final SearchPage page = (await session.search(const SearchRequest(query: 'Demo'))).valueOrNull!;
    check(page.hits.length).equals(1);

    final ref = ItemRef.fromNativeMangaRef(page.hits.first.ref);
    final ItemSnapshot snapshot = (await session.fetchItem(ref)).valueOrNull!;
    check(snapshot.metadata.title).equals('Demo Title');
    check(snapshot.metadata.contentKind).equals(ContentKind.manga);
    check(snapshot.units.length).equals(1);

    final UnitContent content = (await session.fetchUnitContent(ref, snapshot.units.first)).valueOrNull!;
    check(content).isA<PageListContent>();
    check((content as PageListContent).pages.first.imageUrl).equals('https://example.invalid/1.png');
    await session.close();
  });
}
