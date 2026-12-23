@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:crypto/crypto.dart';
import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';
import 'package:tachi_plugin_loader/testing.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_runner/unisource_runner.dart';

void main() {
  // Synthetic ZIP header + payload constructed in memory (no checked-in binary fixtures).
  final syntheticJar = Uint8List.fromList(<int>[
    0x50, 0x4b, 0x03, 0x04, // PK\x03\x04 local file header signature
    0x14, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    0x50, 0x4b, 0x05, 0x06, // EOCD
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    0x00, 0x00,
  ]);
  final expectedDigest = sha256.convert(syntheticJar).toString();

  group('TachiArtifactStore', () {
    late Directory temp;
    late TachiArtifactStore store;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('tachi_store_');
      store = TachiArtifactStore(
        cache: ArtifactCache(Directory('${temp.path}/cache')),
        fetch: FixtureFetch(const <FixtureRepository>[]).call,
      );
    });

    tearDown(() => temp.deleteSync(recursive: true));

    test('admits downloads content-addressed: the binding is the digest of exactly these bytes', () async {
      final ArtifactLease lease = (await store.admit(
        syntheticJar,
        kind: TachiArtifactKind.jar,
        version: '1.6.27',
      ) as SourceSuccess<ArtifactLease>).value;
      check(lease.binding.sha256).equals(expectedDigest);
      check(lease.binding.kind).equals('jar');
      check(await lease.readVerified()).deepEquals(syntheticJar);
      check(store.cache.leaseCount(lease.binding, TachiArtifactStore.downloadProfile)).equals(1);
      lease.release();
    });

    test('rejects bytes that are not an archive', () async {
      final SourceOutcome<ArtifactLease> outcome = await store.admit(
        Uint8List.fromList('<html>not found</html>'.codeUnits),
        kind: TachiArtifactKind.jar,
        version: '1',
      );
      check(outcome).isA<SourceFailed<ArtifactLease>>();
    });

    test('an unserved URL is a typed download failure', () async {
      final SourceOutcome<Uint8List> outcome = await store.download(
        TachiArtifactChoice(kind: TachiArtifactKind.jar, url: Uri.parse('https://example.invalid/x.jar')),
      );
      check(outcome).isA<SourceFailed<Uint8List>>();
    });

    test('download respects pre-cancelled and mid-flight cancellation tokens', () async {
      final slowStore = TachiArtifactStore(
        cache: ArtifactCache(Directory('${temp.path}/cache_cancel')),
        fetch: (Uri _) => Completer<Uint8List>().future,
      );
      final choice = TachiArtifactChoice(kind: TachiArtifactKind.jar, url: Uri.parse('https://example.test/a.jar'));

      final preCancelled = CancellationSource()..cancel('already stopped');
      final SourceOutcome<Uint8List> preOutcome = await slowStore.download(choice, cancel: preCancelled.token);
      check(preOutcome)
          .isA<SourceFailed<Uint8List>>()
          .has((SourceFailed<Uint8List> f) => f.failure, 'failure')
          .isA<CancelledFailure>();

      final midSource = CancellationSource();
      final Future<SourceOutcome<Uint8List>> pending = slowStore.download(choice, cancel: midSource.token);
      midSource.cancel('mid-flight');
      final SourceOutcome<Uint8List> midOutcome = await pending;
      check(midOutcome)
          .isA<SourceFailed<Uint8List>>()
          .has((SourceFailed<Uint8List> f) => f.failure, 'failure')
          .isA<CancelledFailure>();
    });
  });
}
