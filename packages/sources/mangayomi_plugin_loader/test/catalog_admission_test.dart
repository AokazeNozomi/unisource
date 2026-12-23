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
import 'package:test/scaffolding.dart';
import 'package:unisource_runner/unisource_runner.dart';

void main() {
  group('MangayomiCatalog & admission', () {
    test('parses manga/anime/novel catalogs, ratings, and appMinVerReq warnings', () {
      final Uri repo = Uri.parse('https://ext.example.test/mangayomi/');
      const catalogJson = '''
[
  {
    "name": "Alpha JS",
    "id": 1001,
    "baseUrl": "https://alpha.example.test",
    "lang": "en",
    "isNsfw": false,
    "sourceCodeUrl": "https://ext.example.test/mangayomi/js/alpha.js",
    "version": "1.2.0",
    "itemType": 0,
    "sourceCodeLanguage": 1,
    "appMinVerReq": "0.5.0"
  },
  {
    "name": "Future Anime",
    "id": 2002,
    "baseUrl": "https://anime.example.test",
    "lang": "ja",
    "isNsfw": true,
    "sourceCodeUrl": "dart/anime/future.dart",
    "version": "0.9.0",
    "itemType": 1,
    "sourceCodeLanguage": 0,
    "appMinVerReq": "9.9.9"
  }
]
''';
      const repoJson = '{"name":"Test Repo","website":"https://ext.example.test"}';
      final MangayomiCatalog catalog = MangayomiCatalog.parse(repo, catalogJson, repoJson: repoJson);

      check(catalog.name).equals('Test Repo');
      check(catalog.entries.length).equals(2);
      check(catalog.entries[0].language).equals(MangayomiSourceLanguage.javascript);
      check(catalog.entries[0].itemType).equals(MangayomiItemType.manga);
      check(catalog.entries[0].contentRating).equals(ContentRatingLevel.safe);
      check(catalog.entries[1].language).equals(MangayomiSourceLanguage.dart);
      check(catalog.entries[1].itemType).equals(MangayomiItemType.anime);
      check(catalog.entries[1].contentRating).equals(ContentRatingLevel.nsfw);
      check(catalog.entries[1].sourceCodeUrl.toString())
          .equals('https://ext.example.test/mangayomi/dart/anime/future.dart');
      check(catalog.warnings.single).contains('9.9.9');
    });

    test('multisrc sources sharing identical bytes and SHA-256 never collide on admission or openPackage', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_multisrc_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final Uri repo = Uri.parse('https://ext.example.test/');
      final sharedSource = Uint8List.fromList(
        utf8.encode('''
class DefaultExtension extends MProvider {
  async getPopular(page) {
    return { list: [{ name: this.source.name + '@' + this.source.baseUrl, link: '/m/1' }], hasNextPage: false };
  }
}
'''),
      );

      final entryA = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '101',
        numericId: 101,
        name: 'SiteA',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('shared.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://site-a.example.test',
        lang: 'en',
      );
      final entryB = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '202',
        numericId: 202,
        name: 'SiteB',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('shared.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://site-b.example.test',
        lang: 'es',
      );

      final provider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 404)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
      );

      final MangayomiAdmittedArtifact admittedA = (await provider.admit(entryA, sharedSource)).valueOrNull!;
      final MangayomiAdmittedArtifact admittedB = (await provider.admit(entryB, sharedSource)).valueOrNull!;
      // Same cached bytes SHA-256, distinct bound catalog entries.
      check(admittedA.binding.sha256).equals(admittedB.binding.sha256);

      final SourcePackage pkgA = (await provider.openPackage(admittedA, SettingsSnapshot())).valueOrNull!;
      final SourcePackage pkgB = (await provider.openPackage(admittedB, SettingsSnapshot())).valueOrNull!;
      addTearDown(pkgA.close);
      addTearDown(pkgB.close);

      final SearchPage pageA = (await (pkgA.sessions.single as ReaderSourceSession).browse(
        const BrowseRequest(mode: BrowseMode.popular),
      )).valueOrNull!;
      final SearchPage pageB = (await (pkgB.sessions.single as ReaderSourceSession).browse(
        const BrowseRequest(mode: BrowseMode.popular),
      )).valueOrNull!;

      check(pageA.hits.single.title).equals('SiteA@https://site-a.example.test');
      check(pageB.hits.single.title).equals('SiteB@https://site-b.example.test');
    });

    test('refuses untrusted, tampered, or malformed sources before evaluation', () async {
      final Directory tmp = Directory.systemTemp.createTempSync('my_admit_fail_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final Uri repo = Uri.parse('https://ext.example.test/');
      final entry = MangayomiCatalogEntry(
        repository: repo,
        sourceId: '303',
        numericId: 303,
        name: 'BadSource',
        version: '1.0.0',
        sourceCodeUrl: repo.resolve('bad.js'),
        language: MangayomiSourceLanguage.javascript,
        itemType: MangayomiItemType.manga,
        contentRating: ContentRatingLevel.safe,
        baseUrl: 'https://bad.example.test',
        lang: 'en',
      );

      final untrustedProvider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 404)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => false),
      );
      final validJs = Uint8List.fromList(utf8.encode('class DefaultExtension extends MProvider {}'));
      final SourceOutcome<MangayomiAdmittedArtifact> refused = await untrustedProvider.admit(entry, validJs);
      check(refused.failureOrNull).isA<TrustFailure>();

      final trustedProvider = MangayomiSourceProvider(
        client: MockClient((http.Request _) async => http.Response('', 404)),
        cache: ArtifactCache(tmp),
        trust: yesNoMangayomiTrust((Uri _, String _) async => true),
      );
      final malformed = Uint8List.fromList(utf8.encode('console.log("not a mangayomi provider");'));
      final SourceOutcome<MangayomiAdmittedArtifact> badShape = await trustedProvider.admit(entry, malformed);
      check(badShape.failureOrNull).isA<ArtifactIncompatibleFailure>();

      check(
            () => admitMangayomiSource(
              validJs,
              const ArtifactBinding(sha256: '0000', kind: 'mangayomi-js', version: '1.0.0'),
            ),
          )
          .throws<MangayomiAdmissionException>()
          .has((MangayomiAdmissionException x) => x.failure, 'failure')
          .isA<TrustFailure>()
          .has((TrustFailure f) => f.reason, 'reason')
          .equals(TrustFailureReason.changed);
    });
  });
}
