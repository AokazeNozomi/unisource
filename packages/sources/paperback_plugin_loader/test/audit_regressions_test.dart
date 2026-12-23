@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_runner/unisource_runner.dart';
import 'package:unisource_test/unisource_test.dart';

import 'support/host_harness.dart';

void main() {
  group('Paperback HTTP and JS asset fixes', () {
    test('PaperbackHttp merges Cookie header case-insensitively without overwriting or duplicating', () async {
      http.Request? captured;
      final client = MockClient((http.Request req) async {
        captured = req;
        return http.Response('ok', 200);
      });
      final net = PaperbackHttp(client);
      await net.exchange(
        <String, Object?>{
          'url': 'https://example.test/data',
          'method': 'GET',
          'headers': <String, Object?>{'Cookie': 'existing=1;'},
          'cookies': <String, Object?>{'added': '2'},
        },
        maxBodyBytes: 1024 * 1024,
      );
      check(captured).isNotNull();
      final List<String> cookieKeys = captured!.headers.keys.where((String k) => k.toLowerCase() == 'cookie').toList();
      check(cookieKeys).deepEquals(<String>['Cookie']);
      check(captured!.headers['Cookie']).equals('existing=1; added=2;');
    });

    test(
      'prelude.js strips Authorization/Cookie on cross-origin redirect and Content-Type/Length on POST->GET',
      () async {
        final seen = <http.Request>[];
        final client = MockClient((http.Request req) async {
          seen.add(req);
          if (req.url.toString() == 'https://origin-a.test/start') {
            return http.Response(
              '',
              302,
              headers: const <String, String>{
                'location': 'https://origin-b.test/final',
                'set-cookie': 'a_sess=secret; Path=/',
              },
            );
          }
          return http.Response('done', 200);
        });

        final HostUnderTest h = await HostUnderTest.load(
          bundle08('''
          exports.TestInfo = { name: 'RedirectTest', version: '1.0.0', language: 'en', contentRating: 'EVERYONE' };
          exports.Test = class {
            constructor() { this.requestManager = App.createRequestManager({ requestsPerSecond: 100 }); }
            async getMangaDetails(id) { return App.createSourceManga({ id, mangaInfo: App.createMangaInfo({ titles: [id], image: '', desc: '', status: 'Ongoing' }) }); }
            async getChapters(id) { return []; }
            async getSearchResults(query, metadata) {
              await this.requestManager.schedule(App.createRequest({
                url: 'https://origin-a.test/start',
                method: 'POST',
                headers: {
                  'Authorization': 'Bearer secret-token',
                  'Content-Type': 'application/x-www-form-urlencoded',
                  'Content-Length': '9',
                  'X-Safe': 'keep',
                },
                cookies: [App.createCookie({ name: 'sid', value: 'orig', domain: 'origin-a.test' })],
                data: { 'a&b': '1=2 3' },
              }), 0);
              return App.createPagedResults({ results: [] });
            }
          };
        '''),
          PaperbackApiFamily.v08,
          client: client,
        );
        addTearDown(h.dispose);

        await h.search('q');
        check(seen.length).equals(2);
        // Hop 1: form-urlencoded body used encodeURIComponent.
        check(seen[0].method).equals('POST');
        check(seen[0].body).equals('a%26b=1%3D2%203');
        // Hop 2: cross-origin redirect + POST->GET stripped sensitive/body headers.
        check(seen[1].url.toString()).equals('https://origin-b.test/final');
        check(seen[1].method).equals('GET');
        final Set<String> hop2Keys = seen[1].headers.keys.map((String k) => k.toLowerCase()).toSet();
        check(hop2Keys.contains('authorization')).isFalse();
        check(hop2Keys.contains('cookie')).isFalse();
        check(hop2Keys.contains('content-type')).isFalse();
        check(hop2Keys.contains('content-length')).isFalse();
        check(seen[1].headers['X-Safe']).equals('keep');
      },
    );
  });

  group('Paperback provider & isolate fixes', () {
    test('fetchCatalog respects pre-cancelled and mid-flight CancellationToken', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('pb_cancel_cat_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final provider = PaperbackSourceProvider(
        client: MockClient((http.Request _) => Completer<http.Response>().future),
        cache: ArtifactCache(tmp),
        trust: (Uri _, String _) async => null,
      );

      final pre = CancellationSource()..cancel('stopped');
      final SourceOutcome<PaperbackCatalog> r1 = await provider.fetchCatalog(
        Uri.parse('https://repo.example.test/'),
        cancel: pre.token,
      );
      check(r1.failureOrNull).isA<CancelledFailure>();

      final mid = CancellationSource();
      final Future<SourceOutcome<PaperbackCatalog>> pending = provider.fetchCatalog(
        Uri.parse('https://repo.example.test/'),
        cancel: mid.token,
      );
      mid.cancel('aborted mid-flight');
      check((await pending).failureOrNull).isA<CancelledFailure>();
    });

    test('cancelling a queued op does not interrupt the currently running op in PaperbackIsolateHost', () async {
      final gate = Completer<void>();
      var requestCount = 0;
      final client = MockClient((http.Request req) async {
        requestCount++;
        if (req.url.queryParameters['q'] == 'first') {
          await gate.future;
          return http.Response('first-ok', 200);
        }
        return http.Response('second-should-not-run', 200);
      });

      final Uint8List bytes = bundle08('''
        exports.TestInfo = { name: 'QueueTest', version: '1.0.0', language: 'en', contentRating: 'EVERYONE' };
        exports.Test = class {
          constructor() { this.requestManager = App.createRequestManager({ requestsPerSecond: 100 }); }
          async getMangaDetails(id) { return App.createSourceManga({ id, mangaInfo: App.createMangaInfo({ titles: [id], image: '', desc: '', status: 'Ongoing' }) }); }
          async getChapters(id) { return []; }
          async getSearchResults(query, metadata) {
            const res = await this.requestManager.schedule(App.createRequest({
              url: 'https://queue.example.test/search?q=' + encodeURIComponent(query.title || ''),
              method: 'GET',
            }), 0);
            return App.createPagedResults({ results: [App.createPartialSourceManga({ mangaId: res.data, title: res.data, image: '' })] });
          }
        };
      ''');
      final PaperbackIsolateHost host = await PaperbackIsolateHost.spawn(
        limits: PaperbackRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 5)),
        http: PaperbackHttp(client),
      );
      addTearDown(host.close);

      final binding = ArtifactBinding(sha256: bundleDigest(bytes), kind: 'paperback-0.8', version: '1.0.0');
      final SourceOutcome<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})> loaded = await host.load(
        bytes: bytes,
        binding: binding,
        settings: SettingsSnapshot(),
        apiFamily: PaperbackApiFamily.v08.wire,
      );
      final String sourceId = loaded.valueOrNull!.sources.single.sourceId;

      final Future<SourceOutcome<PaperbackSearchPage>> op1 = host.search(sourceId, 'first', null);
      // Let op1 enter the worker and block on the HTTP gate.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final cancel2 = CancellationSource();
      final Future<SourceOutcome<PaperbackSearchPage>> op2 = host.search(
        sourceId,
        'second',
        null,
        cancel: cancel2.token,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      cancel2.cancel('skip queued op');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      gate.complete();
      final SourceOutcome<PaperbackSearchPage> res1 = await op1;
      final SourceOutcome<PaperbackSearchPage> res2 = await op2;

      check(res1.valueOrNull?.items.single.mangaId).equals('first-ok');
      check(res2.failureOrNull).isA<CancelledFailure>();
      check(requestCount).equals(1);
    });

    test('executeInWebView pauses QuickJS operation deadline in PaperbackIsolateHost', () async {
      final port = FakeBrowserPort(
        pages: (Uri _) => const FakeWebPage(),
        hasDisplay: true,
        onEvaluate: (FakeBrowserSession _, String _) async {
          await Future<void>.delayed(const Duration(milliseconds: 450));
          return BrowserCompleted<String>(jsonEncode(<String, Object?>{'ok': 'wv-delayed-ok'}));
        },
      );
      final Uint8List bytes = bundle09('''
        e.WvTest = {
          async getSearchResults(query, metadata) {
            const r = await Application.executeInWebView({
              source: { html: '<html><body>hi</body></html>', baseUrl: 'https://wv.example.test/' },
              inject: 'return "ok";',
            });
            return { items: [{ mangaId: String(r.result), title: String(r.result), imageUrl: '' }] };
          },
          async getMangaDetails(id) { return { mangaId: id, mangaInfo: { primaryTitle: id } }; },
          async getChapters(manga) { return []; },
        };
      ''');
      final Directory tmp = Directory.systemTemp.createTempSync('pb_wv_pause_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final binding = ArtifactBinding(sha256: bundleDigest(bytes), kind: 'paperback-0.9', version: '1.0.0');
      final browser = PaperbackHostBrowser.overPort(
        port,
        identityFor: (String sid) => SourceIdentity(
          ecosystem: 'paperback',
          packageId: 'pkg',
          sourceId: sid,
          artifact: binding,
        ),
        resultTimeout: const Duration(seconds: 5),
      );
      final PaperbackIsolateHost host = await PaperbackIsolateHost.spawn(
        limits: PaperbackRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 250)),
        http: PaperbackHttp(MockClient((http.Request _) async => http.Response('', 404))),
        browser: browser,
      );
      addTearDown(host.close);

      final SourceOutcome<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})> loaded = await host.load(
        bytes: bytes,
        binding: binding,
        settings: SettingsSnapshot(),
        apiFamily: PaperbackApiFamily.v09.wire,
      );
      final String sourceId = loaded.valueOrNull!.sources.single.sourceId;
      final SourceOutcome<PaperbackSearchPage> page = await host.search(sourceId, 'q', null);
      check(page.valueOrNull?.items.single.mangaId).equals('wv-delayed-ok');
    });
  });
}
