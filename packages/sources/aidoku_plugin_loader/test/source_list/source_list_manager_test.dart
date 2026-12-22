import 'package:aidoku_plugin_loader/src/source_list/source_entry.dart';
import 'package:aidoku_plugin_loader/src/source_list/source_list.dart';
import 'package:aidoku_plugin_loader/src/source_list/source_list_manager.dart';
import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const String _kSampleJson = '''
{
  "name": "Test List",
  "sources": [
    {
      "id": "mangadex",
      "name": "MangaDex",
      "version": 12,
      "iconURL": "https://example.com/icon.png",
      "downloadURL": "https://example.com/mangadex.aix",
      "languages": ["en", "ja"],
      "contentRating": 1,
      "baseURL": "https://mangadex.org",
      "altNames": ["MD"]
    },
    {
      "id": "safe_source",
      "name": "Safe Source",
      "version": 3,
      "iconURL": "https://example.com/safe_icon.png",
      "downloadURL": "https://example.com/safe.aix",
      "languages": ["en"]
    }
  ]
}
''';

http.Client _mockClient(String body, {int statusCode = 200}) {
  return MockClient((_) async => http.Response(body, statusCode));
}

void main() {
  group('SourceListManager.fetchRemoteSourceList', () {
    test('success — parses list name and sources', () async {
      final mgr = SourceListManager(httpClient: _mockClient(_kSampleJson));
      final RemoteSourceList list = await mgr.fetchRemoteSourceList('https://example.com/index.json');

      check(list.url).equals('https://example.com/index.json');
      check(list.name).equals('Test List');
      check(list.sources).length.equals(2);
    });

    test('success — first source fields parsed correctly', () async {
      final mgr = SourceListManager(httpClient: _mockClient(_kSampleJson));
      final RemoteSourceList list = await mgr.fetchRemoteSourceList('https://example.com/index.json');

      final SourceEntry entry = list.sources[0];
      check(entry.id).equals('mangadex');
      check(entry.name).equals('MangaDex');
      check(entry.version).equals(12);
      check(entry.iconUrl).equals('https://example.com/icon.png');
      check(entry.downloadUrl).equals('https://example.com/mangadex.aix');
      check(entry.languages).deepEquals(<Object?>['en', 'ja']);
      check(entry.contentRating).equals(1);
      check(entry.baseUrl).equals('https://mangadex.org');
      check(entry.altNames).deepEquals(<Object?>['MD']);
    });

    test('success — optional fields default when absent', () async {
      final mgr = SourceListManager(httpClient: _mockClient(_kSampleJson));
      final RemoteSourceList list = await mgr.fetchRemoteSourceList('https://example.com/index.json');

      final SourceEntry entry = list.sources[1]; // safe_source — no contentRating/baseURL/altNames
      check(entry.contentRating).isNull(); // unrated, never guessed safe
      check(entry.baseUrl).isNull();
      check(entry.altNames).isEmpty();
    });

    test('HTTP error status throws SourceListFetchException', () async {
      final mgr = SourceListManager(
        httpClient: _mockClient('Not Found', statusCode: 404),
      );
      try {
        await mgr.fetchRemoteSourceList('https://example.com/index.json');
        fail('Expected SourceListFetchException');
      } on SourceListFetchException catch (e) {
        check(e.statusCode).equals(404);
        check(e.url).equals('https://example.com/index.json');
      }
    });

    test('malformed JSON throws FormatException', () async {
      final mgr = SourceListManager(httpClient: _mockClient('{invalid'));
      try {
        await mgr.fetchRemoteSourceList('https://example.com/index.json');
        fail('Expected FormatException');
      } on FormatException {
        // expected
      }
    });
  });

  group('SourceListManager.fetchAllSourceLists', () {
    test('returns all successful lists', () async {
      final mgr = SourceListManager(
        initialUrls: <String>[
          'https://example.com/a.json',
          'https://example.com/b.json',
        ],
        httpClient: _mockClient(_kSampleJson),
      );
      final SourceListFetchResult result = await mgr.fetchAllSourceLists();
      check(result.lists).length.equals(2);
      check(result.failures).isEmpty();
    });

    test('collects failures alongside successful lists', () async {
      var callCount = 0;
      final client = MockClient((_) async {
        callCount++;
        if (callCount == 1) return http.Response('bad json{', 200);
        return http.Response(_kSampleJson, 200);
      });
      final mgr = SourceListManager(
        initialUrls: <String>[
          'https://example.com/bad.json',
          'https://example.com/good.json',
        ],
        httpClient: client,
      );
      final SourceListFetchResult result = await mgr.fetchAllSourceLists();
      check(result.lists).length.equals(1);
      check(result.lists[0].name).equals('Test List');
      check(result.failures).length.equals(1);
      check(result.failures[0].url).equals('https://example.com/bad.json');
    });

    test('returns empty lists when no URLs configured', () async {
      final mgr = SourceListManager(httpClient: _mockClient(_kSampleJson));
      final SourceListFetchResult result = await mgr.fetchAllSourceLists();
      check(result.lists).isEmpty();
      check(result.failures).isEmpty();
    });

    test('returns failures when all URLs fail', () async {
      final mgr = SourceListManager(
        initialUrls: <String>['https://example.com/a.json'],
        httpClient: _mockClient('', statusCode: 500),
      );
      final SourceListFetchResult result = await mgr.fetchAllSourceLists();
      check(result.lists).isEmpty();
      check(result.failures).length.equals(1);
    });
  });
}
