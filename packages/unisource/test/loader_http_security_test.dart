@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:unisource/io.dart';
import 'package:unisource/src/loaders/bounded_http.dart';

typedef _SendHandler = Future<http.StreamedResponse> Function(http.BaseRequest request);

final class _FakeStreamClient extends http.BaseClient {
  _FakeStreamClient(this._handler);

  final _SendHandler _handler;
  int sendCount = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    sendCount += 1;
    return _handler(request);
  }
}

void main() {
  late Directory temp;
  late ArtifactCache artifacts;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('unisource_http_sec_');
    artifacts = ArtifactCache(Directory('${temp.path}/cache'));
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  const disallowedUrls = <String>[
    'file:///etc/passwd',
    'ftp://example.invalid/repo.json',
    'data:text/plain,hello',
    'javascript:alert(1)',
    'https:///missing-host',
  ];

  group('AidokuUnisourceLoader bounded HTTP', () {
    test('rejects non-http(s) schemes in fetchCatalogs and downloadArtifact without calling client', () async {
      final client = _FakeStreamClient((_) async => throw StateError('client must not be called'));
      final loader = AidokuUnisourceLoader(client: client, maxDownloadBytes: 1024);

      final warnings = <String>[];
      final List<UnisourceCatalogEntry> entries = await loader.fetchCatalogs(
        disallowedUrls,
        onWarning: warnings.add,
      );
      check(entries).isEmpty();
      check(warnings.length).equals(disallowedUrls.length);
      check(client.sendCount).equals(0);

      for (final badUrl in disallowedUrls) {
        final entry = UnisourceCatalogEntry(
          id: 'aidoku.bad',
          name: 'Bad',
          ecosystem: 'aidoku',
          version: 'v1',
          cacheKey: 'aidoku:bad:1',
          extra: <String, Object?>{'downloadUrl': badUrl},
        );
        final SourceOutcome<Uint8List> out = await loader.downloadArtifact(entry);
        check(because: 'downloadArtifact must reject $badUrl', out.failureOrNull).isA<SourceErrorFailure>();
      }
      check(client.sendCount).equals(0);
    });

    test('rejects oversized Content-Length up front without consuming body', () async {
      var streamListened = false;
      var streamCancelled = false;
      final controller = StreamController<List<int>>(
        onListen: () => streamListened = true,
        onCancel: () => streamCancelled = true,
      );
      final client = _FakeStreamClient(
        (_) async => http.StreamedResponse(controller.stream, 200, contentLength: 2048),
      );
      final loader = AidokuUnisourceLoader(client: client, maxDownloadBytes: 512);
      final entry = UnisourceCatalogEntry(
        id: 'aidoku.big',
        name: 'Big',
        ecosystem: 'aidoku',
        version: 'v1',
        cacheKey: 'aidoku:big:1',
        extra: const <String, Object?>{'downloadUrl': 'https://example.invalid/big.aix'},
      );

      final SourceOutcome<Uint8List> out = await loader.downloadArtifact(entry);
      check(
        out.failureOrNull,
      ).isA<SourceErrorFailure>().has((SourceErrorFailure f) => f.message, 'message').contains('size limit');
      check(streamListened).isTrue();
      check(streamCancelled).isTrue();
      await controller.close();
    });

    test('aborts mid-stream when chunked response exceeds byte cap', () async {
      var chunksSent = 0;
      var streamCancelled = false;
      late final StreamController<List<int>> controller;
      controller = StreamController<List<int>>(
        onListen: () {
          // Stream 4 chunks of 200 bytes (800 bytes total > 512 cap) with no Content-Length.
          Future<void>.microtask(() {
            for (var i = 0; i < 4; i++) {
              if (streamCancelled || controller.isClosed) break;
              chunksSent += 1;
              controller.add(Uint8List(200));
            }
          });
        },
        onCancel: () => streamCancelled = true,
      );
      final client = _FakeStreamClient((_) async => http.StreamedResponse(controller.stream, 200));
      final loader = AidokuUnisourceLoader(client: client, maxDownloadBytes: 512);
      final entry = UnisourceCatalogEntry(
        id: 'aidoku.chunked',
        name: 'Chunked',
        ecosystem: 'aidoku',
        version: 'v1',
        cacheKey: 'aidoku:chunked:1',
        extra: const <String, Object?>{'downloadUrl': 'https://example.invalid/chunked.aix'},
      );

      final SourceOutcome<Uint8List> out = await loader.downloadArtifact(entry);
      check(
        out.failureOrNull,
      ).isA<SourceErrorFailure>().has((SourceErrorFailure f) => f.message, 'message').contains('size limit');
      check(streamCancelled).isTrue();
      check(chunksSent).isLessOrEqual(4);
      await controller.close();
    });

    test('rejects oversized catalog responses in fetchCatalogs', () async {
      final client = _FakeStreamClient(
        (_) async => http.StreamedResponse(
          Stream<List<int>>.value(Uint8List(1024)),
          200,
          contentLength: 1024,
        ),
      );
      final loader = AidokuUnisourceLoader(client: client, maxDownloadBytes: 256);
      final warnings = <String>[];
      final List<UnisourceCatalogEntry> entries = await loader.fetchCatalogs(
        const <String>['https://example.invalid/index.min.json'],
        onWarning: warnings.add,
      );
      check(entries).isEmpty();
      check(warnings).isNotEmpty();
      check(warnings.single).contains('size limit');
    });

    test('fails with TimeoutFailure when response stalls past downloadTimeout', () async {
      final controller = StreamController<List<int>>();
      final client = _FakeStreamClient((_) async => http.StreamedResponse(controller.stream, 200));
      final loader = AidokuUnisourceLoader(
        client: client,
        maxDownloadBytes: 1024,
        downloadTimeout: const Duration(milliseconds: 50),
      );
      final entry = UnisourceCatalogEntry(
        id: 'aidoku.slow',
        name: 'Slow',
        ecosystem: 'aidoku',
        version: 'v1',
        cacheKey: 'aidoku:slow:1',
        extra: const <String, Object?>{'downloadUrl': 'https://example.invalid/slow.aix'},
      );

      final SourceOutcome<Uint8List> out = await loader.downloadArtifact(entry);
      check(out.failureOrNull).isA<TimeoutFailure>();
      await controller.close();
    });

    test('cancels mid-stream cleanly on CancellationToken and detaches listener', () async {
      var cancelled = false;
      final controller = StreamController<List<int>>(onCancel: () => cancelled = true);
      final client = _FakeStreamClient((_) async => http.StreamedResponse(controller.stream, 200));
      final loader = AidokuUnisourceLoader(client: client, maxDownloadBytes: 1024);
      final entry = UnisourceCatalogEntry(
        id: 'aidoku.cancel',
        name: 'Cancel',
        ecosystem: 'aidoku',
        version: 'v1',
        cacheKey: 'aidoku:cancel:1',
        extra: const <String, Object?>{'downloadUrl': 'https://example.invalid/cancel.aix'},
      );

      final cancelSource = CancellationSource();
      final Future<SourceOutcome<Uint8List>> pending = loader.downloadArtifact(entry, cancel: cancelSource.token);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      cancelSource.cancel('user aborted');
      final SourceOutcome<Uint8List> out = await pending;
      check(out.failureOrNull).isA<CancelledFailure>();
      check(cancelled).isTrue();
      check(cancelSource.listenerCount).equals(0);
      await controller.close();
    });

    test('downloads valid bounded catalog and artifact successfully', () async {
      final String catalogJson = jsonEncode(<String, Object?>{
        'name': 'Demo',
        'sources': <Object?>[
          <String, Object?>{
            'id': 'en.demo',
            'name': 'Demo',
            'version': 2,
            'iconURL': 'icon.png',
            'downloadURL': 'demo.aix',
            'languages': <String>['en'],
          },
        ],
      });
      final payload = Uint8List.fromList(utf8.encode('aix-bytes'));
      final client = _FakeStreamClient((http.BaseRequest req) async {
        if (req.url.path.endsWith('index.json')) {
          final List<int> body = utf8.encode(catalogJson);
          return http.StreamedResponse(Stream<List<int>>.value(body), 200, contentLength: body.length);
        }
        return http.StreamedResponse(Stream<List<int>>.value(payload), 200, contentLength: payload.length);
      });
      final loader = AidokuUnisourceLoader(client: client, maxDownloadBytes: 4096);
      final List<UnisourceCatalogEntry> entries = await loader.fetchCatalogs(
        const <String>['https://example.invalid/index.json'],
      );
      check(entries.length).equals(1);
      final SourceOutcome<Uint8List> downloaded = await loader.downloadArtifact(entries.single);
      check(downloaded.valueOrNull).isNotNull().deepEquals(payload);
    });
  });

  group('MangayomiUnisourceLoader bounded HTTP', () {
    test('rejects non-http(s) schemes in fetchCatalogs and downloadArtifact without calling client', () async {
      final client = _FakeStreamClient((_) async => throw StateError('client must not be called'));
      final loader = MangayomiUnisourceLoader(client: client, artifacts: artifacts, maxDownloadBytes: 1024);

      final warnings = <String>[];
      final List<UnisourceCatalogEntry> entries = await loader.fetchCatalogs(
        disallowedUrls,
        onWarning: warnings.add,
      );
      check(entries).isEmpty();
      check(warnings.length).equals(disallowedUrls.length);
      check(client.sendCount).equals(0);

      for (final badUrl in disallowedUrls) {
        final entry = UnisourceCatalogEntry(
          id: 'my.bad',
          name: 'Bad',
          ecosystem: 'mangayomi',
          version: 'v1',
          cacheKey: 'mangayomi:bad:1',
          extra: <String, Object?>{'sourceCodeUrl': badUrl},
        );
        final SourceOutcome<Uint8List> out = await loader.downloadArtifact(entry);
        check(because: 'downloadArtifact must reject $badUrl', out.failureOrNull).isA<SourceErrorFailure>();
      }
      check(client.sendCount).equals(0);
    });

    test('rejects oversized catalog responses via BoundedHttpClient', () async {
      final client = _FakeStreamClient(
        (_) async => http.StreamedResponse(Stream<List<int>>.value(Uint8List(1024)), 200),
      );
      final loader = MangayomiUnisourceLoader(client: client, artifacts: artifacts, maxDownloadBytes: 256);
      final warnings = <String>[];
      final List<UnisourceCatalogEntry> entries = await loader.fetchCatalogs(
        const <String>['https://example.invalid/index.json'],
        onWarning: warnings.add,
      );
      check(entries).isEmpty();
      check(warnings).isNotEmpty();
      check(warnings.single).contains('size limit');
    });

    test('rejects oversized artifact download (Content-Length and streamed) cleanly', () async {
      final client = _FakeStreamClient(
        (http.BaseRequest req) async {
          if (req.url.path.contains('declared')) {
            return http.StreamedResponse(Stream<List<int>>.value(Uint8List(10)), 200, contentLength: 2048);
          }
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(<List<int>>[Uint8List(300), Uint8List(300)]),
            200,
          );
        },
      );
      final loader = MangayomiUnisourceLoader(client: client, artifacts: artifacts, maxDownloadBytes: 512);

      for (final path in <String>['declared.js', 'chunked.js']) {
        final entry = UnisourceCatalogEntry(
          id: 'my.$path',
          name: path,
          ecosystem: 'mangayomi',
          version: 'v1',
          cacheKey: 'mangayomi:$path:1',
          extra: <String, Object?>{'sourceCodeUrl': 'https://example.invalid/$path'},
        );
        final SourceOutcome<Uint8List> out = await loader.downloadArtifact(entry);
        check(
          because: path,
          out.failureOrNull,
        ).isA<SourceErrorFailure>().has((SourceErrorFailure f) => f.message, 'message').contains('size limit');
      }
    });
  });

  group('PaperbackUnisourceLoader bounded HTTP', () {
    test('rejects non-http(s) schemes and oversized downloads', () async {
      final client = _FakeStreamClient(
        (_) async => http.StreamedResponse(Stream<List<int>>.value(Uint8List(1024)), 200),
      );
      final loader = PaperbackUnisourceLoader(client: client, artifacts: artifacts, maxDownloadBytes: 256);

      final warnings = <String>[];
      final List<UnisourceCatalogEntry> badCatalog = await loader.fetchCatalogs(
        const <String>['file:///etc/passwd'],
        onWarning: warnings.add,
      );
      check(badCatalog).isEmpty();
      check(warnings).isNotEmpty();
      check(client.sendCount).equals(0);

      final badEntry = UnisourceCatalogEntry(
        id: 'pb.bad',
        name: 'Bad',
        ecosystem: 'paperback',
        version: 'v1',
        cacheKey: 'pb:bad:1',
        repositoryUrl: 'https://example.invalid/repo',
        extra: const <String, Object?>{'bundleUrl': 'file:///etc/passwd'},
      );
      check((await loader.downloadArtifact(badEntry)).failureOrNull).isA<SourceErrorFailure>();
      check(client.sendCount).equals(0);

      final bigEntry = UnisourceCatalogEntry(
        id: 'pb.big',
        name: 'Big',
        ecosystem: 'paperback',
        version: 'v1',
        cacheKey: 'pb:big:1',
        repositoryUrl: 'https://example.invalid/repo',
        extra: const <String, Object?>{'bundleUrl': 'https://example.invalid/bundle.js'},
      );
      check(
        (await loader.downloadArtifact(bigEntry)).failureOrNull,
      ).isA<SourceErrorFailure>().has((SourceErrorFailure f) => f.message, 'message').contains('size limit');
    });
  });

  test('BoundedHttpClient enforces scheme validation and size cap directly', () async {
    final inner = _FakeStreamClient(
      (_) async => http.StreamedResponse(
        Stream<List<int>>.fromIterable(<List<int>>[Uint8List(200), Uint8List(200)]),
        200,
      ),
    );
    final bounded = BoundedHttpClient(inner, maxBytes: 256);
    await check(bounded.get(Uri.parse('file:///etc/passwd'))).throws<BoundedHttpException>();
    check(inner.sendCount).equals(0);
    await check(bounded.get(Uri.parse('https://example.invalid/big'))).throws<BoundedHttpException>();
    check(inner.sendCount).equals(1);
    bounded.close();
  });
}
