@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:mangayomi_plugin_loader/testing.dart';
import 'package:source_runtime/source_runtime.dart';
import 'package:source_runtime_testing/source_runtime_testing.dart';
import 'package:test/scaffolding.dart';

Uint8List _buildFixtureEpub() {
  final archive = Archive();
  void addText(String path, String content) {
    final List<int> data = utf8.encode(content);
    archive.addFile(ArchiveFile(path, data.length, data));
  }

  addText('mimetype', 'application/epub+zip');
  addText(
    'META-INF/container.xml',
    '<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">'
        ' <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>'
        ' </container>',
  );
  addText(
    'OEBPS/content.opf',
    '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">'
        ' <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
        ' <dc:title>Test Novel</dc:title><dc:creator>Ada Author</dc:creator></metadata>'
        ' <manifest><item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>'
        ' <spine><itemref idref="ch1"/></spine></package>',
  );
  addText('OEBPS/ch1.xhtml', '<html><body><h1>Prologue</h1><p>Hello EPUB world.</p></body></html>');
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  group('Mangayomi JS runtime end-to-end', () {
    test('executes full ReaderSourceSession, DOM/XPath, crypto, filters, extractors, EPUB, and WebView', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_js_e2e_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final Uint8List epubBytes = _buildFixtureEpub();
      final recordedMethods = <String>[];
      final logs = <String>[];
      final redactor = Redactor();
      var cfAttempts = 0;

      final siteClient = MockClient((http.Request req) async {
        recordedMethods.add('${req.method} ${req.url}');
        final String path = req.url.path;
        if (path == '/popular') {
          return http.Response(
            '''
<html><body>
  <div class="card"><a href="/manga/1" class="title">Alpha Hero</a><img data-src="https://cdn.example.test/1.jpg"/><span>Ongoing</span></div>
  <div class="card"><a href="/manga/2" class="title">Beta Knight</a><img src="https://cdn.example.test/2.jpg"/><span>Completed</span></div>
</body></html>''',
            200,
          );
        }
        if (path == '/search') {
          return http.Response(
            jsonEncode(<String, Object?>{
              'items': <Map<String, Object?>>[
                <String, Object?>{
                  'name':
                      'Search:${req.url.queryParameters['q']}|author=${req.url.queryParameters['author']}|sort=${req.url.queryParameters['sort']}|genre=${req.url.queryParameters['genre']}',
                  'link': '/manga/99',
                  'imageUrl': 'https://cdn.example.test/99.jpg',
                },
              ],
              'hasNextPage': true,
            }),
            200,
          );
        }
        if (path == '/detail') {
          return http.Response(
            '<html><body><h1>Alpha Hero</h1><p class="desc">Great adventure</p>'
            ' <ul class="ch"><li><a href="/ch/1">Chapter 1</a></li></ul></body></html>',
            200,
          );
        }
        if (path == '/verbs') {
          return http.Response(jsonEncode(<String, Object?>{'method': req.method, 'body': req.body}), 200);
        }
        if (path == '/cf-protected') {
          cfAttempts++;
          if (cfAttempts == 1) {
            return http.Response(
              '<title>Just a moment...</title><div id="cf-chl"></div>',
              403,
              headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
            );
          }
          return http.Response('cleared:${req.headers['cookie'] ?? ''}', 200);
        }
        if (path == '/book.epub') {
          return http.Response.bytes(epubBytes, 200);
        }
        if (path == '/embed/dood') {
          return http.Response("var x = '/pass_md5/abc/token123';", 200);
        }
        if (path == '/pass_md5/abc/token123') {
          return http.Response('https://video.example.test/stream/', 200);
        }
        if (path == '/embed/streamwish') {
          return http.Response('<script>var f = {file:"https://cdn.example.test/master.m3u8"};</script>', 200);
        }
        if (path == '/master.m3u8') {
          return http.Response(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=1280x720\n720p/index.m3u8\n',
            200,
          );
        }
        return http.Response('not found', 404);
      });

      var cfProbeCount = 0;
      final browserPort = FakeBrowserPort(
        pages: (Uri _) => const FakeWebPage(),
        hasDisplay: true,
        onEvaluate: (FakeBrowserSession session, String script) async {
          if (script.contains('challenged')) {
            cfProbeCount++;
            if (cfProbeCount >= 1) {
              await session.setCookie(
                Uri.parse('https://site.example.test/'),
                const BrowserCookie(name: 'cf_clearance', value: 'ok-cf', domain: 'site.example.test'),
              );
            }
            return BrowserCompleted<String>(
              jsonEncode(<String, Object?>{'challenged': false, 'userAgent': 'Solved-UA/1.0'}),
            );
          }
          return BrowserCompleted<String>(jsonEncode('wv-token-42'));
        },
      );

      const jsSource = r'''
class DefaultExtension extends MProvider {
  get supportsLatest() { return false; }

  getHeaders(url) {
    return { Referer: this.source.baseUrl + '/', 'X-Source': 'mangayomi-test' };
  }

  getSourcePreferences() {
    return [
      { key: 'quality', listPreference: { title: 'Quality', valueIndex: 1, entries: ['Low', 'High'], entryValues: ['low', 'high'] } },
      { key: 'apiToken', editTextPreference: { title: 'Token', value: 'default-tok' } },
    ];
  }

  getFilterList() {
    return [
      { type_name: 'HeaderFilter', name: 'Filters' },
      { type_name: 'TextFilter', type: 'author', name: 'Author', state: '' },
      {
        type_name: 'SortFilter',
        type: 'sort',
        name: 'Sort',
        state: { index: 0, ascending: false, type_name: 'SortState' },
        values: [
          { name: 'Popular', value: 'pop', type_name: 'SelectOption' },
          { name: 'Newest', value: 'new', type_name: 'SelectOption' },
        ],
      },
      {
        type_name: 'GroupFilter',
        type: 'genres',
        name: 'Genres',
        state: [
          { type_name: 'TriState', type: 'g', name: 'Action', value: 'action', state: 0 },
        ],
      },
    ];
  }

  async getPopular(page) {
    const client = new Client();
    const res = await client.get(this.source.baseUrl + '/popular');
    const doc = new Document(res.body);
    const cards = doc.select('div.card:has(a.title)');
    const ongoing = doc.selectFirst('div.card:contains(Ongoing)');
    const list = cards.map((el) => ({
      name: el.selectFirst('a.title').text + (el.selectFirst('a.title').text === ongoing.selectFirst('a.title').text ? '*' : ''),
      link: el.selectFirst('a.title').getHref,
      imageUrl: el.selectFirst('img').getDataSrc,
    }));
    const xp = doc.xpathFirst('//div[@class="card"][2]/a/text()');
    if (xp !== 'Beta Knight') throw new Error('xpath mismatch: ' + xp);
    return { list, hasNextPage: false };
  }

  async search(query, page, filters) {
    let author = '';
    let sort = '';
    let genre = '';
    for (const f of filters || []) {
      if (f.type === 'author') author = f.state;
      if (f.type === 'sort') sort = f.values[f.state.index].value + ':' + f.state.ascending;
      if (f.type === 'genres') {
        for (const g of f.state) {
          if (g.state === 1) genre = g.value;
        }
      }
    }
    const client = new Client();
    const res = await client.get(
      `${this.source.baseUrl}/search?q=${encodeURIComponent(query)}&author=${encodeURIComponent(author)}&sort=${encodeURIComponent(sort)}&genre=${encodeURIComponent(genre)}`,
    );
    const data = JSON.parse(res.body);
    return { list: data.items, hasNextPage: data.hasNextPage };
  }

  async getDetail(url) {
    const client = new Client();
    const res = await client.get(this.source.baseUrl + '/detail');
    const doc = new Document(res.body);

    // Exercise PUT/DELETE/PATCH verbs, crypto, unpackJs, parseDates, SharedPreferences, and Cloudflare retry.
    const putRes = await client.put(this.source.baseUrl + '/verbs', { 'Content-Type': 'application/json' }, { ok: true });
    const delRes = await client.delete(this.source.baseUrl + '/verbs');
    const patchRes = await client.patch(this.source.baseUrl + '/verbs', { 'Content-Type': 'application/json' }, { p: 1 });
    if (JSON.parse(putRes.body).method !== 'PUT') throw new Error('put failed');
    if (JSON.parse(delRes.body).method !== 'DELETE') throw new Error('delete failed');
    if (JSON.parse(patchRes.body).method !== 'PATCH') throw new Error('patch failed');

    const enc = cryptoHandler('secret-msg', '1234567890123456', '1234567890123456', true);
    const dec = cryptoHandler(enc, '1234567890123456', '1234567890123456', false);
    if (dec !== 'secret-msg') throw new Error('cryptoHandler mismatch');

    const cjs = encryptAESCryptoJS('hello-cjs', 'pass123');
    if (decryptAESCryptoJS(cjs, 'pass123') !== 'hello-cjs') throw new Error('cryptoJS mismatch');

    const unpacked = unpackJs("eval(function(p,a,c,k,e,d){return p}('0=1',2,2,'foo|bar'.split('|'),0,{}))");
    if (!unpacked.includes('foo=bar')) throw new Error('unpackJs mismatch: ' + unpacked);

    const prefs = new SharedPreferences();
    console.log('token=' + prefs.get('apiToken'));
    prefs.setString('sessionCookie', 'my-secret-cookie-xyz');
    const quality = prefs.get('quality');
    const cfRes = await client.get(this.source.baseUrl + '/cf-protected');
    const wv = await evaluateJavascriptViaWebview(this.source.baseUrl + '/detail', {}, ['document.title'], 10);
    const dates = parseDates(['2025-01-15'], 'yyyy-MM-dd', 'en');

    return {
      name: doc.selectFirst('h1').text,
      description: `${doc.selectFirst('p.desc').text}|q=${quality}|cf=${cfRes.body}|wv=${wv}`,
      status: 0,
      genre: ['Action', 'Adventure'],
      chapters: [{ name: 'Chapter 1', url: '/ch/1', dateUpload: dates[0], scanlator: 'TeamA' }],
    };
  }

  async getPageList(url) {
    return [
      'https://img.example.test/p1.png',
      { url: 'https://img.example.test/p2.png', headers: { 'X-Page': '2' } },
    ];
  }

  async getVideoList(url) {
    const dood = await doodExtractor(this.source.baseUrl + '/embed/dood', '1080p');
    const wish = await streamWishExtractor(this.source.baseUrl + '/embed/streamwish', 'Sub');
    const proxied = await createHlsProxyUrl(wish[0].url, { Referer: this.source.baseUrl });
    return [...dood, { ...wish[0], url: proxied }];
  }

  async getHtmlContent(name, url) {
    const book = await parseEpub('../../evil', this.source.baseUrl + '/book.epub', {});
    const chapterHtml = await parseEpubChapter('../../evil', this.source.baseUrl + '/book.epub', {}, book.chapters[0]);
    return `${book.title}|${book.author}|${chapterHtml}`;
  }

  async cleanHtmlContent(html) {
    return html.replace(/<[^>]+>/g, '').trim();
  }
}
''';

      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '777',
        numericId: 777,
        name: 'FullJsSource',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('full.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://site.example.test',
        lang: 'en',
        hasCloudflare: true,
      );

      final provider = MangayomiSourceProvider(
        client: siteClient,
        siteClient: siteClient,
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
        browserPort: browserPort,
        interactionTimeout: const Duration(seconds: 5),
        cloudflareAutoSolveWait: Duration.zero,
        hlsProxyResolver: (String url, Map<String, String> _) async => 'http://127.0.0.1:9000/proxy?u=$url',
        onLog: (String line) => logs.add(redactor.redact(line)),
        onSecret: redactor.addSecret,
      );

      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(jsSource)),
      )).valueOrNull!;
      final settings = SettingsSnapshot(
        values: const <String, Object>{'quality': 'ultra'},
        secrets: const <String, String>{'apiToken': 'super-secret-token-999'},
      );
      final SourcePackage pkg = (await provider.openPackage(admitted, settings)).valueOrNull!;
      addTearDown(pkg.close);

      final session = pkg.sessions.single as MangayomiSourceSession;
      check(session.supportsLatest).isFalse();

      // Latest browse fails cleanly when supportsLatest == false.
      final SourceOutcome<SearchPage> latest = await session.browse(const BrowseRequest(mode: BrowseMode.latest));
      check(latest.failureOrNull).isA<CapabilityUnavailableFailure>();

      // Popular browse verifies DOM, :has/:contains, getDataSrc, and XPath.
      final SearchPage popular = (await session.browse(const BrowseRequest(mode: BrowseMode.popular))).valueOrNull!;
      check(popular.hits.length).equals(2);
      check(popular.hits[0].title).equals('Alpha Hero*');
      check(popular.hits[0].coverUrl).equals('https://cdn.example.test/1.jpg');

      // Filters round-trip (note HeaderFilter skipped; indices align with original list).
      final List<SourceFilterDescriptor> descriptors = (await session.fetchFilters()).valueOrNull!;
      check(descriptors.map((SourceFilterDescriptor d) => d.kind).toList()).deepEquals(<SourceFilterKind>[
        SourceFilterKind.text,
        SourceFilterKind.sort,
        SourceFilterKind.group,
      ]);

      // Unfiltered search still seeds default getFilterList() (matching Weeb Central).
      final SearchPage unfilteredSearch = (await session.search(const SearchRequest(query: 'hero'))).valueOrNull!;
      check(unfilteredSearch.hits.single.title).equals('Search:hero|author=|sort=pop:false|genre=');

      final SearchPage searched = (await session.search(
        const SearchRequest(
          query: 'hero',
          filters: <FilterValue>[
            FilterValue(id: '1', value: 'Oda'),
            FilterValue(id: '2', value: <String, Object?>{'index': 1, 'ascending': true}),
            FilterValue(id: '3.0', value: 'include'),
          ],
        ),
      )).valueOrNull!;
      check(searched.hits.single.title).equals('Search:hero|author=Oda|sort=new:true|genre=action');
      check(searched.nextCursor).equals('2');

      // Details verifies verbs, crypto, unpackJs, SharedPreferences, CF retry, WebView, and parseDates.
      final MangaSnapshot snapshot = (await session.fetchManga(popular.hits[0].ref)).valueOrNull!;
      check(snapshot.metadata.title).equals('Alpha Hero');
      check(snapshot.metadata.status).equals(PublishingStatus.ongoing);
      check(snapshot.metadata.description).equals(
        'Great adventure|q=ultra|cf=cleared:cf_clearance=ok-cf|wv=wv-token-42',
      );
      check(snapshot.chapters.single.chapterNumber).equals(1.0);
      check(snapshot.chapters.single.dateUploaded?.year).equals(2025);
      // Verify secret redaction in console.log output.
      check(logs.any((String l) => l.contains('super-secret-token-999'))).isFalse();

      // Chapter pages merge source default headers with per-page headers.
      final ChapterPageList pages = (await session.fetchChapterPages(
        popular.hits[0].ref,
        snapshot.chapters.single,
      )).valueOrNull!;
      check(pages.pages.length).equals(2);
      check(pages.pages[0].headers['X-Source']).equals('mangayomi-test');
      check(pages.pages[1].headers['X-Source']).equals('mangayomi-test');
      check(pages.pages[1].headers['X-Page']).equals('2');

      // Video extractors + HLS proxy hook.
      final List<MVideo> videos = (await session.fetchVideos('/ep/1')).valueOrNull!;
      check(videos.length).equals(2);
      check(videos[0].quality).equals('1080p - DoodStream');
      check(videos[0].url).contains('https://video.example.test/stream/');
      check(videos[1].url).equals('http://127.0.0.1:9000/proxy?u=https://cdn.example.test/720p/index.m3u8');

      // Novel + in-memory EPUB parsing (with path-traversal bookName safely ignored).
      final String htmlContent = (await session.fetchHtmlContent('Prologue', '/ch/1')).valueOrNull!;
      check(htmlContent).contains('Test Novel|Ada Author|');
      check(htmlContent).contains('Hello EPUB world.');
      final String cleaned = (await session.cleanHtmlContent('<p>Hello <b>World</b></p>')).valueOrNull!;
      check(cleaned).equals('Hello World');
    });

    test('interrupts infinite JS loops via JsInterruptToken deadline', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_js_timeout_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '888',
        numericId: 888,
        name: 'LoopJs',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('loop.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://loop.example.test',
        lang: 'en',
      );
      const loopJs = '''
class DefaultExtension extends MProvider {
  async getPopular(page) { while (true) {} }
}
''';
      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 404)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 250)),
      );
      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(loopJs)),
      )).valueOrNull!;
      final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
      addTearDown(pkg.close);

      final SourceOutcome<SearchPage> outcome = await (pkg.sessions.single as ReaderSourceSession).browse(
        const BrowseRequest(mode: BrowseMode.popular),
      );
      check(outcome.failureOrNull).isA<TimeoutFailure>();
    });
  });
}
