@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_test/unisource_test.dart';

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

    test('readBoundedBody cancels stream on oversized Content-Length, timeout, and cancellation', () async {
      var cancelledOversized = false;
      final oversizedController = StreamController<List<int>>(onCancel: () => cancelledOversized = true);
      final oversizedResponse = http.StreamedResponse(oversizedController.stream, 200, contentLength: 2048);
      await check(readBoundedBody(oversizedResponse, 100, url: 'https://example.test/huge')).throws<HostCallError>();
      check(cancelledOversized).isTrue();

      var cancelledTimeout = false;
      final slowController = StreamController<List<int>>(onCancel: () => cancelledTimeout = true);
      final slowResponse = http.StreamedResponse(slowController.stream, 200);
      await check(
        readBoundedBody(
          slowResponse,
          100,
          url: 'https://example.test/slow',
          timeout: const Duration(milliseconds: 25),
        ),
      ).throws<TimeoutException>();
      check(cancelledTimeout).isTrue();

      var cancelledByToken = false;
      final cancelController = StreamController<List<int>>(onCancel: () => cancelledByToken = true);
      final cancelResponse = http.StreamedResponse(cancelController.stream, 200);
      final source = CancellationSource();
      final Future<Uint8List> reading = readBoundedBody(
        cancelResponse,
        100,
        url: 'https://example.test/cancel',
        cancel: source.token,
      );
      source.cancel('user aborted');
      await check(reading).throws<HostCallError>();
      check(cancelledByToken).isTrue();
    });

    test('SourceJsRuntime.call disposes partial args on error and wraps toDart under _runJs', () async {
      final rt = SourceJsRuntime(
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 200)),
        name: 'test-js',
      );
      addTearDown(rt.dispose);

      await rt.evaluate('globalThis.echo = (a, b) => [a, b]; null;');
      await check(rt.call('echo', <Object?>['ok', Object()])).throws<Object>();
      // Runtime remains healthy after failed arg conversion.
      check(await rt.call('echo', <Object?>['a', 'b'])).isA<List<Object?>>().deepEquals(<Object?>['a', 'b']);

      // A getter that loops forever during toDart conversion is caught by the deadline.
      await check(
        rt.evaluate('({ get loop() { while (true) {} } })'),
      ).throws<JsRuntimeException>(
        (Subject<JsRuntimeException> e) =>
            e.has((JsRuntimeException x) => x.reason, 'reason').equals(JsFailureReason.deadline),
      );
    });

    test('PromiseBridge._errorValue handles unconvertible HostCallError details without leaking', () async {
      final rt = SourceJsRuntime(
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 250)),
        name: 'test-js',
      );
      addTearDown(rt.dispose);

      rt.bridge.registerAsync('failBadDetails', (List<Object?> _) async {
        throw const HostCallError('boom', details: <String, Object?>{'bad': Object()});
      });

      await check(rt.evaluate('failBadDetails()')).throws<JsRuntimeException>(
        (Subject<JsRuntimeException> e) =>
            e.has((JsRuntimeException x) => x.reason, 'reason').equals(JsFailureReason.sourceError),
      );
    });

    test('PromiseBridge caps concurrent pending host calls at maxPendingHostCalls', () async {
      final rt = SourceJsRuntime(
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(seconds: 2)),
        name: 'test-js',
      );
      addTearDown(rt.dispose);

      final completers = <Completer<Object?>>[];
      rt.bridge.registerAsync('hold', (List<Object?> _) {
        final c = Completer<Object?>();
        completers.add(c);
        return c.future;
      });

      const int limit = PromiseBridge.defaultMaxPendingHostCalls;
      final Object? rejectedCount = await rt.evaluate('''
        (async () => {
          const promises = [];
          for (let i = 0; i < ${limit + 10}; i++) {
            promises.push(hold());
          }
          // Excess calls reject immediately with [resource-limit].
          let rejected = 0;
          for (let i = $limit; i < promises.length; i++) {
            try {
              await promises[i];
            } catch (e) {
              if (String(e && e.message).includes('[resource-limit]')) rejected++;
            }
          }
          return rejected;
        })()
      ''');
      check(rejectedCount).equals(10);
      check(completers.length).equals(limit);
      for (final c in completers) {
        c.complete(null);
      }
    });

    test('PromiseBridge._complete enforces operation deadline on Object.prototype.then infinite-loop getter', () async {
      final rt = SourceJsRuntime(
        limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 200)),
        name: 'test-then-loop',
      );
      addTearDown(rt.dispose);

      rt.bridge.registerAsync('getObj', (List<Object?> _) async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        return <String, Object?>{'ok': true};
      });

      final sw = Stopwatch()..start();
      await check(
        rt.evaluate('''
          (async () => {
            Object.defineProperty(Object.prototype, 'then', {
              configurable: true,
              get() { while (true) {} },
            });
            return await getObj();
          })()
        '''),
      ).throws<JsRuntimeException>(
        (Subject<JsRuntimeException> e) =>
            e.has((JsRuntimeException x) => x.reason, 'reason').equals(JsFailureReason.deadline),
      );
      sw.stop();
      check(sw.elapsedMilliseconds).isLessThan(2000);
    });

    test(
      'SourceJsRuntime.rejectionFailure enforces operation deadline on infinite-loop message/details/toString getters',
      () async {
        for (final snippet in const <String>[
          // Infinite loop in enumerable `message` getter read during context.toDart(reason)
          'Promise.reject({ get message() { while (true) {} } })',
          // Infinite loop in `details` getter on an Error instance
          '(() => { const e = new Error("boom"); Object.defineProperty(e, "details", { get() { while (true) {} } }); return Promise.reject(e); })()',
          // Infinite loop in `toString` invoked when toDart fails or falls through
          '(() => { const o = Object.create(null); o.toString = () => { while (true) {} }; return Promise.reject(o); })()',
        ]) {
          final rt = SourceJsRuntime(
            limits: JsRuntimeLimits.defaults(operationDeadline: const Duration(milliseconds: 200)),
            name: 'test-reject-loop',
          );
          final sw = Stopwatch()..start();
          try {
            await check(rt.evaluate(snippet)).throws<JsRuntimeException>(
              (Subject<JsRuntimeException> e) =>
                  e.has((JsRuntimeException x) => x.reason, 'reason').equals(JsFailureReason.deadline),
            );
          } finally {
            rt.dispose();
          }
          sw.stop();
          check(sw.elapsedMilliseconds).isLessThan(2000);
        }
      },
    );
  });

  group('CloudflareChallengeSolver', () {
    const source = SourceIdentity(
      ecosystem: 'mangayomi',
      packageId: 'https://repo.test/#1',
      sourceId: '1',
      artifact: ArtifactBinding(sha256: 'abc', kind: 'mangayomi-js', version: '1.0.0'),
    );

    test('isChallengeResponse matches headers case-insensitively and tryDecodeBrowserJson preserves plain strings', () {
      check(
        CloudflareChallengeSolver.isChallengeResponse(
          statusCode: 403,
          headers: const <String, String>{'Server': 'Cloudflare', 'CF-Mitigated': 'Challenge'},
        ),
      ).isTrue();
      check(
        CloudflareChallengeSolver.isChallengeResponse(
          statusCode: 503,
          headers: const <String, String>{'SERVER': 'cloudflare'},
          bodySnippet: '<title>Just a moment...</title>',
        ),
      ).isTrue();

      check(tryDecodeBrowserJson('"hello"')).equals('hello');
      check(tryDecodeBrowserJson(r'"\"hello\""')).equals('hello');
      check(tryDecodeBrowserJson(r'"{\"a\":1}"')).isA<Map<String, Object?>>().deepEquals(<String, Object?>{'a': 1});
      check(tryDecodeBrowserJson('{"a":1}')).isA<Map<String, Object?>>().deepEquals(<String, Object?>{'a': 1});
      check(tryDecodeBrowserJson('not-json')).isNull();
    });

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
