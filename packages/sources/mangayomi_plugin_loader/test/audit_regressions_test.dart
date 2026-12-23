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
import 'package:mangayomi_plugin_loader/src/host/extractors/dood_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/quark_uc_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/sibnet_extractor.dart';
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
}
