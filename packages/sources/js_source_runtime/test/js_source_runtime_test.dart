@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:source_runtime/source_contracts.dart';
import 'package:source_runtime_testing/source_runtime_testing.dart';
import 'package:test/scaffolding.dart';

void main() {
  group('SourceJsRuntime & PromiseBridge', () {
    test('evaluates async promises, evaluateSync, and interrupts infinite loops', () async {
      final rt = SourceJsRuntime(
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 250)),
        name: 'test-js',
      );
      addTearDown(rt.dispose);

      rt.bridge.registerAsync('hostAdd', (List<Object?> args) async {
        return (args[0]! as num).toInt() + (args[1]! as num).toInt();
      });

      final Object? asyncSum = await rt.evaluate('(async () => await hostAdd(19, 23))()');
      check(asyncSum).equals(42);

      final Object? syncVal = rt.evaluateSync('6 * 7');
      check(syncVal).equals(42);

      await check(rt.evaluate('while (true) {}')).throws<JsRuntimeException>(
        (Subject<JsRuntimeException> e) =>
            e.has((JsRuntimeException x) => x.reason, 'reason').equals(JsFailureReason.deadline),
      );
    });

    test('readBoundedBody enforces maxBytes on streamed responses', () async {
      final stream = Stream<List<int>>.fromIterable(<List<int>>[
        Uint8List(64),
        Uint8List(64),
      ]);
      final response = http.StreamedResponse(stream, 200);
      await check(readBoundedBody(response, 100, url: 'https://example.test/big')).throws<HostCallError>();
    });
  });

  group('CloudflareChallengeSolver', () {
    const source = SourceIdentity(
      ecosystem: 'mangayomi',
      packageId: 'https://repo.test/#1',
      sourceId: '1',
      artifact: ArtifactBinding(sha256: 'abc', kind: 'mangayomi-js', version: '1.0.0'),
    );

    test('detects challenge responses and solves via BrowserPort with deadline pause/resume', () async {
      check(
        CloudflareChallengeSolver.isChallengeResponse(
          statusCode: 403,
          headers: const <String, String>{'server': 'cloudflare', 'cf-mitigated': 'challenge'},
          bodySnippet: '<title>Just a moment...</title>',
        ),
      ).isTrue();

      var evalCount = 0;
      var paused = 0;
      var resumed = 0;
      final port = FakeBrowserPort(
        pages: (Uri _) => const FakeWebPage(),
        hasDisplay: true,
        onEvaluate: (FakeBrowserSession session, String script) async {
          evalCount++;
          // First probe challenged, after interaction cleared.
          final challenged = evalCount == 1;
          if (!challenged) {
            await session.setCookie(
              Uri.parse('https://cf.example.test/'),
              const BrowserCookie(name: 'cf_clearance', value: 'tok-123', domain: 'cf.example.test'),
            );
          }
          return BrowserCompleted<String>(
            jsonEncode(<String, Object?>{'challenged': challenged, 'userAgent': 'CF-Browser/1.0'}),
          );
        },
      );
      final solver = CloudflareChallengeSolver(
        port,
        source: source,
        interactionTimeout: const Duration(seconds: 5),
        pauseDeadline: () => paused++,
        resumeDeadline: () => resumed++,
      );

      final CloudflareSolveResult solved = await solver.solve(
        url: 'https://cf.example.test/manga',
        autoSolveWait: Duration.zero,
      );
      check(paused).equals(1);
      check(resumed).equals(1);
      check(solved.userAgent).equals('CF-Browser/1.0');
      check(solved.cookies.any((BrowserCookie c) => c.name == 'cf_clearance' && c.value == 'tok-123')).isTrue();
    });
  });
}
