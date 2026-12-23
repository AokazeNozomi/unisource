@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/mangayomi_dart_isolate.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/dood_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/mp4upload_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/quark_uc_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/sibnet_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/streamwish_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/vidbom_extractor.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_isolate.dart';
import 'package:mangayomi_plugin_loader/testing.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_runner/unisource_runner.dart';
import 'package:unisource_test/unisource_test.dart';

final class _TestReplayMiss implements ReplayMissException {
  const _TestReplayMiss(this.requestKey);

  @override
  final String requestKey;

  @override
  String toString() => 'ReplayMissException($requestKey)';
}

Uint8List _buildSpoofedZipBomb({required int actualBytes}) {
  final archive = Archive();
  final payload = Uint8List(actualBytes)..fillRange(0, actualBytes, 0x41);
  archive.addFile(ArchiveFile('OEBPS/big.xhtml', payload.length, payload));
  final encoded = Uint8List.fromList(ZipEncoder().encode(archive));
  // Spoof uncompressed size fields (local file header offset 22..25 and central directory) to 1 byte.
  final patched = Uint8List.fromList(encoded);
  final bd = ByteData.sublistView(patched);
  for (var i = 0; i + 30 <= patched.length; i++) {
    // Local file header signature PK\x03\x04
    if (patched[i] == 0x50 && patched[i + 1] == 0x4b && patched[i + 2] == 0x03 && patched[i + 3] == 0x04) {
      bd.setUint32(i + 22, 1, Endian.little);
    }
    // Central directory header signature PK\x01\x02
    if (i + 46 <= patched.length &&
        patched[i] == 0x50 &&
        patched[i + 1] == 0x4b &&
        patched[i + 2] == 0x01 &&
        patched[i + 3] == 0x02) {
      bd.setUint32(i + 24, 1, Endian.little);
    }
  }
  return patched;
}

void main() {
  group('MangayomiHttp redirect and cookie security', () {
    test('strips Authorization/Cookie on cross-origin redirects and Content-Type/Length on POST->GET', () async {
      final seen = <http.Request>[];
      final client = MockClient((http.Request req) async {
        seen.add(req);
        if (req.url.toString() == 'https://origin-a.test/post') {
          return http.Response(
            '',
            302,
            headers: const <String, String>{'location': 'https://origin-b.test/dest'},
          );
        }
        return http.Response('ok', 200);
      });
      final net = MangayomiHttp(client);
      await net.exchange(
        method: 'POST',
        url: 'https://origin-a.test/post',
        headers: const <String, String>{
          'Authorization': 'Bearer top-secret',
          'Cookie': 'session=secret',
          'Content-Type': 'application/json',
          'Content-Length': '12',
          'X-Keep': 'yes',
        },
        body: '{"hello":1}',
      );
      check(seen.length).equals(2);
      check(seen[1].method).equals('GET');
      final Set<String> keys = seen[1].headers.keys.map((String k) => k.toLowerCase()).toSet();
      check(keys.contains('authorization')).isFalse();
      check(keys.contains('cookie')).isFalse();
      check(keys.contains('content-type')).isFalse();
      check(keys.contains('content-length')).isFalse();
      check(seen[1].headers['X-Keep']).equals('yes');
    });

    test('enforces Expires/Max-Age and rejects cross-site Domain attributes on Set-Cookie', () async {
      final seenCookies = <String, String?>{};
      final client = MockClient((http.Request req) async {
        seenCookies[req.url.toString()] = req.headers['Cookie'] ?? req.headers['cookie'];
        if (req.url.path == '/set') {
          return http.Response(
            'ok',
            200,
            headers: const <String, String>{
              'set-cookie':
                  'good=1; Domain=example.test; Path=/; Max-Age=3600, '
                  'expired=old; Path=/; Max-Age=0, '
                  'past=old2; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT, '
                  'evil=bad; Domain=other.test; Path=/, '
                  'tld=bad2; Domain=test; Path=/',
            },
          );
        }
        return http.Response('ok', 200);
      });

      final net = MangayomiHttp(client);
      await net.exchange(method: 'GET', url: 'https://sub.example.test/set');
      await net.exchange(method: 'GET', url: 'https://sub.example.test/check');
      await net.exchange(method: 'GET', url: 'https://other.test/check');

      check(seenCookies['https://sub.example.test/check']).equals('good=1');
      check(seenCookies['https://other.test/check']).isNull();
    });
  });

  group('MDocument :not() and :has() pseudo-selectors', () {
    test(':not() excludes all matching siblings and :has() matches only ancestors with matching descendants', () {
      final doc = MDocument.parse('''
        <div id="root">
          <div class="ads">Ad 1</div>
          <div class="ads">Ad 2</div>
          <div class="item"><span>Keep 1</span></div>
          <div class="item"><p>No span</p></div>
          <span class="standalone">Alone</span>
        </div>
      ''');

      final List<String> notAds = doc.select('#root > div:not(.ads)').map((MElement e) => e.text.trim()).toList();
      check(notAds).deepEquals(<String>['Keep 1', 'No span']);

      final List<String> hasSpan = doc.select('#root > :has(span)').map((MElement e) => e.text.trim()).toList();
      check(hasSpan).deepEquals(<String>['Keep 1']);
    });
  });

  group('MangayomiDateParser fixes', () {
    test('tries explicit dateFormat before relative heuristics and requires adjacent number+unit', () {
      final now = DateTime.utc(2026, 6, 15, 12);
      // Explicit format should win over any incidental letters.
      final List<String> explicit = MangayomiDateParser.parseDates(
        <Object?>['12 May 2024'],
        'dd MMM yyyy',
        'en_US',
        now: now,
      );
      check(int.parse(explicit.single)).equals(DateTime.utc(2024, 5, 12).millisecondsSinceEpoch);

      // Non-adjacent number and short unit ("Chapter 5 - s") must not parse as 5 seconds ago.
      final List<String> nonRelative = MangayomiDateParser.parseDates(
        <Object?>['Chapter 5 - s'],
        '',
        'en_US',
        now: now,
      );
      check(int.parse(nonRelative.single)).equals(now.millisecondsSinceEpoch);

      // Adjacent number and unit ("2 hours ago", "5s ago") still parse as relative.
      final List<String> relative = MangayomiDateParser.parseDates(
        <Object?>['2 hours ago', '5s ago'],
        'yyyy-MM-dd',
        'en_US',
        now: now,
      );
      check(int.parse(relative[0])).equals(now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch);
      check(int.parse(relative[1])).equals(now.subtract(const Duration(seconds: 5)).millisecondsSinceEpoch);
    });
  });

  group('MangayomiEpubParser zip bomb check', () {
    test('enforces actual decompressed byte count even when ZIP header file.size is spoofed', () {
      final Uint8List bomb = _buildSpoofedZipBomb(actualBytes: 2048);
      check(() => MangayomiEpubParser.parseBytes(bomb, maxUncompressedBytes: 512)).throws<FormatException>();
    });
  });

  group('Extractors propagate control-flow errors', () {
    test('rethrows [capture-miss], [interaction-required], and cancellation instead of returning empty', () async {
      final cfClient = MockClient(
        (http.Request _) async => http.Response(
          '<title>Just a moment...</title>',
          403,
          headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
        ),
      );
      final cfCtx = MangayomiExtractorContext(httpClient: MangayomiHttp(cfClient));
      await check(extractDood(cfCtx, 'https://dood.example.test/e/1', null)).throws<HostCallError>();

      final missClient = MockClient((http.Request _) async => throw const _TestReplayMiss('GET https://x.test/1'));
      final missCtx = MangayomiExtractorContext(httpClient: MangayomiHttp(missClient));
      await check(extractSibnet(missCtx, 'https://x.test/1', 'HD')).throws<HostCallError>();

      final cancelled = CancellationSource()..cancel('user cancelled');
      final cancelCtx = MangayomiExtractorContext(
        httpClient: MangayomiHttp(MockClient((http.Request _) async => http.Response('', 200))),
        cancel: cancelled.token,
      );
      await check(
        QuarkUcExtractors.extractQuarkFiles(cancelCtx, <String>['https://pan.quark.cn/s/abc123'], 'k=v'),
      ).throws<HostCallError>();
    });
  });

  group('Mangayomi provider & isolate runtime fixes', () {
    test('fetchCatalog respects CancellationToken', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_cancel_cat_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) => Completer<http.Response>().future),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
      );
      final mid = CancellationSource();
      final Future<SourceOutcome<MangayomiCatalog>> pending = provider.fetchCatalog(
        Uri.parse('https://repo.example.test/'),
        cancel: mid.token,
      );
      mid.cancel();
      check((await pending).failureOrNull).isA<CancelledFailure>();
    });

    test(
      'MangayomiJsIsolateHost enforces deadline on slow ordinary HTTP calls and isolates queued cancellation',
      () async {
        final Directory tmp = Directory.systemTemp.createTempSync('my_js_audit_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        final gate1 = Completer<void>();
        var call2Ran = false;
        final client = MockClient((http.Request req) async {
          if (req.url.path == '/slow') {
            await Future<void>.delayed(const Duration(milliseconds: 500));
            return http.Response('too-late', 200);
          }
          if (req.url.path == '/op1') {
            await gate1.future;
            return http.Response('op1-ok', 200);
          }
          if (req.url.path == '/op2') {
            call2Ran = true;
            return http.Response('op2-should-skip', 200);
          }
          return http.Response('not-found', 404);
        });

        const jsSource = '''
class DefaultExtension extends MProvider {
  async getPopular(page) {
    const res = await new Client().get(this.source.baseUrl + '/slow');
    return { list: [{ name: res.body, link: '/1' }], hasNextPage: false };
  }
  async search(query, page, filters) {
    const res = await new Client().get(this.source.baseUrl + '/' + query);
    return { list: [{ name: res.body, link: '/1' }], hasNextPage: false };
  }
}
''';
        final Uri repo = Uri.parse('https://ext.example.test/');
        final entry = MangayomiCatalogEntry(
          repository: repo,
          sourceId: '901',
          numericId: 901,
          name: 'AuditJs',
          version: '1.0.0',
          sourceCodeUrl: repo.resolve('audit.js'),
          language: MangayomiSourceLanguage.javascript,
          itemType: MangayomiItemType.manga,
          contentRating: ContentRatingLevel.safe,
          baseUrl: 'https://site.example.test',
          lang: 'en',
        );

        final provider = MangayomiSourceProvider(
          client: client,
          siteClient: client,
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 200)),
        );
        final MangayomiAdmittedArtifact admitted = (await provider.admit(
          entry,
          Uint8List.fromList(utf8.encode(jsSource)),
        )).valueOrNull!;
        final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(pkg.close);
        final session = pkg.sessions.single as MangayomiSourceSession;

        // Ordinary slow HTTP call must hit operationDeadline (no longer paused).
        final SourceOutcome<SearchPage> slow = await session.browse(const BrowseRequest(mode: BrowseMode.popular));
        check(slow.failureOrNull).isA<TimeoutFailure>();

        // Open a second package with a longer deadline to test queued cancellation isolation.
        final provider2 = MangayomiSourceProvider(
          client: client,
          siteClient: client,
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 5)),
        );
        final SourcePackage pkg2 = (await provider2.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(pkg2.close);
        final session2 = pkg2.sessions.single as MangayomiSourceSession;

        final Future<SourceOutcome<SearchPage>> op1 = session2.search(const SearchRequest(query: 'op1'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        final cancel2 = CancellationSource();
        final Future<SourceOutcome<SearchPage>> op2 = session2.search(
          const SearchRequest(query: 'op2'),
          cancel: cancel2.token,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        cancel2.cancel('drop queued op2');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        gate1.complete();
        check((await op1).valueOrNull?.hits.single.title).equals('op1-ok');
        check((await op2).failureOrNull).isA<CancelledFailure>();
        check(call2Ran).isFalse();
      },
    );

    test(
      'MangayomiDartIsolateHost pauses deadline during WebView and cancels single op without killing isolate',
      () async {
        final Directory tmp = Directory.systemTemp.createTempSync('my_dart_audit_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        final op1Gate = Completer<void>();
        final client = MockClient((http.Request req) async {
          if (req.url.path == '/block') {
            await op1Gate.future;
            return http.Response('unblocked', 200);
          }
          return http.Response('alive-ok', 200);
        });

        final browserPort = FakeBrowserPort(
          pages: (Uri _) => const FakeWebPage(),
          hasDisplay: true,
          onEvaluate: (FakeBrowserSession _, String _) async {
            await Future<void>.delayed(const Duration(milliseconds: 1100));
            return BrowserCompleted<String>(jsonEncode('wv-dart-paused'));
          },
        );

        const dartSource = r'''
import 'package:mangayomi/bridge_lib.dart';

class AuditDartProvider extends MProvider {
  AuditDartProvider({required this.source});
  MSource source;
  final Client client = Client(source);

  @override
  Future<MPages> getPopular(int page) async {
    final wv = await evaluateJavascriptViaWebview('${source.baseUrl}/wv', {}, ['1'], 5);
    final m = MManga();
    m.name = wv;
    m.link = '/1';
    return MPages([m], false);
  }

  @override
  Future<MPages> search(String query, int page, FilterList filterList) async {
    final res = await client.get(Uri.parse('${source.baseUrl}/$query'));
    final m = MManga();
    m.name = res.body;
    m.link = '/$query';
    return MPages([m], false);
  }
}

AuditDartProvider main(MSource source) => AuditDartProvider(source: source);
''';

        final Uri repo = Uri.parse('https://ext.example.test/');
        final entry = MangayomiCatalogEntry(
          repository: repo,
          sourceId: '902',
          numericId: 902,
          name: 'AuditDart',
          version: '1.0.0',
          sourceCodeUrl: repo.resolve('audit.dart'),
          language: MangayomiSourceLanguage.dart,
          itemType: MangayomiItemType.manga,
          contentRating: ContentRatingLevel.safe,
          baseUrl: 'https://dartsite.example.test',
          lang: 'en',
        );

        final provider = MangayomiSourceProvider(
          client: client,
          siteClient: client,
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          browserPort: browserPort,
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 800)),
        );
        final MangayomiAdmittedArtifact admitted = (await provider.admit(
          entry,
          Uint8List.fromList(utf8.encode(dartSource)),
        )).valueOrNull!;
        final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(pkg.close);
        final session = pkg.sessions.single as MangayomiSourceSession;

        // WebView pauses the 250ms deadline while awaiting 450ms browser eval.
        final SearchPage wvRes = (await session.browse(const BrowseRequest(mode: BrowseMode.popular))).valueOrNull!;
        check(wvRes.hits.single.title).equals('wv-dart-paused');

        // Cancelling an op does not kill the Dart isolate; subsequent op succeeds.
        final cancel1 = CancellationSource();
        final Future<SourceOutcome<SearchPage>> pending = session.search(
          const SearchRequest(query: 'block'),
          cancel: cancel1.token,
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        cancel1.cancel('cancel op1');
        check((await pending).failureOrNull).isA<CancelledFailure>();

        // Isolate is still alive for the next op.
        final SearchPage afterCancel = (await session.search(const SearchRequest(query: 'alive'))).valueOrNull!;
        check(afterCancel.hits.single.title).equals('alive-ok');
        op1Gate.complete();
      },
    );
  });

  group('Pass 1 security regressions', () {
    test('MangayomiEpubParser rejects Unix symlink (0xa000), excessive entry count, and path traversal', () {
      // Craft a ZIP containing a Unix symlink entry (versionMadeBy = 3<<8, externalAttrs = 0xA1FF<<16).
      final symlinkArchive = Archive();
      final payload = Uint8List(4096)..fillRange(0, 4096, 0x41);
      symlinkArchive.addFile(ArchiveFile('OEBPS/link', payload.length, payload));
      final encoded = Uint8List.fromList(ZipEncoder().encode(symlinkArchive));
      final patched = Uint8List.fromList(encoded);
      final bd = ByteData.sublistView(patched);
      for (var i = 0; i + 46 <= patched.length; i++) {
        if (patched[i] == 0x50 && patched[i + 1] == 0x4b && patched[i + 2] == 0x01 && patched[i + 3] == 0x02) {
          bd
            ..setUint16(i + 4, (3 << 8) | 20, Endian.little)
            ..setUint32(i + 38, 0xA1FF << 16, Endian.little);
        }
      }
      check(() => MangayomiEpubParser.parseBytes(patched)).throws<FormatException>();

      // Excessive entry count.
      final many = Archive();
      for (var i = 0; i < 20; i++) {
        many.addFile(ArchiveFile('OEBPS/ch$i.xhtml', 1, <int>[0x41]));
      }
      final manyBytes = Uint8List.fromList(ZipEncoder().encode(many));
      check(() => MangayomiEpubParser.parseBytes(manyBytes, maxEntries: 10)).throws<FormatException>();

      // Path traversal / absolute / backslash entry names.
      for (final badName in const <String>['../escape.xhtml', '/etc/passwd', r'OEBPS\evil.xhtml']) {
        final bad = Archive()..addFile(ArchiveFile(badName, 1, <int>[0x41]));
        check(() => MangayomiEpubParser.parseBytes(Uint8List.fromList(ZipEncoder().encode(bad))))
            .throws<FormatException>();
      }
    });

    test(
      'MangayomiHttp strips Authorization and Cookie before calling Cloudflare solver after cross-origin redirect',
      () async {
        Map<String, String>? solverHeaders;
        String? solverUrl;
        var cfAttempts = 0;
        final client = MockClient((http.Request req) async {
          if (req.url.toString() == 'https://origin-a.test/start') {
            return http.Response(
              '',
              302,
              headers: const <String, String>{'location': 'https://origin-b.test/cf'},
            );
          }
          if (req.url.toString() == 'https://origin-b.test/cf') {
            cfAttempts++;
            if (cfAttempts == 1) {
              return http.Response(
                '<title>Just a moment...</title>',
                403,
                headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
              );
            }
            return http.Response('cleared', 200);
          }
          return http.Response('unexpected', 500);
        });

        final net = MangayomiHttp(
          client,
          cloudflareSolver:
              (
                String url,
                Map<String, String> headers,
                List<BrowserCookie> cookies,
                CancellationToken cancel,
              ) async {
                solverUrl = url;
                solverHeaders = Map<String, String>.of(headers);
                return const CloudflareSolveResult(
                  cookies: <BrowserCookie>[BrowserCookie(name: 'cf_clearance', value: 'ok', domain: 'origin-b.test')],
                );
              },
        );

        final Map<String, Object?> res = await net.exchange(
          method: 'GET',
          url: 'https://origin-a.test/start',
          headers: const <String, String>{
            'Authorization': 'Bearer top-secret',
            'Cookie': 'session=secret',
            'X-Keep': 'yes',
          },
        );
        check(res['statusCode']).equals(200);
        check(solverUrl).equals('https://origin-b.test/cf');
        check(solverHeaders).isNotNull();
        final Set<String> lowerKeys = solverHeaders!.keys.map((String k) => k.toLowerCase()).toSet();
        check(lowerKeys.contains('authorization')).isFalse();
        check(lowerKeys.contains('cookie')).isFalse();
        check(solverHeaders!['X-Keep']).equals('yes');
      },
    );

    test('MangayomiHttp clamps maxRedirects to 0..20 and validates finiteness', () async {
      var hops = 0;
      final client = MockClient((http.Request req) async {
        hops++;
        return http.Response('', 302, headers: <String, String>{'location': 'https://loop.test/hop/$hops'});
      });
      final net = MangayomiHttp(client);
      await net.exchange(
        method: 'GET',
        url: 'https://loop.test/start',
        reqCopyWith: const <String, Object?>{'maxRedirects': 10000},
      );
      // Initial request + 20 capped redirects = 21 total requests.
      check(hops).equals(21);

      hops = 0;
      await net.exchange(
        method: 'GET',
        url: 'https://loop.test/start',
        reqCopyWith: const <String, Object?>{'maxRedirects': double.nan},
      );
      // NaN falls back to default 5 redirects -> 6 total requests.
      check(hops).equals(6);

      hops = 0;
      await net.exchange(
        method: 'GET',
        url: 'https://loop.test/start',
        reqCopyWith: const <String, Object?>{'maxRedirects': -5},
      );
      // Negative clamps to 0 redirects -> 1 total request.
      check(hops).equals(1);
    });

    test('evaluateJavascriptViaWebview clamps huge, NaN, and negative timeouts', () {
      check(clampWebViewTimeoutSeconds(double.nan)).equals(30);
      check(clampWebViewTimeoutSeconds(double.infinity)).equals(60);
      check(clampWebViewTimeoutSeconds(double.negativeInfinity)).equals(1);
      check(clampWebViewTimeoutSeconds(-10)).equals(1);
      check(clampWebViewTimeoutSeconds(0)).equals(1);
      check(clampWebViewTimeoutSeconds(999999)).equals(60);
      check(clampWebViewTimeoutSeconds(1e100)).equals(60);
      check(clampWebViewTimeoutSeconds(15)).equals(15);

      check(
        clampWebViewTimeout(const Duration(seconds: 999), interactionTimeout: const Duration(seconds: 10)),
      ).equals(const Duration(seconds: 10));
      check(clampWebViewTimeout(const Duration(seconds: -5))).equals(const Duration(seconds: 1));
    });

    test('host regExp & :matches reject catastrophic ReDoS patterns and JS regExp respects QuickJS deadline', () async {
      // Host Dart regExp rejects catastrophic nested quantifiers immediately.
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'(a+)+$')).isTrue();
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'(a|aa)+$')).isTrue();
      check(MangayomiTextHelpers.regExp(r'(a+)+$', '${'a' * 40}!', '', 1, 0)).equals('');
      // Normal regex still works.
      check(MangayomiTextHelpers.regExp(r'ch-(\d+)', 'ch-42', '', 1, 1)).equals('42');
      check(MangayomiTextHelpers.regExp(r'\s+', 'a   b', '-', 0, 0)).equals('a-b');

      // :matches and :matchesOwn reject catastrophic patterns without hanging.
      final doc = MDocument.parse('<div>${'a' * 40}!</div>');
      check(doc.select('div:matches(.*.*!)')).isEmpty();
      check(doc.select('div:matchesOwn(.*.*!)')).isEmpty();
      check(doc.select('div:matches(a+!)')).length.equals(1);

      // JS regExp executes inside QuickJS so catastrophic backtracking hits operationDeadline cleanly.
      final Directory tmp = Directory.systemTemp.createTempSync('my_js_redos_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      const redosSource = r'''
class DefaultExtension extends MProvider {
  async getPopular(page) {
    const out = regExp('(a+)+$', 'a'.repeat(35) + '!', '', 1, 0);
    return { list: [{ name: out, link: '/1' }], hasNextPage: false };
  }
}
''';
      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '909',
        numericId: 909,
        name: 'RedosJs',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('redos.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://site.example.test',
        lang: 'en',
      );
      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 200)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 200)),
      );
      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(redosSource)),
      )).valueOrNull!;
      final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
      addTearDown(pkg.close);
      final session = pkg.sessions.single as MangayomiSourceSession;

      final SourceOutcome<SearchPage> outcome = await session.browse(const BrowseRequest(mode: BrowseMode.popular));
      check(outcome.failureOrNull).isA<TimeoutFailure>();
    });

    test('MangayomiSourceProvider enforces http/https scheme on fetchCatalog and downloadSource', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_scheme_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('[]', 200)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
      );
      final SourceOutcome<MangayomiCatalog> cat = await provider.fetchCatalog(Uri.parse('file:///etc/passwd'));
      check(cat.failureOrNull).isNotNull();

      final badEntry = MangayomiCatalogEntry(
        repository: Uri.parse('https://ext.example.test/'),
        sourceId: '1',
        numericId: 1,
        name: 'Bad',
        version: '1.0.0',
        sourceCodeUrl: Uri.parse('file:///etc/passwd'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://site.example.test',
        lang: 'en',
      );
      final SourceOutcome<Uint8List> dl = await provider.downloadSource(badEntry);
      check(dl.failureOrNull).isNotNull();
    });
  });

  group('Pass 2 security regressions', () {
    int findEocdOffset(Uint8List bytes) {
      final bd = ByteData.sublistView(bytes);
      for (int i = bytes.length - 22; i >= 0; i--) {
        if (bd.getUint32(i, Endian.little) == 0x06054b50) {
          final int commentLen = bd.getUint16(i + 20, Endian.little);
          if (i + 22 + commentLen == bytes.length) return i;
        }
      }
      throw StateError('EOCD not found');
    }

    test(
      'MangayomiEpubParser closes ZIP parser differentials (totalEntries=0 symlink, Zip64 locator, data descriptor)',
      () {
        // 1. totalEntries = 0 with cdSize > 0 containing a Unix symlink (0xA000).
        final symlinkArchive = Archive();
        final payload = Uint8List(512)..fillRange(0, 512, 0x41);
        symlinkArchive.addFile(ArchiveFile('OEBPS/link', payload.length, payload));
        final symlinkBytes = Uint8List.fromList(ZipEncoder().encode(symlinkArchive));
        final bd1 = ByteData.sublistView(symlinkBytes);
        for (var i = 0; i + 46 <= symlinkBytes.length; i++) {
          if (bd1.getUint32(i, Endian.little) == 0x02014b50) {
            bd1
              ..setUint16(i + 4, (3 << 8) | 20, Endian.little)
              ..setUint32(i + 38, 0xA1FF << 16, Endian.little);
          }
        }
        final int eocd1 = findEocdOffset(symlinkBytes);
        bd1
          ..setUint16(eocd1 + 8, 0, Endian.little)
          ..setUint16(eocd1 + 10, 0, Endian.little);
        check(() => MangayomiEpubParser.parseBytes(symlinkBytes)).throws<FormatException>();

        // 2. Zip64 EOCD Locator (0x07064b50) immediately before EOCD without sentinels.
        final validArchive = Archive()..addFile(ArchiveFile('OEBPS/ch1.xhtml', 12, utf8.encode('<p>hello</p>')));
        final validBytes = Uint8List.fromList(ZipEncoder().encode(validArchive));
        final int eocd2 = findEocdOffset(validBytes);
        final withZip64Locator = BytesBuilder()
          ..add(validBytes.sublist(0, eocd2))
          ..add(
            (ByteData(20)
                  ..setUint32(0, 0x07064b50, Endian.little)
                  ..setUint32(4, 0, Endian.little)
                  ..setUint64(8, 0, Endian.little)
                  ..setUint32(16, 1, Endian.little))
                .buffer
                .asUint8List(),
          )
          ..add(validBytes.sublist(eocd2));
        check(() => MangayomiEpubParser.parseBytes(withZip64Locator.takeBytes())).throws<FormatException>();

        // 3. Entry with data-descriptor bit (flags & 0x08 != 0) and CD uncompressedSize == 0.
        final ddBytes = Uint8List.fromList(validBytes);
        final bd3 = ByteData.sublistView(ddBytes);
        for (var i = 0; i + 46 <= ddBytes.length; i++) {
          if (bd3.getUint32(i, Endian.little) == 0x02014b50) {
            final int origFlags = bd3.getUint16(i + 8, Endian.little);
            bd3
              ..setUint16(i + 8, origFlags | 0x08, Endian.little)
              ..setUint32(i + 24, 0, Endian.little);
          }
        }
        check(() => MangayomiEpubParser.parseBytes(ddBytes)).throws<FormatException>();
      },
    );

    test('isPotentiallyCatastrophicRegex rejects optional-nested and adjacent-overlapping ReDoS bypasses', () async {
      for (final pattern in const <String>[
        r'^(a?a?a)+b$',
        'a+a+a+a+a+a+a+a+b',
        r'\w+\w+\w+\w+\w+\w+!',
        r'[\s\S]*[\s\S]*[\s\S]*[\s\S]*!',
      ]) {
        check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(pattern)).isTrue();
        check(MangayomiTextHelpers.regExp(pattern, '${'a' * 40}!', '', 1, 0)).equals('');
      }

      // Safe common patterns continue to work.
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'ch-(\d+)')).isFalse();
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'(\d+(?:\.\d+)?)')).isFalse();
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'\w+\s*=\s*\d+')).isFalse();

      // Verify __myHost.regExp is NOT exposed in Mangayomi JS runtime.
      final Directory tmp = Directory.systemTemp.createTempSync('my_js_no_host_regexp_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      const checkHostSource = '''
class DefaultExtension extends MProvider {
  async getPopular(page) {
    const exposed = typeof globalThis.__myHost.regExp;
    return { list: [{ name: exposed, link: '/1' }], hasNextPage: false };
  }
}
''';
      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '910',
        numericId: 910,
        name: 'NoHostRegExp',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('nohostregexp.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://site.example.test',
        lang: 'en',
      );
      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 200)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
      );
      final MangayomiAdmittedArtifact admitted = (await provider.admit(
        entry,
        Uint8List.fromList(utf8.encode(checkHostSource)),
      )).valueOrNull!;
      final SourcePackage pkg = (await provider.openPackage(admitted, SettingsSnapshot())).valueOrNull!;
      addTearDown(pkg.close);
      final session = pkg.sessions.single as MangayomiSourceSession;

      final SearchPage page = (await session.browse(const BrowseRequest(mode: BrowseMode.popular))).valueOrNull!;
      check(page.hits.single.title).equals('undefined');
    });

    test('MangayomiJsUnpacker rejects compact quadratic-expansion OOM bomb without allocating unbounded output', () {
      // ~20 KiB packed payload that would expand to ~50 MiB without output cap:
      // 5,000 references to token '0' where symtab[0] is 10 KiB of 'X'.
      final String bigWord = 'X' * 10240;
      final String payload = List<String>.filled(5000, '0').join(' ');
      final bomb = "eval(function(p,a,c,k,e,d){return p}('$payload',10,1,'$bigWord'.split('|'),0,{}))";
      check(bomb.length).isLessThan(30 * 1024);

      check(MangayomiJsUnpacker.unpackJs(bomb)).equals('');
      check(MangayomiJsUnpacker.unpackJsAndCombine(bomb)).equals('');

      // Legitimate packed JS still unpacks cleanly.
      const normal = "eval(function(p,a,c,k,e,d){return p}('0=1',2,2,'foo|bar'.split('|'),0,{}))";
      check(MangayomiJsUnpacker.unpackJs(normal)).equals('foo=bar');
    });

    test(
      'looping WebView calls in JS and Dart hit per-operation browser cap instead of pausing deadline forever',
      () async {
        final Directory tmp = Directory.systemTemp.createTempSync('my_wv_cap_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        var jsWvCalls = 0;
        final jsBrowserPort = FakeBrowserPort(
          pages: (Uri _) => const FakeWebPage(),
          hasDisplay: true,
          onEvaluate: (FakeBrowserSession _, String _) async {
            jsWvCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return BrowserCompleted<String>(jsonEncode('ok-$jsWvCalls'));
          },
        );

        const jsLoopSource = '''
class DefaultExtension extends MProvider {
  async getPopular(page) {
    let last = '';
    for (let i = 0; i < 20; i++) {
      last = await evaluateJavascriptViaWebview(this.source.baseUrl + '/wv/' + i, {}, ['1'], 5);
    }
    return { list: [{ name: last, link: '/1' }], hasNextPage: false };
  }
}
''';
        final Uri repo = Uri.parse('https://ext.example.test/');
        final jsEntry = MangayomiCatalogEntry(
          repository: repo,
          sourceId: '911',
          numericId: 911,
          name: 'JsWvLoop',
          version: '1.0.0',
          sourceCodeUrl: repo.resolve('jswvloop.js'),
          language: MangayomiSourceLanguage.javascript,
          itemType: MangayomiItemType.manga,
          contentRating: ContentRatingLevel.safe,
          baseUrl: 'https://site.example.test',
          lang: 'en',
        );
        final jsProvider = MangayomiSourceProvider(
          client: MockClient((http.Request _) async => http.Response('', 200)),
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          browserPort: jsBrowserPort,
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 2)),
        );
        final MangayomiAdmittedArtifact jsAdmitted = (await jsProvider.admit(
          jsEntry,
          Uint8List.fromList(utf8.encode(jsLoopSource)),
        )).valueOrNull!;
        final SourcePackage jsPkg = (await jsProvider.openPackage(jsAdmitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(jsPkg.close);
        final jsSession = jsPkg.sessions.single as MangayomiSourceSession;

        final SourceOutcome<SearchPage> jsOutcome = await jsSession.browse(
          const BrowseRequest(mode: BrowseMode.popular),
        );
        check(jsOutcome.failureOrNull)
            .isNotNull()
            .has((SourceFailure f) => f.message, 'message')
            .contains('Exceeded maximum browser calls per operation');
        check(jsWvCalls).equals(MangayomiJsIsolateHost.defaultMaxBrowserCallsPerOperation);

        // Same cap on MangayomiDartIsolateHost.
        var dartWvCalls = 0;
        final dartBrowserPort = FakeBrowserPort(
          pages: (Uri _) => const FakeWebPage(),
          hasDisplay: true,
          onEvaluate: (FakeBrowserSession _, String _) async {
            dartWvCalls++;
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return BrowserCompleted<String>(jsonEncode('ok-$dartWvCalls'));
          },
        );
        const dartLoopSource = r'''
import 'package:mangayomi/bridge_lib.dart';

class DartWvLoopProvider extends MProvider {
  DartWvLoopProvider({required this.source});
  MSource source;

  @override
  Future<MPages> getPopular(int page) async {
    var last = '';
    for (var i = 0; i < 20; i++) {
      last = await evaluateJavascriptViaWebview('${source.baseUrl}/wv/$i', {}, ['1'], 5);
    }
    final m = MManga();
    m.name = last;
    m.link = '/1';
    return MPages([m], false);
  }
}

DartWvLoopProvider main(MSource source) => DartWvLoopProvider(source: source);
''';
        final dartEntry = MangayomiCatalogEntry(
          repository: repo,
          sourceId: '912',
          numericId: 912,
          name: 'DartWvLoop',
          version: '1.0.0',
          sourceCodeUrl: repo.resolve('dartwvloop.dart'),
          language: MangayomiSourceLanguage.dart,
          itemType: MangayomiItemType.manga,
          contentRating: ContentRatingLevel.safe,
          baseUrl: 'https://dartsite.example.test',
          lang: 'en',
        );
        final dartProvider = MangayomiSourceProvider(
          client: MockClient((http.Request _) async => http.Response('', 200)),
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          browserPort: dartBrowserPort,
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 2)),
        );
        final MangayomiAdmittedArtifact dartAdmitted = (await dartProvider.admit(
          dartEntry,
          Uint8List.fromList(utf8.encode(dartLoopSource)),
        )).valueOrNull!;
        final SourcePackage dartPkg = (await dartProvider.openPackage(dartAdmitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(dartPkg.close);
        final dartSession = dartPkg.sessions.single as MangayomiSourceSession;

        final SourceOutcome<SearchPage> dartOutcome = await dartSession.browse(
          const BrowseRequest(mode: BrowseMode.popular),
        );
        check(dartOutcome.failureOrNull)
            .isNotNull()
            .has((SourceFailure f) => f.message, 'message')
            .contains('Exceeded maximum browser calls per operation');
        check(dartWvCalls).equals(MangayomiDartIsolateHost.defaultMaxBrowserCallsPerOperation);
      },
    );
  });

  group('Pass 3 security regressions', () {
    Uint8List buildEpub({required String opf, required Map<String, String> chapters}) {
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
      addText('OEBPS/content.opf', opf);
      for (final MapEntry<String, String> entry in chapters.entries) {
        addText('OEBPS/${entry.key}', entry.value);
      }
      return Uint8List.fromList(ZipEncoder().encode(archive));
    }

    test('isPotentiallyCatastrophicRegex blocks nested-alt, intervening-literal, and alternating-group ReDoS', () {
      const dangerous = <String>[
        r'^((a|aa))+b$',
        r'^((a|aa)){30}b$',
        r'^.*a.*a.*a.*b$',
        r'^a+aa+aa+aa+b$',
        r'^(?:a+|x)(?:a+|x)(?:a+|x)(?:a+|x)b$',
      ];
      final doc = MDocument.parse('<div>${'a' * 40}!</div>');
      for (final pattern in dangerous) {
        check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(pattern)).isTrue();
        check(MangayomiTextHelpers.regExp(pattern, '${'a' * 40}!', '', 1, 0)).equals('');
        check(doc.select('div:matches($pattern)')).isEmpty();
        check(doc.select('div:matchesOwn($pattern)')).isEmpty();
      }

      // Safe common patterns continue to pass.
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'ch-(\d+)')).isFalse();
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'(\d+(?:\.\d+)?)')).isFalse();
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'\w+\s*=\s*\d+')).isFalse();
      check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(r'^(?:foo|bar)baz$')).isFalse();
    });

    test('MangayomiJsUnpacker handles adversarial O(N^2) inputs in linear time without hanging', () {
      final String openSpam = "}('" * 200000;
      final String evalSpam = 'eval(function(p,a,c,k,e,d)' * 40000;

      final sw = Stopwatch()..start();
      check(MangayomiJsUnpacker.unpackJs(openSpam)).equals('');
      check(MangayomiJsUnpacker.unpackJsAndCombine(openSpam)).equals('');
      check(MangayomiJsUnpacker.unpackJs(evalSpam)).equals('');
      check(MangayomiJsUnpacker.unpackJsAndCombine(evalSpam)).equals('');
      sw.stop();
      check(sw.elapsedMilliseconds).isLessThan(500);

      // Multi-block unpacking and escaped quotes in payloads continue to work.
      const multi =
          "eval(function(p,a,c,k,e,d){return p}('0=\\'1\\'',2,2,'foo|bar'.split('|'),0,{}));\n"
          "eval(function(p,a,c,k,e,d){return p}('0=1',2,2,'baz|qux'.split('|'),0,{}));";
      check(MangayomiJsUnpacker.unpackJsAndCombine(multi)).equals("foo='bar'\nbaz=qux");
    });

    test('MangayomiEpubParser rejects spine amplification OOM and avoids ReDoS on unclosed heading tags', () {
      // (a) 10,000 repeated <itemref idref="c"/> pointing to one 100 KiB HTML file (exceeds maxSpineChapters).
      final bigHtml = '<html><body><h1>Big</h1><p>${'A' * (100 * 1024)}</p></body></html>';
      final String spine10k = List<String>.filled(10000, '<itemref idref="c"/>').join();
      final Uint8List epub10k = buildEpub(
        opf:
            '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">'
            ' <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Amp</dc:title></metadata>'
            ' <manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest>'
            ' <spine>$spine10k</spine></package>',
        chapters: <String, String>{'c.xhtml': bigHtml},
      );
      check(() => MangayomiEpubParser.parseBytes(epub10k)).throws<FormatException>();

      // (a2) 800 repeated <itemref idref="c"/> (under maxSpineChapters=2048, ~80 MiB > 64 MiB decoded cap).
      final String spine800 = List<String>.filled(800, '<itemref idref="c"/>').join();
      final Uint8List epub800 = buildEpub(
        opf:
            '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">'
            ' <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Amp2</dc:title></metadata>'
            ' <manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest>'
            ' <spine>$spine800</spine></package>',
        chapters: <String, String>{'c.xhtml': bigHtml},
      );
      check(() => MangayomiEpubParser.parseBytes(epub800)).throws<FormatException>();

      // (b) 200,000 unclosed <h1> tags complete in milliseconds without ReDoS.
      final String unclosedH1 = '<h1>' * 200000;
      final Uint8List epubUnclosed = buildEpub(
        opf:
            '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">'
            ' <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Unclosed</dc:title></metadata>'
            ' <manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest>'
            ' <spine><itemref idref="c"/></spine></package>',
        chapters: <String, String>{'c.xhtml': unclosedH1},
      );
      final sw = Stopwatch()..start();
      final ParsedEpubBook parsed = MangayomiEpubParser.parseBytes(epubUnclosed);
      sw.stop();
      check(sw.elapsedMilliseconds).isLessThan(500);
      check(parsed.chapters.single.title).equals('Chapter 1');

      // Normal heading and <title> extraction continue to work.
      final Uint8List epubNormal = buildEpub(
        opf:
            '<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="2.0">'
            ' <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Normal</dc:title></metadata>'
            ' <manifest>'
            ' <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>'
            ' <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>'
            ' </manifest>'
            ' <spine><itemref idref="c1"/><itemref idref="c2"/></spine></package>',
        chapters: const <String, String>{
          'c1.xhtml': '<html><body><H2 class="t"><span>Part One</span></H2></body></html>',
          'c2.xhtml': '<html><head><TITLE>Fallback Title</TITLE></head><body><p>Body</p></body></html>',
        },
      );
      final ParsedEpubBook normal = MangayomiEpubParser.parseBytes(epubNormal);
      check(normal.chapters[0].title).equals('Part One');
      check(normal.chapters[1].title).equals('Fallback Title');
    });

    test(
      'repeated Cloudflare 403 challenges from http calls hit per-operation browser cap in JS and Dart hosts',
      () async {
        final Directory tmp = Directory.systemTemp.createTempSync('my_cf_cap_');
        addTearDown(() => tmp.deleteSync(recursive: true));

        final cfClient = MockClient(
          (http.Request _) async => http.Response(
            '<title>Just a moment...</title><div id="cf-chl"></div>',
            403,
            headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
          ),
        );

        var jsCfSolves = 0;
        final jsBrowserPort = FakeBrowserPort(
          pages: (Uri _) => const FakeWebPage(),
          hasDisplay: true,
          onEvaluate: (FakeBrowserSession _, String _) async {
            jsCfSolves++;
            return BrowserCompleted<String>(
              jsonEncode(<String, Object?>{'challenged': false, 'userAgent': 'Solved-UA/1.0'}),
            );
          },
        );

        const jsCfLoop = '''
class DefaultExtension extends MProvider {
  async getPopular(page) {
    const client = new Client();
    for (let i = 0; i < 10; i++) {
      await client.get(this.source.baseUrl + '/cf/' + i);
    }
    return { list: [], hasNextPage: false };
  }
}
''';
        final Uri repo = Uri.parse('https://ext.example.test/');
        final jsEntry = MangayomiCatalogEntry(
          repository: repo,
          sourceId: '921',
          numericId: 921,
          name: 'JsCfLoop',
          version: '1.0.0',
          sourceCodeUrl: repo.resolve('jscfloop.js'),
          language: MangayomiSourceLanguage.javascript,
          itemType: MangayomiItemType.manga,
          contentRating: ContentRatingLevel.safe,
          baseUrl: 'https://cf.example.test',
          lang: 'en',
          hasCloudflare: true,
        );
        final jsProvider = MangayomiSourceProvider(
          client: cfClient,
          siteClient: cfClient,
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          browserPort: jsBrowserPort,
          cloudflareAutoSolveWait: Duration.zero,
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 5)),
        );
        final MangayomiAdmittedArtifact jsAdmitted = (await jsProvider.admit(
          jsEntry,
          Uint8List.fromList(utf8.encode(jsCfLoop)),
        )).valueOrNull!;
        final SourcePackage jsPkg = (await jsProvider.openPackage(jsAdmitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(jsPkg.close);
        final jsSession = jsPkg.sessions.single as MangayomiSourceSession;

        final SourceOutcome<SearchPage> jsOutcome = await jsSession.browse(
          const BrowseRequest(mode: BrowseMode.popular),
        );
        check(jsOutcome.failureOrNull)
            .isNotNull()
            .has((SourceFailure f) => f.message, 'message')
            .contains('[resource-limit]');
        check(jsCfSolves).equals(MangayomiJsIsolateHost.defaultMaxBrowserCallsPerOperation);

        // Same Cloudflare browser call cap on MangayomiDartIsolateHost.
        var dartCfSolves = 0;
        final dartBrowserPort = FakeBrowserPort(
          pages: (Uri _) => const FakeWebPage(),
          hasDisplay: true,
          onEvaluate: (FakeBrowserSession _, String _) async {
            dartCfSolves++;
            return BrowserCompleted<String>(
              jsonEncode(<String, Object?>{'challenged': false, 'userAgent': 'Solved-UA/1.0'}),
            );
          },
        );
        const dartCfLoop = r'''
import 'package:mangayomi/bridge_lib.dart';

class DartCfLoopProvider extends MProvider {
  DartCfLoopProvider({required this.source});
  MSource source;
  final Client client = Client(source);

  @override
  Future<MPages> getPopular(int page) async {
    for (var i = 0; i < 10; i++) {
      await client.get(Uri.parse('${source.baseUrl}/cf/$i'));
    }
    return MPages([], false);
  }
}

DartCfLoopProvider main(MSource source) => DartCfLoopProvider(source: source);
''';
        final dartEntry = MangayomiCatalogEntry(
          repository: repo,
          sourceId: '922',
          numericId: 922,
          name: 'DartCfLoop',
          version: '1.0.0',
          sourceCodeUrl: repo.resolve('dartcfloop.dart'),
          language: MangayomiSourceLanguage.dart,
          itemType: MangayomiItemType.manga,
          contentRating: ContentRatingLevel.safe,
          baseUrl: 'https://cf.example.test',
          lang: 'en',
          hasCloudflare: true,
        );
        final dartProvider = MangayomiSourceProvider(
          client: cfClient,
          siteClient: cfClient,
          cache: ArtifactCache(tmp),
          trust: yesNoMangayomiTrust((Uri _, String _) async => true),
          browserPort: dartBrowserPort,
          cloudflareAutoSolveWait: Duration.zero,
          limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 5)),
        );
        final MangayomiAdmittedArtifact dartAdmitted = (await dartProvider.admit(
          dartEntry,
          Uint8List.fromList(utf8.encode(dartCfLoop)),
        )).valueOrNull!;
        final SourcePackage dartPkg = (await dartProvider.openPackage(dartAdmitted, SettingsSnapshot())).valueOrNull!;
        addTearDown(dartPkg.close);
        final dartSession = dartPkg.sessions.single as MangayomiSourceSession;

        final SourceOutcome<SearchPage> dartOutcome = await dartSession.browse(
          const BrowseRequest(mode: BrowseMode.popular),
        );
        check(dartOutcome.failureOrNull)
            .isNotNull()
            .has((SourceFailure f) => f.message, 'message')
            .contains('[resource-limit]');
        check(dartCfSolves).equals(MangayomiDartIsolateHost.defaultMaxBrowserCallsPerOperation);
      },
    );

    test(
      'MangayomiHttp pins domain:null Cloudflare cookies to fallbackHost and drops cross-domain/TLD cookies',
      () async {
        final seenCookies = <String, String?>{};
        var cfHits = 0;
        final client = MockClient((http.Request req) async {
          seenCookies[req.url.toString()] = req.headers['Cookie'] ?? req.headers['cookie'];
          if (req.url.toString() == 'https://sub.example.test/cf') {
            cfHits++;
            if (cfHits == 1) {
              return http.Response(
                '<title>Just a moment...</title>',
                403,
                headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
              );
            }
            return http.Response('cleared', 200);
          }
          return http.Response('ok', 200);
        });

        final net = MangayomiHttp(
          client,
          cloudflareSolver:
              (
                String url,
                Map<String, String> headers,
                List<BrowserCookie> cookies,
                CancellationToken cancel,
              ) async => const CloudflareSolveResult(
                cookies: <BrowserCookie>[
                  // Null domain must be pinned to fallbackHost (sub.example.test), never unscoped.
                  BrowserCookie(name: 'cf_clearance', value: 'pinned'),
                  // Valid parent domain cookie is allowed.
                  BrowserCookie(name: 'parent_ok', value: 'yes', domain: '.example.test'),
                  // Cross-domain and single-label TLD cookies must be dropped.
                  BrowserCookie(name: 'evil_cross', value: 'nope', domain: 'other.test'),
                  BrowserCookie(name: 'evil_tld', value: 'nope', domain: 'test'),
                ],
              ),
        );

        final Map<String, Object?> res = await net.exchange(method: 'GET', url: 'https://sub.example.test/cf');
        check(res['statusCode']).equals(200);

        await net.exchange(method: 'GET', url: 'https://sub.example.test/check');
        await net.exchange(method: 'GET', url: 'https://sibling.example.test/check');
        await net.exchange(method: 'GET', url: 'https://other.test/check');

        // Fallback host gets both its pinned cookie and the valid parent-domain cookie.
        final String? subCookie = seenCookies['https://sub.example.test/check'];
        check(subCookie).isNotNull();
        check(subCookie!).contains('cf_clearance=pinned');
        check(subCookie).contains('parent_ok=yes');
        check(subCookie).not((Subject<String> s) => s.contains('evil_cross'));
        check(subCookie).not((Subject<String> s) => s.contains('evil_tld'));

        // Sibling host gets only the parent-domain cookie, NOT the pinned host cookie.
        final String? siblingCookie = seenCookies['https://sibling.example.test/check'];
        check(siblingCookie).equals('parent_ok=yes');

        // Unrelated origin receives NO cookies (neither pinned nor cross-domain nor TLD).
        check(seenCookies['https://other.test/check']).isNull();
      },
    );
  });

  group('Pass 4 security regressions', () {
    test('isPotentiallyCatastrophicRegex blocks branching, {1}/{0}, lookaround, and escape ReDoS bypasses', () {
      final dangerous = <String>[
        '${'a?' * 40}${'a' * 40}',
        '${'a{0,1}' * 40}${'a' * 40}',
        '${'(?:a|aa)' * 35}b',
        r'^(a+){1}(a+){1}(a+){1}(a+){1}b$',
        r'^(a+){1,1}(a+){1,1}b$',
        r'^a+x{0}a+x{0}a+b$',
        r'^a+x{0,0}a+b$',
        r'^a+(?!x)a+(?!x)a+(?!x)a+b$',
        r'^a+(?=a)a+b$',
        r'^a+(?<=a)a+b$',
        r'^a+(?<!x)a+b$',
        r'^a+\x61a+\x61a+\x61a+b$',
        r'^a+\u0061a+\u0061b$',
        r'^a+\u{61}a+\u{61}b$',
        r'^\s+\t\s+\t\s+\t\s+x$',
        r'^\s+\040\s+\040x$',
        r'(?<g>a)\k<g>',
        r'\p{(a+)+}',
      ];
      final doc = MDocument.parse('<div>${'a' * 40}!</div>');
      for (final pattern in dangerous) {
        check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(pattern)).isTrue();
        check(MangayomiTextHelpers.regExp(pattern, '${'a' * 40}!', '', 1, 0)).equals('');
        check(doc.select('div:matches($pattern)')).isEmpty();
      }

      // Legitimate patterns continue to pass.
      for (final safe in const <String>[
        r'ch-(\d+)',
        r'(\d+(?:\.\d+)?)',
        r'\w+\s*=\s*\d+',
        r'^(?:foo|bar)baz$',
        r'^(\d+){1}-(\d+){1}$',
        r'(?<id>\d+)',
      ]) {
        check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(safe)).isFalse();
      }
    });

    test(
      'vidBomExtractor, streamWishExtractor, and mp4UploadExtractor run in linear time on adversarial inputs',
      () async {
        final String vidBomEvil = 'file:"http://a" ' * 50000;
        final streamWishEvil = 'file:"http://${'.m3u8' * 100000}';
        final mp4UploadEvil = 'src:"http://${'.mp4' * 100000}';

        final evilClient = MockClient((http.Request req) async {
          return switch (req.url.path) {
            '/vidbom' => http.Response(vidBomEvil, 200),
            '/streamwish' => http.Response(streamWishEvil, 200),
            '/mp4upload' => http.Response(mp4UploadEvil, 200),
            _ => http.Response('', 404),
          };
        });
        final evilCtx = MangayomiExtractorContext(httpClient: MangayomiHttp(evilClient));

        final swVidBom = Stopwatch()..start();
        final List<MVideo> vbVideos = await extractVidBom(evilCtx, 'https://evil.test/vidbom');
        swVidBom.stop();
        check(swVidBom.elapsedMilliseconds).isLessThan(1000);
        check(vbVideos.length).equals(50000);

        final swStreamWish = Stopwatch()..start();
        await extractStreamWish(evilCtx, 'https://evil.test/streamwish', 'SW');
        swStreamWish.stop();
        check(swStreamWish.elapsedMilliseconds).isLessThan(1000);

        final swMp4Upload = Stopwatch()..start();
        final List<MVideo> mp4Videos = await extractMp4Upload(
          evilCtx,
          'https://evil.test/mp4upload',
          const <String, String>{},
          'Pre',
          '',
        );
        swMp4Upload.stop();
        check(swMp4Upload.elapsedMilliseconds).isLessThan(1000);
        check(mp4Videos).isEmpty();

        // Happy-path behavior remains intact for all three extractors.
        final okClient = MockClient((http.Request req) async {
          return switch (req.url.toString()) {
            'https://ok.test/vidbom' => http.Response(
              'sources:[{file:"https://cdn.test/v1.mp4",label:"720p"},{file:"https://cdn.test/v2.mp4"},{label:"ignored"}]',
              200,
            ),
            'https://ok.test/streamwish' => http.Response(
              '<script>var cfg = {file:"https://cdn.test/poster.jpg", file:"https://cdn.test/master.m3u8"};</script>',
              200,
            ),
            'https://cdn.test/master.m3u8' => http.Response('#EXTM3U\n#EXTINF:10,\nseg.ts\n', 200),
            'https://ok.test/mp4upload' => http.Response(
              'player.setup({src: "https://cdn.test/thumb.jpg", src: "https://cdn.test/video.mp4", HEIGHT=1080});',
              200,
            ),
            _ => http.Response('', 404),
          };
        });
        final okCtx = MangayomiExtractorContext(httpClient: MangayomiHttp(okClient));

        final List<MVideo> okVb = await extractVidBom(okCtx, 'https://ok.test/vidbom');
        check(okVb.length).equals(2);
        check(okVb[0].quality).equals('VidBom - 720p');
        check(okVb[1].quality).equals('VidBom - VidBom');

        final List<MVideo> okSw = await extractStreamWish(okCtx, 'https://ok.test/streamwish', 'SW');
        check(okSw.single.url).equals('https://cdn.test/master.m3u8');

        final List<MVideo> okMp4 = await extractMp4Upload(
          okCtx,
          'https://ok.test/mp4upload',
          const <String, String>{},
          'Pre',
          'Suf',
        );
        check(okMp4.single.url).equals('https://cdn.test/video.mp4');
        check(okMp4.single.quality).equals('Pre - 1080p Suf');
      },
    );

    test('isPotentiallyCatastrophicRegex blocks Unicode whitespace and non-ASCII case-folded overlaps', () {
      for (final pattern in const <String>[
        '\\s+\u00A0\\s+\u00A0\\s+\u00A0\\s+!',
        '\\s+\u00A0+\\s+\u00A0+!',
        '\\s+\u3000\\s+!',
        'é+É+é+É+!',
        '(?i:é+É+é+É+!)',
        'ß+s+!',
        r'^σ+ς+σ+ς+!$',
        r'(?i:^µ+μ+µ+μ+!$)',
        r'^a+b{0,99999999999999999999999}a+a?a?a?a?a?a?a?a?!$',
      ]) {
        check(MangayomiTextHelpers.isPotentiallyCatastrophicRegex(pattern)).isTrue();
        check(MangayomiTextHelpers.compileSafeRegExp(pattern, caseSensitive: false)).isNull();
      }
    });
  });
}
