@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:mangayomi_plugin_loader/testing.dart';
import 'package:source_runtime/source_runtime.dart';
import 'package:source_runtime_testing/source_runtime_testing.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('Mangayomi Dart (d4rt) runtime end-to-end', () {
    test('executes a full Dart MProvider extension with DOM, filters, prefs, crypto, evalJsSync, and extractors', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_dart_e2e_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final siteClient = MockClient((http.Request req) async {
        if (req.url.path == '/popular') {
          return http.Response(
            '<div class="item"><a href="/series/1">Dart Hero</a><img data-src="https://img.example.test/d1.jpg"/></div>',
            200,
          );
        }
        if (req.url.path == '/search') {
          return http.Response(
            '<div class="item"><a href="/series/2">Q:${req.url.queryParameters['q']}|A:${req.url.queryParameters['author']}|S:${req.url.queryParameters['status']}</a></div>',
            200,
          );
        }
        if (req.url.path == '/series/1') {
          return http.Response(
            '<h1>Dart Hero</h1><p class="bio">Written in Dart</p><li class="ch"><a href="/read/1">Chapter 10</a></li>',
            200,
          );
        }
        if (req.url.path == '/embed/sibnet') {
          return http.Response('player.src([{src: "/v/12345.mp4"}]);', 200);
        }
        return http.Response('not found', 404);
      });

      final browserPort = FakeBrowserPort(
        pages: (Uri _) => const FakeWebPage(),
        hasDisplay: true,
        onEvaluate: (FakeBrowserSession _, String _) async => BrowserCompleted<String>(jsonEncode('dart-wv-ok')),
      );

      const dartSource = r'''
import 'package:mangayomi/bridge_lib.dart';

class TestDartProvider extends MProvider {
  TestDartProvider({required this.source});
  MSource source;
  final Client client = Client(source);

  @override
  bool get supportsLatest => true;

  @override
  Map<String, String> get headers => {'Referer': '${source.baseUrl}/', 'X-Dart': '1'};

  @override
  List<dynamic> getSourcePreferences() {
    return [
      EditTextPreference(key: 'customTag', title: 'Tag', value: 'default-tag'),
    ];
  }

  @override
  List<dynamic> getFilterList() {
    return [
      TextFilter('author', 'Author'),
      SelectFilter('status', 'Status', 0, [
        SelectFilterOption('All', 'all'),
        SelectFilterOption('Ongoing', 'ongoing'),
      ]),
    ];
  }

  // Exercises legacy pre-Dart-3.11 `final` formal parameter syntax used by
  // upstream Mangayomi Dart sources (e.g. Atsumaru, MangaPark).
  Future<String> _formatTag(final prefix, final value) async => '$prefix=$value';

  @override
  Future<MPages> getPopular(int page) async {
    final res = await client.get(Uri.parse('${source.baseUrl}/popular'));
    final doc = parseHtml(res.body);
    final items = doc.select('div.item');
    final list = <MManga>[];
    for (final el in items) {
      final a = el.selectFirst('a');
      final img = el.selectFirst('img');
      final m = MManga();
      m.name = a.text;
      m.link = a.getHref;
      m.imageUrl = img.getDataSrc;
      list.add(m);
    }
    return MPages(list, false);
  }

  @override
  Future<MPages> getLatestUpdates(int page) async {
    return await getPopular(page);
  }

  @override
  Future<MPages> search(String query, int page, FilterList filterList) async {
    String author = '';
    String status = '';
    for (final f in filterList.filters) {
      if (f.type == 'author') author = f.state;
      if (f.type == 'status') status = f.values[f.state].value;
    }
    final res = await client.get(Uri.parse('${source.baseUrl}/search?q=$query&author=$author&status=$status'));
    final doc = parseHtml(res.body);
    final a = doc.selectFirst('div.item a');
    final m = MManga();
    m.name = a.text;
    m.link = a.getHref;
    return MPages([m], false);
  }

  @override
  Future<MManga> getDetail(String url) async {
    final res = await client.get(Uri.parse('${source.baseUrl}$url'));
    final doc = parseHtml(res.body);
    final tag = getPreferenceValue(source.id, 'customTag');
    final formattedTag = await _formatTag('tag', tag);
    final jsCalc = evalJsSync('20 + 22');
    final wv = await evaluateJavascriptViaWebview('${source.baseUrl}$url', {}, ['document.title']);
    final dates = parseDates(['2025-03-20'], 'yyyy-MM-dd', 'en');
    final ch = MChapter();
    ch.name = doc.selectFirst('li.ch a').text;
    ch.url = doc.selectFirst('li.ch a').getHref;
    ch.dateUpload = dates[0];
    final m = MManga();
    m.name = doc.selectFirst('h1').text;
    m.description = '${doc.selectFirst('p.bio').text}|$formattedTag|js=$jsCalc|wv=$wv';
    m.status = MStatus.completed;
    m.genre = ['Fantasy'];
    m.chapters = [ch];
    return m;
  }

  @override
  Future<List<dynamic>> getPageList(String url) async {
    return ['https://img.example.test/page1.jpg'];
  }

  @override
  Future<List<MVideo>> getVideoList(String url) async {
    return await sibnetExtractor('${source.baseUrl}/embed/sibnet', 'HD');
  }

  @override
  Future<String> getHtmlContent(String name, String url) async {
    return '<article>$name:$url</article>';
  }

  @override
  Future<String> cleanHtmlContent(String html) async {
    return substringBetween(html, '<article>', '</article>');
  }
}

TestDartProvider main(MSource source) {
  return TestDartProvider(source: source);
}
''';

      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '555',
        numericId: 555,
        name: 'DartTestSource',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('test.dart'),
        language: MangayomiSourceLanguage.dart,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://dartsite.example.test',
        lang: 'en',
      );

      final provider = MangayomiSourceProvider(
        client: siteClient,
        siteClient: siteClient,
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
        browserPort: browserPort,
      );

      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(dartSource)),
      )).valueOrNull!;
      final settings = SettingsSnapshot(values: const <String, Object>{'customTag': 'configured-tag'});
      final SourcePackage pkg = (await provider.openPackage(admitted, settings)).valueOrNull!;
      addTearDown(pkg.close);

      final session = pkg.sessions.single as MangayomiSourceSession;
      check(session.sourceLanguage).equals(MangayomiSourceLanguage.dart);
      check(session.supportsLatest).isTrue();

      final SearchPage popular = (await session.browse(const BrowseRequest(mode: BrowseMode.popular))).valueOrNull!;
      check(popular.hits.single.title).equals('Dart Hero');
      check(popular.hits.single.coverUrl).equals('https://img.example.test/d1.jpg');

      final List<SourceFilterDescriptor> filters = (await session.fetchFilters()).valueOrNull!;
      check(filters.length).equals(2);

      final SearchPage searched = (await session.search(
        const SearchRequest(
          query: 'knight',
          filters: <FilterValue>[
            FilterValue(id: '0', value: 'Tolkien'),
            FilterValue(id: '1', value: '1'),
          ],
        ),
      )).valueOrNull!;
      check(searched.hits.single.title).equals('Q:knight|A:Tolkien|S:ongoing');

      final MangaSnapshot detail = (await session.fetchManga(popular.hits.single.ref)).valueOrNull!;
      check(detail.metadata.title).equals('Dart Hero');
      check(detail.metadata.status).equals(PublishingStatus.completed);
      check(detail.metadata.description).equals('Written in Dart|tag=configured-tag|js=42|wv=dart-wv-ok');
      check(detail.chapters.single.chapterNumber).equals(10.0);

      final ChapterPageList pages = (await session.fetchChapterPages(
        popular.hits.single.ref,
        detail.chapters.single,
      )).valueOrNull!;
      check(pages.pages.single.imageUrl).equals('https://img.example.test/page1.jpg');
      check(pages.pages.single.headers['X-Dart']).equals('1');

      final List<MVideo> videos = (await session.fetchVideos('/ep/1')).valueOrNull!;
      check(videos.single.quality).equals('HD - Sibnet');
      check(videos.single.url).equals('https://video.sibnet.ru/v/12345.mp4');

      final String novelHtml = (await session.fetchHtmlContent('Ch1', '/n/1')).valueOrNull!;
      check(novelHtml).equals('<article>Ch1:/n/1</article>');
      check((await session.cleanHtmlContent(novelHtml)).valueOrNull).equals('Ch1:/n/1');
    });

    test('kills runaway Dart worker isolate on operation deadline', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_dart_timeout_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      const loopDart = '''
import 'package:mangayomi/bridge_lib.dart';

class LoopProvider extends MProvider {
  LoopProvider({required this.source});
  MSource source;
  @override
  Future<MPages> getPopular(int page) async {
    var n = 0;
    while (true) {
      n++;
    }
  }
}

LoopProvider main(MSource source) => LoopProvider(source: source);
''';

      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '666',
        numericId: 666,
        name: 'LoopDart',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('loop.dart'),
        language: MangayomiSourceLanguage.dart,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://loop.example.test',
        lang: 'en',
      );

      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 404)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 300)),
      );
      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(loopDart)),
      )).valueOrNull!;
      final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
      addTearDown(pkg.close);

      final SourceOutcome<SearchPage> outcome = await (pkg.sessions.single as ReaderSourceSession).browse(
        const BrowseRequest(mode: BrowseMode.popular),
      );
      check(outcome.failureOrNull).isA<TimeoutFailure>();
    });

    test('maps Cloudflare challenge without browserPort to InteractionRequiredFailure in Dart isolate', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_dart_cf_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      const cfDart = r'''
import 'package:mangayomi/bridge_lib.dart';

class CfProvider extends MProvider {
  CfProvider({required this.source});
  MSource source;
  final Client client = Client(source);

  @override
  Future<MPages> getPopular(int page) async {
    await client.get(Uri.parse('${source.baseUrl}/cf'));
    return MPages([], false);
  }
}

CfProvider main(MSource source) => CfProvider(source: source);
''';

      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '667',
        numericId: 667,
        name: 'CfDart',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('cf.dart'),
        language: MangayomiSourceLanguage.dart,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://cf.example.test',
        lang: 'en',
      );
      final cfClient = MockClient(
        (http.Request _) async => http.Response(
          '<title>Just a moment...</title>',
          403,
          headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
        ),
      );
      final provider = MangayomiSourceProvider(
        client: cfClient,
        siteClient: cfClient,
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
      );
      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(cfDart)),
      )).valueOrNull!;
      final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
      addTearDown(pkg.close);

      final SourceOutcome<SearchPage> outcome = await (pkg.sessions.single as ReaderSourceSession).browse(
        const BrowseRequest(mode: BrowseMode.popular),
      );
      check(outcome.failureOrNull).isA<InteractionRequiredFailure>();
    });
  });
}
