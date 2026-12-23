@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:paperback_plugin_loader/testing.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_runner/unisource_runner.dart';

void main() {
  test('Paperback 0.8 and 0.9 search and browse pass FilterValue selections into JS', () async {
    final Directory tmp = Directory.systemTemp.createTempSync('pb_filters_');
    addTearDown(() => tmp.deleteSync(recursive: true));

    final Uri repo = Uri.parse('https://pb.example.test/');
    final provider = PaperbackSourceProvider(
      client: MockClient((http.Request _) async => http.Response('', 404)),
      cache: ArtifactCache(tmp),
      trust: yesNoTrust((Uri _, String _) async => true),
    );

    // 0.8 bundle that echoes includedTags / excludedTags into returned hit title.
    const bundle08 = '''
this.Sources = {
  FilterTest08Info: { name: 'FilterTest08', version: '1.0.0', language: 'en', contentRating: 'EVERYONE' },
  FilterTest08: class {
    async getSearchTags() {
      return [{ id: 'genres', label: 'Genres', tags: [{ id: 'act', label: 'Action' }, { id: 'hor', label: 'Horror' }] }];
    }
    async getSearchResults(query, metadata) {
      const inc = (query.includedTags || []).map(t => t.id + ':' + t.label).join(',');
      const exc = (query.excludedTags || []).map(t => t.id + ':' + t.label).join(',');
      return { results: [{ mangaId: 'm1', title: query.title + '|inc=' + inc + '|exc=' + exc }] };
    }
    async getMangaDetails(id) { return { id, mangaInfo: { titles: ['M1'] } }; }
    async getChapters(id) { return []; }
  }
};
''';
    final entry08 = PaperbackCatalogEntry(
      repository: repo,
      family: PaperbackApiFamily.v08,
      sourceId: 'FilterTest08',
      name: 'FilterTest08',
      version: '1.0.0',
      bundleUrl: repo.resolve('FilterTest08/source.js'),
      contentRating: ContentRatingLevel.safe,
    );
    final ArtifactLease lease08 = (await provider.admit(
      entry08,
      Uint8List.fromList(utf8.encode(bundle08)),
    )).valueOrNull!;
    final SourcePackage pkg08 = (await provider.openPackage(lease08, SettingsSnapshot())).valueOrNull!;
    addTearDown(pkg08.close);
    final session08 = pkg08.sessions.single as ReaderSourceSession;

    final SearchPage page08 = (await session08.search(
      const SearchRequest(
        query: 'hero',
        filters: <FilterValue>[
          FilterValue(
            id: 'genres',
            value: <String, Object?>{
              'include': <String>['act'],
              'exclude': <String>['hor'],
            },
          ),
        ],
      ),
    )).valueOrNull!;
    check(page08.hits.single.title).equals('hero|inc=act:Action|exc=hor:Horror');

    // 0.9 bundle that echoes query.filters (verifying tag section aggregation under parent filter id).
    const bundle09 = '''
var source = {
  FilterTest09: {
    async getSearchFilters() {
      return [
        { id: 'status', type: 'dropdown', title: 'Status', options: [{ id: 'on', value: 'Ongoing' }] },
        {
          id: 'tags',
          type: 'tags',
          title: 'Tags',
          allowExclusion: true,
          sections: [
            { id: 'sec_genre', title: 'Genre', tags: [{ id: 'g1', title: 'Action' }, { id: 'g2', title: 'Drama' }] },
          ],
        },
      ];
    },
    async getSearchResults(query, metadata) {
      return { items: [{ mangaId: 'm9', title: query.title + '|' + JSON.stringify(query.filters || []) }] };
    },
    async getMangaDetails(id) { return { mangaId: id, mangaInfo: { primaryTitle: 'M9' } }; },
    async getChapters(manga) { return []; }
  }
};
''';
    final entry09 = PaperbackCatalogEntry(
      repository: repo,
      family: PaperbackApiFamily.v09,
      sourceId: 'FilterTest09',
      name: 'FilterTest09',
      version: '1.0.0',
      bundleUrl: repo.resolve('FilterTest09/index.js'),
      contentRating: ContentRatingLevel.safe,
    );
    final ArtifactLease lease09 = (await provider.admit(
      entry09,
      Uint8List.fromList(utf8.encode(bundle09)),
    )).valueOrNull!;
    final SourcePackage pkg09 = (await provider.openPackage(lease09, SettingsSnapshot())).valueOrNull!;
    addTearDown(pkg09.close);
    final session09 = pkg09.sessions.single as ReaderSourceSession;

    final SearchPage page09 = (await session09.browse(
      const BrowseRequest(
        mode: BrowseMode.popular,
        filters: <FilterValue>[
          FilterValue(id: 'status', value: 'on'),
          FilterValue(
            id: 'sec_genre',
            value: <String, Object?>{
              'include': <String>['g1'],
              'exclude': <String>['g2'],
            },
          ),
        ],
      ),
    )).valueOrNull!;
    check(page09.hits.single.title).contains('"id":"status","value":"on"');
    check(page09.hits.single.title).contains('"id":"tags","value":{"g1":"included","g2":"excluded"}');
  });
}
