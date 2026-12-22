@TestOn('vm')
library;

import 'package:checks/checks.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:source_runtime/source_contracts.dart';
import 'package:test/scaffolding.dart';

import 'support/host_harness.dart';

void main() {
  group('Paperback 0.8 reader operations', () {
    test('chapterPages, listings, browse, and filters round-trip cleanly', () async {
      final HostUnderTest h = await HostUnderTest.load(
        bundle08('''
          exports.TestInfo = { name: 'Test 0.8', version: '1.0.0', language: 'en', contentRating: 'EVERYONE' };
          exports.Test = class {
            constructor(cheerio) {
              this.cheerio = cheerio;
              this.requestManager = App.createRequestManager({});
              this.stateManager = App.createSourceStateManager();
            }
            async getMangaDetails(id) { return App.createSourceManga({ id, mangaInfo: App.createMangaInfo({ titles: [id], image: '', desc: '', status: 'Ongoing' }) }); }
            async getChapters(id) { return []; }
            async getSearchResults(q, m) { return App.createPagedResults({ results: [] }); }
            async getChapterDetails(mangaId, chapterId) {
              return { id: chapterId, mangaId, pages: ['https://cdn.example/1.jpg', 'https://cdn.example/2.jpg'] };
            }
            async getHomePageSections(cb) {
              // Real 0.8 sources emit a skeleton first, then the populated section.
              cb({ id: 'popular', title: 'Popular', containsMoreItems: true });
              cb({ id: 'popular', title: 'Popular', containsMoreItems: true, items: [{ mangaId: 'm1', title: 'One Piece', image: 'https://cdn.example/c1.jpg' }] });
              cb({ id: 'latest', title: 'Latest Updates', containsMoreItems: true });
              cb({ id: 'latest', title: 'Latest Updates', containsMoreItems: true, items: [{ mangaId: 'm2', title: 'Frieren', image: 'https://cdn.example/c2.jpg' }] });
            }
            async getViewMoreItems(sectionId, metadata) {
              return { results: [{ mangaId: 'm3', title: 'Section ' + sectionId, image: '' }], metadata: { page: (metadata && metadata.page ? metadata.page : 1) + 1 } };
            }
            async getSearchTags() {
              return [{ id: 'genres', label: 'Genres', tags: [{ id: 'action', label: 'Action' }, { id: 'comedy', label: 'Comedy' }] }];
            }
          };'''),
        PaperbackApiFamily.v08,
      );
      try {
        final ChapterPageList pages = await h.host.chapterPages('Test', 'm1', 'c1');
        check(pages.pages.length).equals(2);
        check(pages.pages.first.imageUrl).equals('https://cdn.example/1.jpg');

        final List<CatalogListing> listings = await h.host.listings('Test');
        check(listings.length).equals(2);
        check(listings.first.id).equals('popular');

        final PaperbackSearchPage popular = await h.host.browse('Test', 'popular', null, null);
        check(popular.items.single.mangaId).equals('m1');
        check(popular.nextCursor).isNotNull();

        final PaperbackSearchPage popularPage2 = await h.host.browse('Test', 'popular', null, popular.nextCursor);
        check(popularPage2.items.single.mangaId).equals('m3');

        final PaperbackSearchPage latest = await h.host.browse('Test', 'latest', null, null);
        check(latest.items.single.mangaId).equals('m2');

        final PaperbackSearchPage more = await h.host.browse('Test', 'listing', 'popular', null);
        check(more.items.single.mangaId).equals('m3');
        check(more.nextCursor).isNotNull();

        final List<SourceFilterDescriptor> filters = await h.host.filters('Test');
        check(filters.length).equals(1);
        check(filters.first.title).equals('Genres');
      } finally {
        h.dispose();
      }
    });
  });

  group('Paperback 0.9 reader operations', () {
    test('chapterPages, listings, browse, and filters round-trip cleanly', () async {
      final HostUnderTest h = await HostUnderTest.load(
        bundle09('''
          e.Test = {
            async getMangaDetails(id) { return { mangaId: id, mangaInfo: { primaryTitle: id } }; },
            async getChapters(m) { return []; },
            async getSearchResults(q, m) { return { items: [] }; },
            async getChapterDetails(chapter) {
              return { id: chapter.chapterId, mangaId: chapter.sourceManga.mangaId, pages: ['https://cdn.example/' + (chapter.langCode || 'p09') + '.jpg'] };
            },
            async getDiscoverSections() {
              return [{ id: 'hot', title: 'Hot' }, { id: 'recent', title: 'Latest' }];
            },
            async getDiscoverSectionItems(section, metadata) {
              return { items: [{ mangaId: 'm-' + section.id, title: section.title, imageUrl: 'https://cdn.example/i.jpg' }], metadata: { p: 2 } };
            },
            async getSearchFilters() {
              return [
                {
                  id: 'tags',
                  title: 'Tags',
                  type: 'tags',
                  allowExclusion: true,
                  sections: [{ id: 'genres', title: 'Genres', tags: [{ id: '1', title: 'Sci-Fi' }] }],
                },
              ];
            },
          };'''),
        PaperbackApiFamily.v09,
      );
      try {
        final ChapterPageList pages = await h.host.chapterPages(
          'Test',
          'm1',
          'ch1',
          chapterContext: const <String, Object?>{'langCode': 'en'},
        );
        check(pages.pages.single.imageUrl).equals('https://cdn.example/en.jpg');

        final List<CatalogListing> listings = await h.host.listings('Test');
        check(listings.length).equals(2);

        final PaperbackSearchPage latest = await h.host.browse('Test', 'latest', null, null);
        check(latest.items.single.mangaId).equals('m-recent');
        check(latest.nextCursor).isNotNull();

        final List<SourceFilterDescriptor> filters = await h.host.filters('Test');
        final SourceFilterDescriptor first = filters.single;
        check(first.kind).equals(SourceFilterKind.group);
        check(first.supportsExclude).isTrue();
        check(first.children.single.id).equals('genres');
      } finally {
        h.dispose();
      }
    });
  });
}
