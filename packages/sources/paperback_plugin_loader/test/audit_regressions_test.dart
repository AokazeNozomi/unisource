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
import 'support/scripted_browser_port.dart';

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

  group('Pass 1 security regressions', () {
    test('0.8 cookie jar rejects cross-domain Set-Cookie and enforces Secure, Path, and Expires/Max-Age', () async {
      final seenCookies = <String, String?>{};
      final client = MockClient((http.Request req) async {
        seenCookies[req.url.toString()] = req.headers['cookie'] ?? req.headers['Cookie'];
        if (req.url.toString() == 'https://sub.example.test/app/set') {
          return http.Response(
            'ok',
            200,
            headers: const <String, String>{
              'set-cookie':
                  'good=1; Domain=example.test; Path=/app; Max-Age=3600, '
                  'sec=onlyhttps; Path=/app; Secure; Max-Age=3600, '
                  'expired=old; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT, '
                  'zero=gone; Path=/; Max-Age=0, '
                  'cross=evil; Domain=victim.test; Path=/, '
                  'tld=evil2; Domain=.test; Path=/, '
                  'deleteme=initial; Path=/app; Max-Age=3600',
            },
          );
        }
        if (req.url.toString() == 'https://sub.example.test/app/delete') {
          return http.Response(
            'ok',
            200,
            headers: const <String, String>{'set-cookie': 'deleteme=bye; Path=/app; Max-Age=0'},
          );
        }
        return http.Response('ok', 200);
      });

      final HostUnderTest h = await HostUnderTest.load(
        bundle08('''
          exports.TestInfo = { name: 'CookieJarTest', version: '1.0.0', language: 'en', contentRating: 'EVERYONE' };
          exports.Test = class {
            constructor() { this.requestManager = App.createRequestManager({ requestsPerSecond: 100 }); }
            async getMangaDetails(id) { return App.createSourceManga({ id, mangaInfo: App.createMangaInfo({ titles: [id], image: '', desc: '', status: 'Ongoing' }) }); }
            async getChapters(id) { return []; }
            async getSearchResults(query, metadata) {
              const urls = [
                'https://sub.example.test/app/set',
                'https://sub.example.test/app/check1',
                'https://sub.example.test/app/delete',
                'https://sub.example.test/app/check2',
                'http://sub.example.test/app/insecure',
                'https://sub.example.test/app2/wrongpath',
                'https://sub.example.test/other',
                'https://victim.test/app/check',
              ];
              for (const u of urls) {
                await this.requestManager.schedule(App.createRequest({ url: u, method: 'GET' }), 0);
              }
              return App.createPagedResults({ results: [] });
            }
          };
        '''),
        PaperbackApiFamily.v08,
        client: client,
      );
      addTearDown(h.dispose);

      await h.search('q');

      // HTTPS under /app gets good, sec, deleteme (not expired, zero, cross, tld).
      final String check1 = seenCookies['https://sub.example.test/app/check1'] ?? '';
      check(check1.contains('good=1')).isTrue();
      check(check1.contains('sec=onlyhttps')).isTrue();
      check(check1.contains('deleteme=initial')).isTrue();
      check(check1.contains('expired=')).isFalse();
      check(check1.contains('zero=')).isFalse();
      check(check1.contains('cross=')).isFalse();
      check(check1.contains('tld=')).isFalse();

      // After Max-Age=0 deletion, deleteme is gone.
      final String check2 = seenCookies['https://sub.example.test/app/check2'] ?? '';
      check(check2.contains('good=1')).isTrue();
      check(check2.contains('deleteme=')).isFalse();

      // Plain HTTP must NOT receive Secure cookie `sec`, but still gets `good`.
      final String insecure = seenCookies['http://sub.example.test/app/insecure'] ?? '';
      check(insecure.contains('good=1')).isTrue();
      check(insecure.contains('sec=')).isFalse();

      // Non-matching paths (/app2, /other) must NOT receive Path=/app cookies.
      check(seenCookies['https://sub.example.test/app2/wrongpath']).isNull();
      check(seenCookies['https://sub.example.test/other']).isNull();

      // Cross-domain host must NOT receive poisoned cookie.
      check(seenCookies['https://victim.test/app/check']).isNull();
    });

    test(
      'PaperbackHttp clamps timeoutMs to defaultTimeout and cancels in-flight requests via CancellationToken',
      () async {
        var streamCancelled = false;
        final client = MockClient.streaming((http.BaseRequest req, http.ByteStream _) async {
          final controller = StreamController<List<int>>(onCancel: () => streamCancelled = true);
          return http.StreamedResponse(controller.stream, 200);
        });
        final net = PaperbackHttp(client, defaultTimeout: const Duration(seconds: 10));

        check(net.resolveTimeout(999999999)).equals(const Duration(seconds: 10));
        check(net.resolveTimeout(double.infinity)).equals(const Duration(seconds: 10));
        check(net.resolveTimeout(double.nan)).equals(const Duration(seconds: 10));
        check(net.resolveTimeout(-50)).equals(const Duration(seconds: 10));
        check(net.resolveTimeout(1e100)).equals(const Duration(seconds: 10));
        check(net.resolveTimeout(2500)).equals(const Duration(milliseconds: 2500));

        final cancel = CancellationSource();
        final Future<Map<String, Object?>> pending = net.exchange(
          const <String, Object?>{'url': 'https://example.test/stream', 'method': 'GET'},
          maxBodyBytes: 1024,
          cancel: cancel.token,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        cancel.cancel('stop stream');
        await check(pending).throws<HostCallError>();
        check(streamCancelled).isTrue();
      },
    );

    test('cancelling an operation parked on Application.sleep cancels __pbHost.wake timer promptly', () async {
      final Uint8List bytes = bundle09('''
        e.SleepTest = {
          async getSearchResults(query, metadata) {
            await Application.sleep(60);
            return { items: [] };
          },
          async getMangaDetails(id) { return { mangaId: id, mangaInfo: { primaryTitle: id } }; },
          async getChapters(manga) { return []; },
        };
      ''');
      final PaperbackIsolateHost host = await PaperbackIsolateHost.spawn(
        limits: PaperbackRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 30)),
        http: PaperbackHttp(MockClient((http.Request _) async => http.Response('', 200))),
      );
      addTearDown(host.close);

      final binding = ArtifactBinding(sha256: bundleDigest(bytes), kind: 'paperback-0.9', version: '1.0.0');
      final SourceOutcome<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})> loaded = await host.load(
        bytes: bytes,
        binding: binding,
        settings: SettingsSnapshot(),
        apiFamily: PaperbackApiFamily.v09.wire,
      );
      final String sourceId = loaded.valueOrNull!.sources.single.sourceId;

      final cancel = CancellationSource();
      final sw = Stopwatch()..start();
      final Future<SourceOutcome<PaperbackSearchPage>> pending = host.search(sourceId, 'q', null, cancel: cancel.token);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancel.cancel('user aborted sleep');
      final SourceOutcome<PaperbackSearchPage> res = await pending;
      sw.stop();

      check(res.failureOrNull).isA<CancelledFailure>();
      check(sw.elapsedMilliseconds).isLessThan(2000);
    });

    test('PaperbackSourceProvider enforces http/https scheme on fetchCatalog and downloadBundle', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('pb_scheme_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final provider = PaperbackSourceProvider(
        client: MockClient((http.Request _) async => http.Response('{}', 200)),
        cache: ArtifactCache(tmp),
        trust: (Uri _, String _) async => null,
      );
      final SourceOutcome<PaperbackCatalog> cat = await provider.fetchCatalog(Uri.parse('file:///etc/passwd'));
      check(cat.failureOrNull).isNotNull();

      final badEntry = PaperbackCatalogEntry(
        repository: Uri.parse('https://repo.example.test/'),
        sourceId: 's1',
        name: 'Bad',
        version: '1.0.0',
        family: PaperbackApiFamily.v08,
        bundleUrl: Uri.parse('file:///etc/passwd'),
        contentRating: ContentRatingLevel.safe,
      );
      final SourceOutcome<Uint8List> dl = await provider.downloadBundle(badEntry);
      check(dl.failureOrNull).isNotNull();
    });
  });

  group('Pass 2 security regressions', () {
    test('0.8 Cloudflare clearance preserves Secure/HttpOnly/Expires and rejects cross-domain cookies', () async {
      // Also verify Dart-side WebViewExecution / CloudflareBypass preserve secure & httpOnly.
      final bypassParsed = CloudflareBypass.fromJs(<String, Object?>{
        'url': 'https://cf.example.test',
        'cookies': <Object?>[
          <String, Object?>{
            'name': 'sid',
            'value': 'v1',
            'domain': 'cf.example.test',
            'path': '/',
            'secure': true,
            'httpOnly': true,
            'expires': '2030-01-01T00:00:00.000Z',
          },
        ],
      });
      check(bypassParsed.cookies.single.secure).isTrue();
      check(bypassParsed.cookies.single.httpOnly).isTrue();
      check(bypassParsed.cookies.single.expires).isNotNull();

      final seenCookies = <String, String?>{};
      final client = MockClient((http.Request req) async {
        final String cookie = req.headers['cookie'] ?? req.headers['Cookie'] ?? '';
        seenCookies['${req.url}'] = cookie;
        if (req.url.toString() == 'https://cf.example.test/start' && !cookie.contains('cf_sec=secret')) {
          return http.Response(
            '<title>Just a moment...</title>',
            403,
            headers: const <String, String>{'cf-mitigated': 'challenge'},
          );
        }
        return http.Response('ok', 200);
      });

      final port = ScriptedBrowserPort(
        probe: (ScriptedPage page) => <String, Object?>{
          'challenged': page.state['solved'] != true,
          'userAgent': 'ClearanceBrowser/1.0',
        },
        onShow: (ScriptedPage page) {
          page.state['solved'] = true;
          page.cookies['cf_sec'] = BrowserCookie(
            name: 'cf_sec',
            value: 'secret',
            domain: 'cf.example.test',
            path: '/',
            secure: true,
            httpOnly: true,
            expires: DateTime.now().toUtc().add(const Duration(hours: 1)),
          );
          page.cookies['cf_expired'] = BrowserCookie(
            name: 'cf_expired',
            value: 'stale',
            domain: 'cf.example.test',
            path: '/',
            expires: DateTime.now().toUtc().subtract(const Duration(hours: 1)),
          );
          page.cookies['cf_cross'] = const BrowserCookie(
            name: 'cf_cross',
            value: 'evil',
            domain: 'victim.test',
            path: '/',
          );
          return const BrowserCompleted<void>(null);
        },
      );

      final HostUnderTest h = await HostUnderTest.load(
        bundle08('''
          exports.TestInfo = { name: 'CfCookieTest', version: '1.0.0', language: 'en', contentRating: 'EVERYONE', intents: 17 };
          exports.Test = class {
            constructor() {
              this.requestManager = App.createRequestManager({
                requestsPerSecond: 100,
                interceptor: {
                  interceptRequest: async (r) => r,
                  interceptResponse: async (res) => {
                    if (res.status === 403 && /just a moment/i.test(res.data)) {
                      throw new Error('CLOUDFLARE BYPASS ERROR');
                    }
                    return res;
                  },
                },
              });
            }
            async getCloudflareBypassRequestAsync() {
              return App.createRequest({ url: 'https://cf.example.test', method: 'GET' });
            }
            async getMangaDetails(id) { return App.createSourceManga({ id, mangaInfo: App.createMangaInfo({ titles: [id], image: '', desc: '', status: 'Ongoing' }) }); }
            async getChapters(id) { return []; }
            async getSearchResults(query, metadata) {
              await this.requestManager.schedule(App.createRequest({ url: 'https://cf.example.test/start', method: 'GET' }), 0);
              await this.requestManager.schedule(App.createRequest({ url: 'http://cf.example.test/insecure', method: 'GET' }), 0);
              await this.requestManager.schedule(App.createRequest({ url: 'https://victim.test/check', method: 'GET' }), 0);
              return App.createPagedResults({ results: [] });
            }
          };
        '''),
        PaperbackApiFamily.v08,
        client: client,
        port: port,
        interactionTimeout: const Duration(seconds: 5),
      );
      addTearDown(h.dispose);

      await h.search('q');

      // HTTPS gets cf_sec, never cf_expired.
      final String httpsCookies = seenCookies['https://cf.example.test/start'] ?? '';
      check(httpsCookies.contains('cf_sec=secret')).isTrue();
      check(httpsCookies.contains('cf_expired=')).isFalse();

      // Plain HTTP must NOT receive the Secure clearance cookie.
      final String httpCookies = seenCookies['http://cf.example.test/insecure'] ?? '';
      check(httpCookies.contains('cf_sec=')).isFalse();
      check(httpCookies.contains('cf_expired=')).isFalse();

      // Unrelated domain must NOT receive poisoned cross-domain clearance cookie.
      final String victimCookies = seenCookies['https://victim.test/check'] ?? '';
      check(victimCookies.contains('cf_cross=')).isFalse();
    });

    test('looping executeInWebView in PaperbackIsolateHost hits per-operation browser cap', () async {
      var wvCalls = 0;
      final port = FakeBrowserPort(
        pages: (Uri _) => const FakeWebPage(),
        hasDisplay: true,
        onEvaluate: (FakeBrowserSession _, String _) async {
          wvCalls++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return BrowserCompleted<String>(jsonEncode(<String, Object?>{'ok': 'call-$wvCalls'}));
        },
      );
      final Uint8List bytes = bundle09('''
        e.WvLoopTest = {
          async getSearchResults(query, metadata) {
            let last = '';
            for (let i = 0; i < 20; i++) {
              const r = await Application.executeInWebView({
                source: { html: '<html><body>hi</body></html>', baseUrl: 'https://wv.example.test/' },
                inject: 'return "ok";',
              });
              last = String(r.result);
            }
            return { items: [{ mangaId: last, title: last, imageUrl: '' }] };
          },
          async getMangaDetails(id) { return { mangaId: id, mangaInfo: { primaryTitle: id } }; },
          async getChapters(manga) { return []; },
        };
      ''');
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
        limits: PaperbackRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 2)),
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
      final SourceOutcome<PaperbackSearchPage> res = await host.search(sourceId, 'q', null);

      check(res.failureOrNull)
          .isNotNull()
          .has((SourceFailure f) => f.message, 'message')
          .contains('Exceeded maximum browser calls per operation');
      check(wvCalls).equals(PaperbackIsolateHost.defaultMaxBrowserCallsPerOperation);
    });
  });
}
