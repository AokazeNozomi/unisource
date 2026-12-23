// The client's side of the helper protocol, without a WebView: the requests
// DesktopBrowserPort writes and the events it reads, recorded as the golden
// vectors `fixtures/wire_vectors/helper_protocol.json` that the Rust helper's
// tests decode (`helper/src/wire.rs`). Regenerate with
// `UPDATE_WIRE_VECTORS=1 flutter test packages/platforms/desktop_webview/test/helper_wire_test.dart`.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_test/wire_vectors.dart';
import 'package:unisource_webview/unisource_webview.dart';

import 'support/fake_helper.dart';

const SourceIdentity _source = SourceIdentity(
  ecosystem: 'test',
  packageId: 'test.package',
  sourceId: 'source-1',
  artifact: ArtifactBinding(sha256: '00', kind: 'test', version: '1'),
);

DesktopBrowserPort _port(FakeHelper helper, {List<String>? log}) => DesktopBrowserPort(
  DesktopWebViewConfig(
    helperExecutable: File('fake-helper'),
    dataRoot: Directory.systemTemp,
    startupTimeout: const Duration(seconds: 5),
    shutdownGrace: const Duration(seconds: 5),
    offline: true,
    launcher: helper.launch,
    onLog: log?.add,
    wipeRetry: const Duration(seconds: 3),
  ),
);

Future<DesktopBrowserSession> _open(DesktopBrowserPort port, {String? userAgent}) async {
  final BrowserOutcome<BrowserSession> o = await port.openSession(
    BrowserSessionRequest(source: _source, generation: 1, userAgent: userAgent),
  );
  check(o).isA<BrowserCompleted<BrowserSession>>();
  return o.valueOrNull! as DesktopBrowserSession;
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 20));

final List<({String name, Map<String, Object?> frame})> _events = <({String name, Map<String, Object?> frame})>[
  (name: 'ready', frame: FakeHelper.readyFrame()),
  (name: 'fatal', frame: <String, Object?>{'ev': 'fatal', 'code': 'runtime-missing', 'message': 'no WebView2 runtime'}),
  (
    name: 'message',
    frame: <String, Object?>{'ev': 'message', 'session': 's1', 'name': 'ipc', 'message': '{"done":true}'},
  ),
  (
    name: 'interactionEnded closed',
    frame: <String, Object?>{'ev': 'interactionEnded', 'session': 's1', 'reason': 'closed'},
  ),
  (
    name: 'interactionEnded session-closed',
    frame: <String, Object?>{'ev': 'interactionEnded', 'session': 's1', 'reason': 'session-closed'},
  ),
  (name: 'protocolError', frame: <String, Object?>{'ev': 'protocolError', 'message': 'frame exceeds 16777216 bytes'}),
];

Map<String, Object?> _event(String name) => _events.firstWhere((e) => e.name == name).frame;

String _commandName(Map<String, Object?> r) => switch (r) {
  {'op': 'channel', 'enabled': false} => 'channel disabled',
  {'op': final String op} => op,
  _ => throw StateError('request without op: $r'),
};

void main() {
  test('a refused open reports openSession whatever operation the helper names', () async {
    final helper = FakeHelper(
      reply: (Map<String, Object?> r) => r['op'] == 'open'
          ? const FakeHelperError('capability-unavailable', 'engine refused', operation: 'nativeOpen')
          : null,
    );
    final DesktopBrowserPort port = _port(helper);
    addTearDown(port.dispose);
    final BrowserOutcome<BrowserSession> o = await port.openSession(
      const BrowserSessionRequest(source: _source, generation: 1),
    );
    check(o)
        .isA<BrowserCapabilityUnavailable<BrowserSession>>()
        .has((o) => o.operation, 'operation')
        .equals('openSession');
  });

  test('records every request the port writes as the helper golden vectors', () async {
    final helper = FakeHelper(
      reply: (Map<String, Object?> r) => r['op'] == 'load' && '${r['url']}'.contains('slow') ? fakeHelperNoReply : null,
    );
    final DesktopBrowserPort port = _port(helper);
    check(await port.wipeAllSourceData()).isA<BrowserCompleted<void>>();
    final DesktopBrowserSession s = await _open(port, userAgent: 'TestAgent/1.0');
    check(
      await s.loadUrl(
        Uri.parse('https://example.test/page'),
        headers: const <String, String>{'Referer': 'https://example.test/'},
      ),
    ).isA<BrowserCompleted<BrowserPage>>();
    check(await s.loadData('<p>x</p>', baseUrl: Uri.parse('https://example.test/base')))
        .isA<BrowserCompleted<BrowserPage>>();
    final cancel = CancellationSource();
    final Future<BrowserOutcome<BrowserPage>> slow = s.loadUrl(
      Uri.parse('https://example.test/slow'),
      cancel: cancel.token,
    );
    await _settle();
    cancel.cancel('test');
    check(await slow).isA<BrowserCancelled<BrowserPage>>();
    await _settle();
    check(await s.evaluate('document.title'))
        .isA<BrowserCompleted<String>>()
        .has((o) => o.value, 'value')
        .equals('"fake"');
    final messages = <String>[];
    check(await s.setMessageHandler('ipc', messages.add)).isA<BrowserCompleted<void>>();

    helper.emit(_event('message'));
    await _settle();
    check(messages).deepEquals(<String>['{"done":true}']);

    final List<BrowserCookie> cookies = (await s.getCookies(Uri.parse('https://example.test/'))).valueOrNull!;
    check(cookies.single.name).equals('a');
    check(
      await s.setCookie(
        Uri.parse('https://example.test/'),
        BrowserCookie(
          name: 'cf_clearance',
          value: 'v',
          domain: 'example.test',
          path: '/',
          expires: DateTime.utc(2030),
          secure: true,
          httpOnly: true,
        ),
      ),
    ).isA<BrowserCompleted<void>>();
    check(await s.setUserAgent('Other/2.0')).isA<BrowserCompleted<void>>();
    final Future<BrowserOutcome<void>> shown = s.showForInteraction(timeout: const Duration(seconds: 5));
    await _settle();
    helper.emit(_event('interactionEnded closed'));
    check(await shown).isA<BrowserCompleted<void>>();
    check(await s.hide()).isA<BrowserCompleted<void>>();
    check(await s.setMessageHandler('ipc', null)).isA<BrowserCompleted<void>>();
    check(await s.close()).isA<BrowserCompleted<void>>();
    await port.dispose();

    final commands = <Map<String, Object?>>[
      for (final Map<String, Object?> r in helper.requests) <String, Object?>{'name': _commandName(r), 'frame': r},
    ];
    await checkWireVectors('helper_protocol.json', <String, Object?>{
      'comment':
          'Written by packages/platforms/desktop_webview/test/helper_wire_test.dart from what DesktopBrowserPort sends and '
          'reads; decoded by packages/platforms/desktop_webview/helper/src/wire.rs. See README.md for the rules.',
      'constants': <String, Object?>{
        'helperMaxFrameBytes': helperMaxFrameBytes,
        'helperProtocolVersion': helperProtocolVersion,
      },
      'commands': commands,
      'events': <Object?>[
        for (final e in _events) <String, Object?>{'name': e.name, 'frame': e.frame},
      ],
    });
  });

  test('reads the remaining helper events as the vectors describe them', () async {
    final helper = FakeHelper();
    final port = DesktopBrowserPort(
      DesktopWebViewConfig(
        helperExecutable: File('fake-helper'),
        dataRoot: Directory.systemTemp,
        startupTimeout: const Duration(seconds: 5),
        shutdownGrace: const Duration(seconds: 5),
        launcher: helper.launch,
      ),
    );
    addTearDown(port.dispose);
    final DesktopBrowserSession s = await _open(port);
    check(port.helperInfo!)
      ..has((i) => i.engine, 'engine').equals('webview2')
      ..has((i) => i.pid, 'pid').equals(4242);
    final Future<BrowserOutcome<void>> shown = s.showForInteraction(timeout: const Duration(seconds: 5));
    await _settle();
    helper.emit(_event('interactionEnded session-closed'));
    check(await shown).isA<BrowserCancelled<void>>();
  });

  test('rejects an oversized newline-terminated frame before decoding it', () async {
    var killed = false;
    final stdout = StreamController<List<int>>();
    final stdinCtrl = StreamController<List<int>>();
    unawaited(stdinCtrl.stream.drain<void>());
    final exit = Completer<int>();
    final HelperStart start = await HelperProcess.start(
      executable: 'fake-helper',
      arguments: const <String>[],
      startupTimeout: const Duration(seconds: 5),
      launcher: (_, _) async {
        // Send a single chunk > helperMaxFrameBytes ending with \n.
        stdout.add(<int>[...List<int>.filled(helperMaxFrameBytes + 1, 0x78), 0x0A]);
        return _MinimalFakeProcess(
          stdout: stdout.stream,
          stdin: IOSink(stdinCtrl),
          exitCode: exit.future,
          onKill: () {
            killed = true;
            if (!exit.isCompleted) exit.complete(-1);
          },
        );
      },
    );
    check(start).isA<HelperLaunchFailed>().has((f) => f.message, 'message').contains('exceeds');
    check(killed).isTrue();
    await stdout.close();
    await stdinCtrl.close();
  });

  test('cleans up process on malformed ready frame TypeError', () async {
    var killed = false;
    final stdout = StreamController<List<int>>();
    final stdinCtrl = StreamController<List<int>>();
    unawaited(stdinCtrl.stream.drain<void>());
    final exit = Completer<int>();
    final HelperStart start = await HelperProcess.start(
      executable: 'fake-helper',
      arguments: const <String>[],
      startupTimeout: const Duration(seconds: 5),
      launcher: (_, _) async {
        // Missing required fields (`engine`, `capabilities`) triggers TypeError in HelperInfo.fromJson.
        stdout.add(utf8.encode('{"ev":"ready","protocol":$helperProtocolVersion}\n'));
        return _MinimalFakeProcess(
          stdout: stdout.stream,
          stdin: IOSink(stdinCtrl),
          exitCode: exit.future,
          onKill: () {
            killed = true;
            if (!exit.isCompleted) exit.complete(-1);
          },
        );
      },
    );
    check(start).isA<HelperLaunchFailed>().has((f) => f.message, 'message').contains('malformed ready');
    check(killed).isTrue();
    await stdout.close();
    await stdinCtrl.close();
  });

  test('dispose while helper start is in flight shuts down the started helper', () async {
    final helper = FakeHelper();
    final launchGate = Completer<void>();
    final port = DesktopBrowserPort(
      DesktopWebViewConfig(
        helperExecutable: File('fake-helper'),
        dataRoot: Directory.systemTemp,
        startupTimeout: const Duration(seconds: 5),
        shutdownGrace: const Duration(seconds: 5),
        launcher: (String exe, List<String> args) async {
          await launchGate.future;
          return helper.launch(exe, args);
        },
      ),
    );
    final Future<BrowserOutcome<BrowserSession>> opening = port.openSession(
      const BrowserSessionRequest(source: _source, generation: 1),
    );
    final Future<void> disposing = port.dispose();
    launchGate.complete();
    await disposing;
    check(await opening).isA<BrowserCancelled<BrowserSession>>();
    check(helper.withOp('shutdown')).isNotEmpty();
  });

  test('setMessageHandler receives messages emitted before channel reply completes', () async {
    late FakeHelper helper;
    helper = FakeHelper(
      reply: (Map<String, Object?> r) {
        if (r['op'] == 'channel' && r['enabled'] == true) {
          // Emit a page message BEFORE returning the channel ok reply.
          helper.emit(<String, Object?>{
            'ev': 'message',
            'session': r['session'],
            'name': r['name'],
            'message': 'early-msg',
          });
        }
        return null;
      },
    );
    final DesktopBrowserPort port = _port(helper);
    addTearDown(port.dispose);
    final DesktopBrowserSession s = await _open(port);
    final received = <String>[];
    check(await s.setMessageHandler('ipc', received.add)).isA<BrowserCompleted<void>>();
    check(received).deepEquals(<String>['early-msg']);
  });

  test('showForInteraction cancelled while show is in flight hides the window once show completes', () async {
    final showReplyGate = Completer<void>();
    late FakeHelper helper;
    helper = FakeHelper(
      reply: (Map<String, Object?> r) {
        if (r['op'] == 'show') {
          unawaited(
            showReplyGate.future.then((_) {
              helper.emit(<String, Object?>{'id': r['id'], 'ok': <String, Object?>{}});
            }),
          );
          return fakeHelperNoReply;
        }
        return null;
      },
    );
    final DesktopBrowserPort port = _port(helper);
    addTearDown(port.dispose);
    final DesktopBrowserSession s = await _open(port);
    final cancel = CancellationSource();
    final Future<BrowserOutcome<void>> showing = s.showForInteraction(
      timeout: const Duration(seconds: 5),
      cancel: cancel.token,
    );
    await _settle();
    cancel.cancel('user aborted');
    showReplyGate.complete();
    check(await showing).isA<BrowserCancelled<void>>();
    await _settle();
    // At least one hide must arrive AFTER the show request.
    final int showIndex = helper.requests.indexWhere((r) => r['op'] == 'show');
    final int lastHideIndex = helper.requests.lastIndexWhere((r) => r['op'] == 'hide');
    check(showIndex).isGreaterOrEqual(0);
    check(lastHideIndex).isGreaterThan(showIndex);
  });
}

final class _MinimalFakeProcess implements Process {
  _MinimalFakeProcess({
    required this.stdout,
    required this.stdin,
    required this.exitCode,
    required this.onKill,
  });

  @override
  final Stream<List<int>> stdout;

  @override
  final IOSink stdin;

  @override
  final Future<int> exitCode;

  final void Function() onKill;

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  int get pid => 9999;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    onKill();
    return true;
  }
}
