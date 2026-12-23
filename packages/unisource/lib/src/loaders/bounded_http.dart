import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:unisource_api/unisource_api.dart';

/// Default byte cap for catalog and artifact HTTP downloads (64 MiB).
const int defaultMaxDownloadBytes = 64 * 1024 * 1024;

/// Default overall request + body timeout for catalog and artifact downloads.
const Duration defaultDownloadTimeout = Duration(seconds: 30);

/// Returns `true` when [uri] uses `http` or `https` and carries a non-empty host.
bool isAllowedHttpUri(Uri uri) => (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty;

/// Throws [BoundedHttpException] when [uri] is not an allowed `http`/`https` URL.
void requireAllowedHttpUri(Uri uri) {
  if (!isAllowedHttpUri(uri)) {
    throw BoundedHttpException('Disallowed URL "$uri": only http and https URLs with a host are permitted');
  }
}

/// Exception raised when a bounded HTTP request violates scheme, size, timeout,
/// or cancellation constraints.
final class BoundedHttpException implements Exception {
  const BoundedHttpException(this.message, {this.isCancellation = false, this.isTimeout = false});

  final String message;
  final bool isCancellation;
  final bool isTimeout;

  @override
  String toString() => 'BoundedHttpException: $message';
}

/// Performs a bounded `GET` request to [uri] enforcing:
/// - `http`/`https` scheme with a non-empty host;
/// - [maxBytes] cap checked both against `Content-Length` up front and mid-stream;
/// - overall [timeout] across headers and body streaming;
/// - cooperative [cancel] support with prompt stream teardown.
Future<SourceOutcome<Uint8List>> boundedHttpGet(
  Uri uri, {
  http.Client? client,
  int maxBytes = defaultMaxDownloadBytes,
  Duration timeout = defaultDownloadTimeout,
  CancellationToken? cancel,
  String label = 'Download',
}) async {
  assert(maxBytes > 0, 'maxBytes must be positive');
  if (cancel != null && cancel.isCancelled) {
    return SourceFailed<Uint8List>(CancelledFailure(cancel.reason ?? 'cancelled'));
  }
  if (!isAllowedHttpUri(uri)) {
    return SourceFailed<Uint8List>(
      SourceErrorFailure('$label of $uri rejected: only http and https URLs with a host are allowed'),
    );
  }
  final ownsClient = client == null;
  final http.Client effectiveClient = client ?? http.Client();
  final watch = Stopwatch()..start();
  try {
    final request = http.Request('GET', uri);
    final http.StreamedResponse response = await _sendWithTimeoutAndCancel(
      effectiveClient,
      request,
      timeout: timeout,
      cancel: cancel,
      label: label,
    );
    if (cancel != null && cancel.isCancelled) {
      await _cancelStream(response.stream);
      return SourceFailed<Uint8List>(CancelledFailure(cancel.reason ?? 'cancelled'));
    }
    if (response.statusCode != 200) {
      await _cancelStream(response.stream);
      return SourceFailed<Uint8List>(SourceErrorFailure('$label of $uri failed: HTTP ${response.statusCode}'));
    }
    final int? declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      await _cancelStream(response.stream);
      return SourceFailed<Uint8List>(
        SourceErrorFailure('$label of $uri exceeded size limit ($declared > $maxBytes bytes)'),
      );
    }
    final Duration remaining = timeout - watch.elapsed;
    if (remaining <= Duration.zero) {
      await _cancelStream(response.stream);
      return SourceFailed<Uint8List>(TimeoutFailure('$label of $uri timed out after $timeout'));
    }
    final Uint8List bytes = await _readStreamBounded(
      response.stream,
      uri: uri,
      maxBytes: maxBytes,
      timeout: remaining,
      totalTimeout: timeout,
      cancel: cancel,
      label: label,
    );
    return SourceSuccess<Uint8List>(bytes);
  } on BoundedHttpException catch (e) {
    if (e.isCancellation) return SourceFailed<Uint8List>(CancelledFailure(e.message));
    if (e.isTimeout) return SourceFailed<Uint8List>(TimeoutFailure(e.message));
    return SourceFailed<Uint8List>(SourceErrorFailure(e.message));
  } on TimeoutException {
    return SourceFailed<Uint8List>(TimeoutFailure('$label of $uri timed out after $timeout'));
  } on Exception catch (e) {
    if (cancel != null && cancel.isCancelled) {
      return SourceFailed<Uint8List>(CancelledFailure(cancel.reason ?? 'cancelled'));
    }
    return SourceFailed<Uint8List>(SourceErrorFailure('$label of $uri failed: $e'));
  } finally {
    if (ownsClient) effectiveClient.close();
  }
}

/// An [http.Client] wrapper that enforces `http`/`https` scheme validation,
/// a streaming response byte cap, and an overall request + body timeout on
/// every request sent through an underlying provider.
final class BoundedHttpClient extends http.BaseClient {
  BoundedHttpClient(
    this._inner, {
    this.maxBytes = defaultMaxDownloadBytes,
    this.timeout = defaultDownloadTimeout,
    this.closeInner = false,
  }) : assert(maxBytes > 0, 'maxBytes must be positive');

  final http.Client _inner;
  final int maxBytes;
  final Duration timeout;
  final bool closeInner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requireAllowedHttpUri(request.url);
    final watch = Stopwatch()..start();
    final Future<http.StreamedResponse> sendFuture = _inner.send(request);
    final http.StreamedResponse response;
    try {
      response = await sendFuture.timeout(timeout);
    } on TimeoutException {
      unawaited(
        sendFuture.then(
          (http.StreamedResponse r) => _cancelStream(r.stream),
          onError: (Object _, StackTrace _) {},
        ),
      );
      throw BoundedHttpException('Request to ${request.url} timed out after $timeout', isTimeout: true);
    }
    final int? declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      await _cancelStream(response.stream);
      throw BoundedHttpException(
        'Response from ${request.url} exceeded size limit ($declared > $maxBytes bytes)',
      );
    }
    final Duration remaining = timeout - watch.elapsed;
    if (remaining <= Duration.zero) {
      await _cancelStream(response.stream);
      throw BoundedHttpException('Request to ${request.url} timed out after $timeout', isTimeout: true);
    }
    final http.ByteStream bounded = _boundedByteStream(
      response.stream,
      url: request.url,
      maxBytes: maxBytes,
      timeout: remaining,
    );
    return http.StreamedResponse(
      bounded,
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() {
    if (closeInner) _inner.close();
    super.close();
  }
}

Future<http.StreamedResponse> _sendWithTimeoutAndCancel(
  http.Client client,
  http.BaseRequest request, {
  required Duration timeout,
  required CancellationToken? cancel,
  required String label,
}) {
  final done = Completer<http.StreamedResponse>();
  var settled = false;
  Timer? timer;
  CancellationRegistration? cancelReg;

  final Future<http.StreamedResponse> sendFuture = client.send(request);

  void fail(Object error, [StackTrace? stackTrace]) {
    if (settled) return;
    settled = true;
    timer?.cancel();
    cancelReg?.cancel();
    if (!done.isCompleted) done.completeError(error, stackTrace);
  }

  timer = Timer(timeout, () {
    fail(BoundedHttpException('$label of ${request.url} timed out after $timeout', isTimeout: true));
  });
  if (cancel != null) {
    cancelReg = cancel.addListener(() {
      fail(BoundedHttpException(cancel.reason ?? 'cancelled', isCancellation: true));
    });
  }

  unawaited(
    sendFuture.then(
      (http.StreamedResponse response) {
        if (settled) {
          unawaited(_cancelStream(response.stream));
          return;
        }
        settled = true;
        timer?.cancel();
        cancelReg?.cancel();
        if (!done.isCompleted) done.complete(response);
      },
      onError: (Object error, StackTrace stackTrace) {
        fail(error, stackTrace);
      },
    ),
  );

  return done.future;
}

Future<Uint8List> _readStreamBounded(
  Stream<List<int>> stream, {
  required Uri uri,
  required int maxBytes,
  required Duration timeout,
  required Duration totalTimeout,
  required CancellationToken? cancel,
  required String label,
}) {
  final builder = BytesBuilder(copy: false);
  final done = Completer<Uint8List>();
  StreamSubscription<List<int>>? sub;
  Timer? timer;
  CancellationRegistration? cancelReg;
  var finished = false;

  void finishError(Object error, [StackTrace? stackTrace]) {
    if (finished) return;
    finished = true;
    timer?.cancel();
    cancelReg?.cancel();
    final current = sub;
    sub = null;
    if (current != null) unawaited(current.cancel());
    if (!done.isCompleted) done.completeError(error, stackTrace);
  }

  final StreamSubscription<List<int>> subscription = stream.listen(
    (List<int> chunk) {
      if (finished) return;
      if (builder.length + chunk.length > maxBytes) {
        finishError(BoundedHttpException('$label of $uri exceeded size limit ($maxBytes bytes)'));
        return;
      }
      builder.add(chunk);
    },
    onError: (Object error, StackTrace stackTrace) {
      if (finished) return;
      finished = true;
      timer?.cancel();
      cancelReg?.cancel();
      if (!done.isCompleted) done.completeError(error, stackTrace);
    },
    onDone: () {
      if (finished) return;
      finished = true;
      timer?.cancel();
      cancelReg?.cancel();
      if (!done.isCompleted) done.complete(builder.takeBytes());
    },
    cancelOnError: true,
  );

  if (finished) {
    unawaited(subscription.cancel());
  } else {
    sub = subscription;
    timer = Timer(timeout, () {
      finishError(BoundedHttpException('$label of $uri timed out after $totalTimeout', isTimeout: true));
    });
    if (cancel != null) {
      cancelReg = cancel.addListener(() {
        finishError(BoundedHttpException(cancel.reason ?? 'cancelled', isCancellation: true));
      });
    }
  }

  return done.future;
}

http.ByteStream _boundedByteStream(
  Stream<List<int>> source, {
  required Uri url,
  required int maxBytes,
  required Duration timeout,
}) {
  late final StreamController<List<int>> controller;
  StreamSubscription<List<int>>? sub;
  Timer? timer;
  var totalBytes = 0;
  var closed = false;

  void fail(Object error, [StackTrace? stackTrace]) {
    if (closed) return;
    closed = true;
    timer?.cancel();
    final current = sub;
    sub = null;
    if (current != null) unawaited(current.cancel());
    if (!controller.isClosed) {
      controller.addError(error, stackTrace);
      unawaited(controller.close());
    }
  }

  controller = StreamController<List<int>>(
    onListen: () {
      timer = Timer(timeout, () {
        fail(BoundedHttpException('Response body from $url timed out after $timeout', isTimeout: true));
      });
      final StreamSubscription<List<int>> subscription = source.listen(
        (List<int> chunk) {
          if (closed) return;
          totalBytes += chunk.length;
          if (totalBytes > maxBytes) {
            fail(BoundedHttpException('Response body from $url exceeded size limit ($maxBytes bytes)'));
            return;
          }
          controller.add(chunk);
        },
        onError: (Object error, StackTrace stackTrace) {
          fail(error, stackTrace);
        },
        onDone: () {
          if (closed) return;
          closed = true;
          timer?.cancel();
          sub = null;
          if (!controller.isClosed) unawaited(controller.close());
        },
        cancelOnError: true,
      );
      if (closed) {
        unawaited(subscription.cancel());
      } else {
        sub = subscription;
      }
    },
    onPause: () => sub?.pause(),
    onResume: () => sub?.resume(),
    onCancel: () {
      closed = true;
      timer?.cancel();
      final current = sub;
      sub = null;
      return current?.cancel();
    },
  );
  return http.ByteStream(controller.stream);
}

Future<void> _cancelStream(Stream<List<int>> stream) async {
  try {
    await stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
  } on Object {
    // Best-effort cleanup of an already-closing or single-subscription stream.
  }
}
