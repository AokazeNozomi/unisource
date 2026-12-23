import 'dart:async';
import 'dart:typed_data';

import 'package:protobuf/protobuf.dart' show InvalidProtocolBufferException;
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_runner/src/protocol/browser_rpc_codec.dart';
import 'package:unisource_runner/src/protocol/proto/worker_rpc.pb.dart' as pb;
import 'package:unisource_runner/src/protocol/protocol.dart';
import 'package:unisource_runner/src/worker/worker_types.dart';

/// Resolves the identity a worker package may open a browser session for.
/// Returns `null` to refuse (a package may not claim another's identity).
typedef BrowserSourceResolver = SourceIdentity? Function(String? packageId, String sourceId);

/// Sends a worker-bound event, normally `WorkerSupervisor.sendEvent`.
typedef WorkerEventSink = void Function(String op, Uint8List payload, {required int generation});

/// Serves KTD4 `host.browser.*` reverse requests of one worker from a
/// [BrowserPort], delegating Protobuf encoding/decoding to [BrowserRpcCodec].
class BrowserReverseBridge {
  BrowserReverseBridge({
    required this.port,
    required this.resolveSource,
    this.interactionTimeout,
    this.emitEvent,
    this.onLog,
  });

  /// The worker-bound event `op` for page script messages.
  static const String messageOp = 'host.browser.message';

  /// Every `host.browser.*` reverse operation name.
  static const List<String> operations = <String>[
    'host.browser.open',
    'host.browser.load',
    'host.browser.loadData',
    'host.browser.evaluate',
    'host.browser.setMessageHandler',
    'host.browser.getCookies',
    'host.browser.setCookie',
    'host.browser.setUserAgent',
    'host.browser.show',
    'host.browser.close',
    'host.browser.endInteraction',
  ];

  final BrowserPort port;
  final BrowserSourceResolver resolveSource;
  final Duration? interactionTimeout;
  WorkerEventSink? emitEvent;
  final void Function(String line)? onLog;

  final Map<String, _SessionEntry> _sessions = <String, _SessionEntry>{};
  int _validFrom = 0;
  bool _closed = false;

  Iterable<String> get openSessionIds => _sessions.keys;

  bool isFenced(int generation) => _closed || generation < _validFrom;

  /// Handles one reverse request; suitable as a [ReverseRequestHandler].
  Future<SourceOutcome<Uint8List>> handle(ReverseRequest request) async {
    if (!operations.contains(request.op)) {
      return SourceFailed<Uint8List>(CapabilityUnavailableFailure(request.op, 'Unknown browser operation'));
    }
    if (isFenced(request.generation)) {
      return SourceFailed<Uint8List>(CancelledFailure('Generation ${request.generation} is fenced'));
    }
    try {
      if (request.op == 'host.browser.open') {
        final pb.HostBrowserOpenRequest req = BrowserRpcCodec.decodeOpenRequest(request.payload);
        return await openSession(
          sourceId: req.sourceId,
          userAgent: req.hasUserAgent() ? req.userAgent : null,
          request: request,
        );
      }
      return await dispatchSessionRequest(request);
    } on InvalidProtocolBufferException catch (e) {
      return SourceFailed<Uint8List>(ProtocolViolationFailure('Malformed ${request.op}: ${e.message}'));
    } on FormatException catch (e) {
      return SourceFailed<Uint8List>(ProtocolViolationFailure('Malformed ${request.op}: ${e.message}'));
    }
  }

  Future<SourceOutcome<Uint8List>> openSession({
    required String sourceId,
    required String? userAgent,
    required ReverseRequest request,
  }) async {
    final SourceIdentity? source = resolveSource(request.packageId, sourceId);
    if (source == null) {
      return SourceFailed<Uint8List>(
        CapabilityUnavailableFailure(request.op, 'Package may not open a browser session for that source'),
      );
    }
    final BrowserOutcome<BrowserSession> opened = await port.openSession(
      BrowserSessionRequest(source: source, generation: request.generation, userAgent: userAgent),
      cancel: request.cancel,
    );
    if (opened case BrowserCompleted<BrowserSession>(value: final BrowserSession session)) {
      if (isFenced(request.generation)) {
        await closeOwned(session, 'late open');
        return SourceFailed<Uint8List>(CancelledFailure('Generation ${request.generation} is fenced'));
      }
      _sessions[session.id] = _SessionEntry(session, request.packageId);
    }
    return BrowserRpcCodec.mapOutcome(opened, BrowserRpcCodec.encodeOpen);
  }

  Future<SourceOutcome<Uint8List>> dispatchSessionRequest(ReverseRequest request) async {
    Future<SourceOutcome<Uint8List>> withSession(
      String sessionId,
      FutureOr<SourceOutcome<Uint8List>> Function(_SessionEntry entry) body,
    ) async {
      if (sessionId.isEmpty) throw const FormatException('Missing session');
      final _SessionEntry? entry = _sessions[sessionId];
      if (entry == null || entry.packageId != request.packageId || entry.session.generation != request.generation) {
        return SourceFailed<Uint8List>(CancelledFailure('Unknown or foreign browser session $sessionId'));
      }
      return body(entry);
    }

    switch (request.op) {
      case 'host.browser.load':
        final ({Map<String, String> headers, String session, Uri uri}) req = BrowserRpcCodec.decodeLoadRequest(
          request.payload,
        );
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapOutcome(
            await e.session.loadUrl(req.uri, headers: req.headers, cancel: request.cancel),
            BrowserRpcCodec.encodePage,
          ),
        );
      case 'host.browser.loadData':
        final ({Uri baseUrl, String html, String session}) req = BrowserRpcCodec.decodeLoadDataRequest(request.payload);
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapOutcome(
            await e.session.loadData(req.html, baseUrl: req.baseUrl, cancel: request.cancel),
            BrowserRpcCodec.encodePage,
          ),
        );
      case 'host.browser.evaluate':
        final pb.HostBrowserEvaluateRequest req = BrowserRpcCodec.decodeEvaluateRequest(request.payload);
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapEvaluateOutcome(
            await e.session.evaluate(req.script, cancel: request.cancel),
          ),
        );
      case 'host.browser.setMessageHandler':
        final pb.HostBrowserSetMessageHandlerRequest req = BrowserRpcCodec.decodeSetMessageHandlerRequest(
          request.payload,
        );
        if (req.enabled && emitEvent == null) {
          return const SourceFailed<Uint8List>(
            CapabilityUnavailableFailure(
              'host.browser.setMessageHandler',
              'No worker event sink configured to deliver browser messages',
            ),
          );
        }
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapOutcome(
            await e.session.setMessageHandler(
              req.name,
              req.enabled ? createMessageSink(e.session.id, req.name, request.generation) : null,
            ),
            BrowserRpcCodec.encodeEmpty,
          ),
        );
      case 'host.browser.getCookies':
        final ({String session, Uri uri}) req = BrowserRpcCodec.decodeGetCookiesRequest(request.payload);
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapOutcome(
            await e.session.getCookies(req.uri, cancel: request.cancel),
            BrowserRpcCodec.encodeCookies,
          ),
        );
      case 'host.browser.setCookie':
        final ({BrowserCookie cookie, String session, Uri uri}) req = BrowserRpcCodec.decodeSetCookieRequest(
          request.payload,
        );
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapOutcome(
            await e.session.setCookie(req.uri, req.cookie, cancel: request.cancel),
            BrowserRpcCodec.encodeEmpty,
          ),
        );
      case 'host.browser.setUserAgent':
        final pb.HostBrowserSetUserAgentRequest req = BrowserRpcCodec.decodeSetUserAgentRequest(request.payload);
        return withSession(
          req.session,
          (_SessionEntry e) async => BrowserRpcCodec.mapOutcome(
            await e.session.setUserAgent(req.userAgent, cancel: request.cancel),
            BrowserRpcCodec.encodeEmpty,
          ),
        );
      case 'host.browser.show':
        final pb.HostBrowserSessionRequest req = BrowserRpcCodec.decodeSessionRequest(request.payload);
        return withSession(req.session, (_SessionEntry e) async {
          final Duration? timeout = request.interactionTimeout ?? interactionTimeout;
          if (timeout == null) {
            return SourceFailed<Uint8List>(
              CapabilityUnavailableFailure(request.op, 'No interaction timeout is configured'),
            );
          }
          return showInteraction(e, timeout, request);
        });
      case 'host.browser.endInteraction':
        final pb.HostBrowserSessionRequest req = BrowserRpcCodec.decodeSessionRequest(request.payload);
        return withSession(req.session, endInteraction);
      case 'host.browser.close':
        final pb.HostBrowserSessionRequest req = BrowserRpcCodec.decodeSessionRequest(request.payload);
        return withSession(
          req.session,
          (_SessionEntry e) async {
            _sessions.remove(e.session.id);
            return BrowserRpcCodec.mapOutcome(await e.session.close(), BrowserRpcCodec.encodeEmpty);
          },
        );
      default:
        return SourceFailed<Uint8List>(CapabilityUnavailableFailure(request.op, 'Unknown browser operation'));
    }
  }

  Future<SourceOutcome<Uint8List>> showInteraction(
    _SessionEntry entry,
    Duration timeout,
    ReverseRequest request,
  ) async {
    final completion = Completer<void>();
    entry.completions.add(completion);
    try {
      return BrowserRpcCodec.mapOutcome(
        await showBrowserInteraction(
          entry.session,
          timeout: timeout,
          completion: completion.future,
          cancel: request.cancel,
        ),
        BrowserRpcCodec.encodeShow,
      );
    } finally {
      entry.completions.remove(completion);
    }
  }

  SourceOutcome<Uint8List> endInteraction(_SessionEntry entry) {
    if (entry.completions.isEmpty) {
      return SourceFailed<Uint8List>(CancelledFailure('No interaction is shown in session ${entry.session.id}'));
    }
    for (final Completer<void> c in entry.completions.toList()) {
      if (!c.isCompleted) c.complete();
    }
    return SourceSuccess<Uint8List>(emptyProtoBytes);
  }

  void Function(String message)? createMessageSink(String session, String name, int generation) {
    final WorkerEventSink? sink = emitEvent;
    if (sink == null) return null;
    return (String message) {
      if (isFenced(generation)) return;
      sink(
        messageOp,
        BrowserRpcCodec.encodeMessageEvent(session: session, name: name, message: message),
        generation: generation,
      );
    };
  }

  Future<void> closeOwned(BrowserSession session, String why) async {
    _sessions.remove(session.id);
    final BrowserOutcome<void> outcome = await session.close();
    if (outcome is BrowserCompleted<void>) return;
    onLog?.call('[browser] closing session ${session.id} of ${session.source} ($why) did not complete: $outcome');
  }

  Future<void> fence(int validFrom) async {
    if (validFrom > _validFrom) _validFrom = validFrom;
    final stale = <BrowserSession>[
      for (final _SessionEntry e in _sessions.values)
        if (e.session.generation < _validFrom) e.session,
    ];
    await Future.wait(<Future<void>>[
      for (final BrowserSession s in stale) closeOwned(s, 'generation ${s.generation} fenced'),
    ]);
  }

  Future<void> close() async {
    _closed = true;
    await closeAll();
  }

  Future<void> closeAll() async {
    final sessions = <BrowserSession>[for (final _SessionEntry e in _sessions.values) e.session];
    _sessions.clear();
    await Future.wait(<Future<void>>[for (final BrowserSession s in sessions) closeOwned(s, 'bridge closed')]);
  }
}

final class _SessionEntry {
  _SessionEntry(this.session, this.packageId);

  final BrowserSession session;
  final String? packageId;
  final Set<Completer<void>> completions = <Completer<void>>{};
}
