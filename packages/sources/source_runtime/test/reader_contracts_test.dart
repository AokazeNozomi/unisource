import 'package:checks/checks.dart';
import 'package:source_runtime/source_contracts.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('BackgroundGate ReaderSourceSession forwarding', () {
    const id = SourceIdentity(
      ecosystem: 'aidoku',
      packageId: 'en.example',
      sourceId: 'en.example',
      artifact: ArtifactBinding(sha256: 'abc', kind: 'aix', version: '1'),
    );
    const mangaRef = NativeMangaRef(source: id, mangaId: 'm1', settingsRevision: 'r1');
    const chapter = NativeChapter(chapterId: 'c1', sourceOrder: 0, title: 'Ch 1');

    test('forwards reader operations when foregrounded and blocks when backgrounded', () async {
      final gate = BackgroundGate();
      final SourceProvider gated = gate.provider(_FakeReaderProvider(id));
      final SourcePackage pkg = (await gated.openPackage(
        _FakeArtifact(),
        SettingsSnapshot(),
      )).valueOrNull!;
      final session = pkg.sessions.single as ReaderSourceSession;

      final SourceOutcome<ChapterPageList> ok = await session.fetchChapterPages(mangaRef, chapter);
      check(ok).isA<SourceSuccess<ChapterPageList>>();
      check(ok.valueOrNull!.pages.single.imageUrl).equals('https://cdn.example/p0.jpg');

      gate.setBackgrounded(true);
      final SourceOutcome<ChapterPageList> blocked = await session.fetchChapterPages(mangaRef, chapter);
      check(blocked).isA<SourceFailed<ChapterPageList>>();
      check(blocked.failureOrNull).isA<CancelledFailure>();

      await pkg.close();
    });
  });

  group('Session guard and page cursor helpers', () {
    const id = SourceIdentity(
      ecosystem: 'aidoku',
      packageId: 'en.example',
      sourceId: 'en.example',
      artifact: ArtifactBinding(sha256: 'abc', kind: 'aix', version: '1'),
    );
    const otherId = SourceIdentity(
      ecosystem: 'aidoku',
      packageId: 'en.other',
      sourceId: 'en.other',
      artifact: ArtifactBinding(sha256: 'def', kind: 'aix', version: '1'),
    );

    test('guardSessionCall checks closed, capability, and stale reference in order', () async {
      final SourcePackage pkg = (await _FakeReaderProvider(id).openPackage(
        _FakeArtifact(),
        SettingsSnapshot(),
      )).valueOrNull!;
      final SourceSession session = pkg.sessions.single;

      check(guardSessionCall<void>(session, isClosed: true)?.failure).isA<RuntimeUnavailableFailure>();
      check(
        guardSessionCall<void>(session, isClosed: false, operation: SourceOperation.settings)?.failure,
      ).isA<CapabilityUnavailableFailure>();
      check(
        guardSessionCall<void>(
          session,
          isClosed: false,
          operation: SourceOperation.chapterPages,
          ref: const NativeMangaRef(source: otherId, mangaId: 'm1', settingsRevision: 'r1'),
        )?.failure,
      ).isA<StaleReferenceFailure>();
      check(
        guardSessionCall<void>(
          session,
          isClosed: false,
          operation: SourceOperation.chapterPages,
          ref: NativeMangaRef(source: id, mangaId: 'm1', settingsRevision: session.settingsRevision),
        ),
      ).isNull();
    });
  });
}

final class _FakeArtifact implements VerifiedArtifact {
  @override
  ArtifactBinding get binding => const ArtifactBinding(sha256: 'abc', kind: 'aix', version: '1');

  @override
  Future<Never> readVerified() async => throw UnimplementedError();
}

final class _FakeReaderProvider implements SourceProvider {
  _FakeReaderProvider(this._id);
  final SourceIdentity _id;

  @override
  String get ecosystem => _id.ecosystem;

  @override
  Future<SourceOutcome<SourcePackage>> openPackage(
    VerifiedArtifact artifact,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async => SourceSuccess<SourcePackage>(_FakePackage(_FakeReaderSession(_id, settings.revision)));
}

final class _FakePackage implements SourcePackage {
  _FakePackage(this._session);
  final ReaderSourceSession _session;

  @override
  String get packageId => _session.identity.packageId;

  @override
  List<SourceSession> get sessions => <SourceSession>[_session];

  @override
  Future<void> close() => _session.close();
}

final class _FakeReaderSession implements ReaderSourceSession {
  _FakeReaderSession(this.identity, this.settingsRevision);

  @override
  final SourceIdentity identity;

  @override
  final String settingsRevision;

  @override
  String get displayName => 'Fake';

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
      const SourceSuccess<SearchPage>(SearchPage(hits: <SearchHit>[]));

  @override
  Future<SourceOutcome<MangaSnapshot>> fetchManga(NativeMangaRef ref, {CancellationToken? cancel}) async =>
      SourceSuccess<MangaSnapshot>(
        MangaSnapshot(
          ref: ref,
          metadata: const MangaMetadata(title: 'Fake'),
          chapters: const <NativeChapter>[],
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
  Future<SourceOutcome<ChapterPageList>> fetchChapterPages(
    NativeMangaRef manga,
    NativeChapter chapter, {
    CancellationToken? cancel,
  }) async => SourceSuccess<ChapterPageList>(
    ChapterPageList(pages: const <ChapterPage>[ChapterPage(index: 0, imageUrl: 'https://cdn.example/p0.jpg')]),
  );

  @override
  Future<void> close() async {}
}
