@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'package:test/scaffolding.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_webview/unisource_webview.dart';

import 'support/fake_helper.dart';

SourceIdentity _source(String id) => SourceIdentity(
  ecosystem: 'test',
  packageId: 'test.package',
  sourceId: id,
  artifact: const ArtifactBinding(sha256: '00', kind: 'test', version: '1'),
);

void main() {
  group('RuntimeArtifact path containment', () {
    test('rejects path traversal, empty paths, and absolute paths', () async {
      final Directory root = await Directory.systemTemp.createTemp('dwv-path-');
      addTearDown(() => root.delete(recursive: true));
      final base = Directory(p.join(root.path, 'manifest_dir'))..createSync();

      for (final badPath in <String>[
        '',
        '.',
        '..',
        '../outside.exe',
        'bin/../../outside.exe',
        r'..\outside.exe',
        '/etc/passwd',
        r'C:\Windows\System32\cmd.exe',
        'bin/helper\u0000.exe',
      ]) {
        final artifact = RuntimeArtifact(
          name: RuntimeArtifactManifest.webviewHelper,
          os: RuntimeArtifactManifest.hostOs,
          arch: RuntimeArtifactManifest.hostArch,
          path: badPath,
          sha256: '0' * 64,
          baseDir: base.path,
        );
        check(() => artifact.file).throws<RuntimeArtifactException>();
        check(artifact.verifiedFile).throws<RuntimeArtifactException>();
      }

      // Valid relative path inside baseDir succeeds.
      final goodFile = File(p.join(base.path, 'bin', 'helper'))..createSync(recursive: true);
      final bytes = <int>[1, 2, 3, 4];
      goodFile.writeAsBytesSync(bytes);
      final sha = crypto.sha256.convert(bytes).toString();
      final goodArtifact = RuntimeArtifact(
        name: RuntimeArtifactManifest.webviewHelper,
        os: RuntimeArtifactManifest.hostOs,
        arch: RuntimeArtifactManifest.hostArch,
        path: 'bin/helper',
        sha256: sha,
        baseDir: base.path,
      );
      check(goodArtifact.verifiedFile().path).equals(goodFile.path);
    });
  });

  group('DesktopBrowserPort helper SHA-256 verification before launch', () {
    test('rejects a tampered helper binary before spawning it', () async {
      final Directory root = await Directory.systemTemp.createTemp('dwv-toctou-');
      addTearDown(() => root.delete(recursive: true));
      final dataRoot = Directory(p.join(root.path, 'data'))..createSync();
      final helperFile = File(p.join(root.path, 'helper.bin'))..writeAsBytesSync(<int>[10, 20, 30]);
      final expectedSha = crypto.sha256.convert(<int>[10, 20, 30]).toString();

      var launchCalls = 0;
      final fake = FakeHelper();
      Future<Process> countingLauncher(String executable, List<String> arguments) {
        launchCalls++;
        return fake.launch(executable, arguments);
      }

      final port = DesktopBrowserPort(
        DesktopWebViewConfig(
          helperExecutable: helperFile,
          expectedSha256: expectedSha,
          dataRoot: dataRoot,
          startupTimeout: const Duration(seconds: 5),
          shutdownGrace: const Duration(seconds: 2),
          launcher: countingLauncher,
        ),
      );
      addTearDown(port.dispose);

      // Initial start succeeds while digest matches.
      final BrowserOutcome<BrowserSession> first = await port.openSession(
        BrowserSessionRequest(source: _source('a'), generation: 1),
      );
      check(first).isA<BrowserCompleted<BrowserSession>>();
      check(launchCalls).equals(1);

      // Simulate helper crash, then tamper with helper binary before next launch.
      await port.debugKillHelper();
      helperFile.writeAsBytesSync(<int>[99, 98, 97]);

      final BrowserOutcome<BrowserSession> second = await port.openSession(
        BrowserSessionRequest(source: _source('b'), generation: 1),
      );
      check(second)
          .isA<BrowserCapabilityUnavailable<BrowserSession>>()
          .has((BrowserCapabilityUnavailable<BrowserSession> o) => o.reason, 'reason')
          .contains('SHA-256');
      // Launcher must never be invoked for the tampered binary.
      check(launchCalls).equals(1);
    });

    test('createDesktopBrowserPort propagates manifest SHA-256 to DesktopWebViewConfig', () async {
      final Directory root = await Directory.systemTemp.createTemp('dwv-locator-');
      addTearDown(() => root.delete(recursive: true));
      File(p.join(root.path, 'bin', 'helper'))
        ..createSync(recursive: true)
        ..writeAsBytesSync(<int>[7, 8, 9]);
      final sha = crypto.sha256.convert(<int>[7, 8, 9]).toString();
      final manifest = File(p.join(root.path, RuntimeArtifactManifest.fileName))
        ..writeAsStringSync(
          RuntimeArtifactManifest(<RuntimeArtifact>[
            RuntimeArtifact(
              name: RuntimeArtifactManifest.webviewHelper,
              os: RuntimeArtifactManifest.hostOs,
              arch: RuntimeArtifactManifest.hostArch,
              path: 'bin/helper',
              sha256: sha,
            ),
          ]).encode(),
        );

      final (DesktopBrowserPort? port, String? error) = createDesktopBrowserPort(
        interactive: false,
        dataRoot: Directory(p.join(root.path, 'data')),
        manifest: manifest,
      );
      check(error).isNull();
      check(port).isNotNull();
      check(port!.config.expectedSha256).equals(sha);
      await port.dispose();
    });
  });
}
