import 'dart:typed_data';

import 'package:source_runtime/src/backends/proto/worker_rpc.pb.dart' as pb;
import 'package:source_runtime/src/backends/protocol.dart';
import 'package:source_runtime/src/contracts/browser_port.dart';
import 'package:source_runtime/src/contracts/outcome.dart';

/// Stateless Protobuf codec and outcome mapper for KTD4 `host.browser.*`
/// reverse RPC messages.
abstract final class BrowserRpcCodec {
  static pb.HostBrowserOpenRequest decodeOpenRequest(Uint8List payload) {
    final req = pb.HostBrowserOpenRequest.fromBuffer(payload);
    if (req.sourceId.isEmpty) throw const FormatException('Missing sourceId');
    return req;
  }

  static ({String session, Uri uri, Map<String, String> headers}) decodeLoadRequest(Uint8List payload) {
    final req = pb.HostBrowserLoadRequest.fromBuffer(payload);
    if (req.url.isEmpty) throw const FormatException('Missing url');
    return (session: req.session, uri: Uri.parse(req.url), headers: req.headers);
  }

  static ({String session, String html, Uri baseUrl}) decodeLoadDataRequest(Uint8List payload) {
    final req = pb.HostBrowserLoadDataRequest.fromBuffer(payload);
    if (req.baseUrl.isEmpty) throw const FormatException('Missing baseUrl');
    return (session: req.session, html: req.html, baseUrl: Uri.parse(req.baseUrl));
  }

  static pb.HostBrowserEvaluateRequest decodeEvaluateRequest(Uint8List payload) =>
      pb.HostBrowserEvaluateRequest.fromBuffer(payload);

  static pb.HostBrowserSetMessageHandlerRequest decodeSetMessageHandlerRequest(Uint8List payload) =>
      pb.HostBrowserSetMessageHandlerRequest.fromBuffer(payload);

  static ({String session, Uri uri}) decodeGetCookiesRequest(Uint8List payload) {
    final req = pb.HostBrowserGetCookiesRequest.fromBuffer(payload);
    return (session: req.session, uri: Uri.parse(req.url));
  }

  static ({String session, Uri uri, BrowserCookie cookie}) decodeSetCookieRequest(Uint8List payload) {
    final req = pb.HostBrowserSetCookieRequest.fromBuffer(payload);
    if (!req.hasCookie() || req.cookie.name.isEmpty) throw const FormatException('Missing cookie');
    return (session: req.session, uri: Uri.parse(req.url), cookie: browserCookieFromProto(req.cookie));
  }

  static pb.HostBrowserSetUserAgentRequest decodeSetUserAgentRequest(Uint8List payload) =>
      pb.HostBrowserSetUserAgentRequest.fromBuffer(payload);

  static pb.HostBrowserSessionRequest decodeSessionRequest(Uint8List payload) =>
      pb.HostBrowserSessionRequest.fromBuffer(payload);

  static Uint8List encodeOpen(BrowserSession session) =>
      pb.HostBrowserOpenResponse(session: session.id).writeToBuffer();

  static Uint8List encodePage(BrowserPage page) =>
      pb.HostBrowserPageResponse(finalUrl: page.finalUrl.toString(), status: page.statusCode).writeToBuffer();

  static Uint8List encodeCookies(List<BrowserCookie> cookies) => pb.HostBrowserCookiesResponse(
    cookies: <pb.BrowserCookie>[for (final BrowserCookie c in cookies) browserCookieToProto(c)],
  ).writeToBuffer();

  static Uint8List encodeShow(BrowserInteractionEnd end) =>
      pb.HostBrowserShowResponse(outcome: end.wire).writeToBuffer();

  static Uint8List encodeMessageEvent({
    required String session,
    required String name,
    required String message,
  }) => pb.HostBrowserMessageEvent(session: session, name: name, message: message).writeToBuffer();

  static Uint8List encodeEmpty(void _) => emptyProtoBytes;

  static SourceOutcome<Uint8List> mapEvaluateOutcome(BrowserOutcome<String> outcome) => switch (outcome) {
    BrowserScriptError<String>(:final String message) => SourceSuccess<Uint8List>(
      pb.HostBrowserEvaluateResponse(result: 'null', scriptError: message).writeToBuffer(),
    ),
    _ => mapOutcome(outcome, (String r) => pb.HostBrowserEvaluateResponse(result: r).writeToBuffer()),
  };

  static SourceOutcome<Uint8List> mapOutcome<T>(
    BrowserOutcome<T> outcome,
    Uint8List Function(T value) onValue,
  ) => switch (outcome) {
    BrowserCompleted<T>(:final T value) => SourceSuccess<Uint8List>(onValue(value)),
    BrowserCancelled<T>(:final String reason) => SourceFailed<Uint8List>(CancelledFailure(reason)),
    BrowserInteractionRequired<T>(:final String reason) => SourceFailed<Uint8List>(InteractionRequiredFailure(reason)),
    BrowserCapabilityUnavailable<T>(:final String operation, :final String reason) => SourceFailed<Uint8List>(
      CapabilityUnavailableFailure(operation, reason),
    ),
    BrowserNavigationFailed<T>(:final Uri url, :final String reason) => SourceFailed<Uint8List>(
      SourceErrorFailure('Navigation to $url failed: $reason'),
    ),
    BrowserScriptError<T>(:final String message) => SourceFailed<Uint8List>(
      SourceErrorFailure('Script error: $message'),
    ),
  };
}
