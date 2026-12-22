import 'dart:convert';
import 'dart:typed_data';

import 'package:d4rt/d4rt.dart';
import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';

/// Host-isolate HTTP exchange callback used by [MangayomiDartClient].
typedef DartHttpExchange = Future<Map<String, Object?>> Function(
  String method,
  String url,
  Map<String, String>? headers,
  Object? body,
  Map<String, Object?>? reqCopyWith,
);

/// Bridged `Client` instance used inside `d4rt` Dart extensions.
///
/// Every request is proxied to the host isolate's `MangayomiHttp` so capture
/// replay, session cookies, bounded bodies, scheme checks, and Cloudflare
/// bypass apply identically to Dart and JS extensions.
final class MangayomiDartClient {
  MangayomiDartClient(this._exchange, {this.reqCopyWith});

  final DartHttpExchange _exchange;
  final Map<String, Object?>? reqCopyWith;

  Future<http.Response> get(Uri url, {Map<String, String>? headers}) => _request('GET', url, headers: headers);

  Future<http.Response> head(Uri url, {Map<String, String>? headers}) => _request('HEAD', url, headers: headers);

  Future<http.Response> post(Uri url, {Map<String, String>? headers, Object? body, Encoding? encoding}) =>
      _request('POST', url, headers: headers, body: body);

  Future<http.Response> put(Uri url, {Map<String, String>? headers, Object? body, Encoding? encoding}) =>
      _request('PUT', url, headers: headers, body: body);

  Future<http.Response> delete(Uri url, {Map<String, String>? headers, Object? body, Encoding? encoding}) =>
      _request('DELETE', url, headers: headers, body: body);

  Future<http.Response> patch(Uri url, {Map<String, String>? headers, Object? body, Encoding? encoding}) =>
      _request('PATCH', url, headers: headers, body: body);

  Future<String> read(Uri url, {Map<String, String>? headers}) async => (await get(url, headers: headers)).body;

  Future<Uint8List> readBytes(Uri url, {Map<String, String>? headers}) async =>
      (await get(url, headers: headers)).bodyBytes;

  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    Object? body;
    if (request is http.Request) body = request.bodyBytes;
    final http.Response res = await _request(request.method, request.url, headers: request.headers, body: body);
    return http.StreamedResponse(
      Stream<List<int>>.value(res.bodyBytes),
      res.statusCode,
      contentLength: res.bodyBytes.length,
      request: res.request,
      headers: res.headers,
      isRedirect: res.isRedirect,
      persistentConnection: res.persistentConnection,
      reasonPhrase: res.reasonPhrase,
    );
  }

  void close() {}

  Future<http.Response> _request(String method, Uri url, {Map<String, String>? headers, Object? body}) async {
    final Map<String, Object?> wire = await _exchange(method, url.toString(), headers, body, reqCopyWith);
    final bytes = wire['bodyBytes'] is Uint8List
        ? wire['bodyBytes']! as Uint8List
        : Uint8List.fromList(utf8.encode(wire['body']?.toString() ?? ''));
    final respHeaders = <String, String>{
      for (final MapEntry<Object?, Object?> e
          in (wire['headers'] as Map<Object?, Object?>? ?? const <Object?, Object?>{}).entries)
        '${e.key}': '${e.value}',
    };
    final reqInfo = wire['request'] as Map<Object?, Object?>?;
    final Uri finalUrl = reqInfo?['url'] is String ? Uri.parse(reqInfo!['url']! as String) : url;
    final req = http.Request(method, finalUrl)
      ..headers.addAll(<String, String>{
        for (final MapEntry<Object?, Object?> e
            in (reqInfo?['headers'] as Map<Object?, Object?>? ?? const <Object?, Object?>{}).entries)
          '${e.key}': '${e.value}',
      });
    return http.Response.bytes(
      bytes,
      (wire['statusCode'] as num?)?.toInt() ?? 200,
      request: req,
      headers: respHeaders,
      isRedirect: wire['isRedirect'] == true,
      persistentConnection: wire['persistentConnection'] == true,
      reasonPhrase: wire['reasonPhrase']?.toString(),
    );
  }
}

/// Registers Mangayomi's HTTP classes (`Client`, `Response`, `BaseRequest`,
/// `Request`, `StreamedResponse`, `ByteStream`) into [interpreter].
void registerHttpBridges(D4rt interpreter, DartHttpExchange exchange) {
  Uri parseUri(Object? raw) {
    final Object? u = unwrapBridged(raw);
    if (u is Uri) return u;
    return Uri.parse(u?.toString() ?? '');
  }

  final clientBridge = BridgedClass(
    nativeType: MangayomiDartClient,
    name: 'Client',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) {
        Map<String, Object?>? copyWith;
        if (pos.length > 1) {
          final Object? second = argAt(pos, 1);
          if (second is String && second.trim().isNotEmpty) {
            final Object? decoded = jsonDecode(second);
            if (decoded is Map<Object?, Object?>) copyWith = Map<String, Object?>.from(decoded);
          } else if (second is Map<Object?, Object?>) {
            copyWith = Map<String, Object?>.from(second);
          }
        }
        return MangayomiDartClient(exchange, reqCopyWith: copyWith);
      },
    },
    methods: <String, BridgedMethodAdapter>{
      'get': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).get(parseUri(argAt(pos, 0)), headers: stringMapFrom(named['headers'])),
      'head': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).head(parseUri(argAt(pos, 0)), headers: stringMapFrom(named['headers'])),
      'post': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).post(
            parseUri(argAt(pos, 0)),
            headers: stringMapFrom(named['headers']),
            body: unwrapBridged(named['body']),
            encoding: unwrapBridged(named['encoding']) as Encoding?,
          ),
      'put': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).put(
            parseUri(argAt(pos, 0)),
            headers: stringMapFrom(named['headers']),
            body: unwrapBridged(named['body']),
            encoding: unwrapBridged(named['encoding']) as Encoding?,
          ),
      'delete': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).delete(
            parseUri(argAt(pos, 0)),
            headers: stringMapFrom(named['headers']),
            body: unwrapBridged(named['body']),
            encoding: unwrapBridged(named['encoding']) as Encoding?,
          ),
      'patch': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).patch(
            parseUri(argAt(pos, 0)),
            headers: stringMapFrom(named['headers']),
            body: unwrapBridged(named['body']),
            encoding: unwrapBridged(named['encoding']) as Encoding?,
          ),
      'read': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).read(parseUri(argAt(pos, 0)), headers: stringMapFrom(named['headers'])),
      'readBytes': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> named) =>
          (target as MangayomiDartClient).readBytes(parseUri(argAt(pos, 0)), headers: stringMapFrom(named['headers'])),
      'send': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MangayomiDartClient).send(argAt(pos, 0)! as http.BaseRequest),
      'close': (InterpreterVisitor _, Object target, List<Object?> _, Map<String, Object?> _) {
        (target as MangayomiDartClient).close();
        return null;
      },
    },
  );

  final responseBridge = BridgedClass(
    nativeType: http.Response,
    name: 'Response',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => http.Response(
        strArg(pos, 0),
        intArg(pos, 1, fallback: 200),
        headers: stringMapFrom(named['headers']),
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'body': (InterpreterVisitor? _, Object target) => (target as http.Response).body,
      'bodyBytes': (InterpreterVisitor? _, Object target) => (target as http.Response).bodyBytes,
      'statusCode': (InterpreterVisitor? _, Object target) => (target as http.Response).statusCode,
      'headers': (InterpreterVisitor? _, Object target) => (target as http.Response).headers,
      'request': (InterpreterVisitor? _, Object target) => (target as http.Response).request,
      'isRedirect': (InterpreterVisitor? _, Object target) => (target as http.Response).isRedirect,
      'persistentConnection': (InterpreterVisitor? _, Object target) => (target as http.Response).persistentConnection,
      'reasonPhrase': (InterpreterVisitor? _, Object target) => (target as http.Response).reasonPhrase,
      'contentLength': (InterpreterVisitor? _, Object target) => (target as http.Response).contentLength,
    },
  );

  final baseRequestBridge = BridgedClass(
    nativeType: http.BaseRequest,
    name: 'BaseRequest',
    nativeNames: const <String>['Request'],
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) =>
          http.Request(strArg(pos, 0, fallback: 'GET'), parseUri(argAt(pos, 1))),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'contentLength': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).contentLength,
      'headers': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).headers,
      'url': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).url,
      'persistentConnection': (InterpreterVisitor? _, Object target) =>
          (target as http.BaseRequest).persistentConnection,
      'method': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).method,
      'followRedirects': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).followRedirects,
      'maxRedirects': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).maxRedirects,
      'finalized': (InterpreterVisitor? _, Object target) => (target as http.BaseRequest).finalized,
    },
  );

  final streamedResponseBridge = BridgedClass(
    nativeType: http.StreamedResponse,
    name: 'StreamedResponse',
    getters: <String, BridgedInstanceGetterAdapter>{
      'stream': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).stream,
      'statusCode': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).statusCode,
      'headers': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).headers,
      'request': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).request,
      'isRedirect': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).isRedirect,
      'persistentConnection': (InterpreterVisitor? _, Object target) =>
          (target as http.StreamedResponse).persistentConnection,
      'reasonPhrase': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).reasonPhrase,
      'contentLength': (InterpreterVisitor? _, Object target) => (target as http.StreamedResponse).contentLength,
    },
  );

  final byteStreamBridge = BridgedClass(
    nativeType: http.ByteStream,
    name: 'ByteStream',
    methods: <String, BridgedMethodAdapter>{
      'bytesToString': (InterpreterVisitor _, Object target, List<Object?> _, Map<String, Object?> _) =>
          (target as http.ByteStream).bytesToString(),
      'toBytes': (InterpreterVisitor _, Object target, List<Object?> _, Map<String, Object?> _) =>
          (target as http.ByteStream).toBytes(),
    },
  );

  interpreter
    ..registerBridgedClass(clientBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(responseBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(baseRequestBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(streamedResponseBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(byteStreamBridge, mangayomiBridgeLibrary);
}
