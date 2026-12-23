import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/src/promise_bridge.dart';
import 'package:unisource_api/unisource_api.dart';

/// Reads [response]'s body, failing with a [HostCallError] once it exceeds
/// [maxBytes] (a declared `Content-Length` above it cancels the stream and
/// fails before reading).
///
/// When [timeout] or [cancel] fires, the underlying stream subscription is
/// cancelled promptly so the HTTP socket is never leaked.
Future<Uint8List> readBoundedBody(
  http.StreamedResponse response,
  int maxBytes, {
  required String url,
  Duration? timeout,
  CancellationToken? cancel,
}) async {
  final int? declared = response.contentLength;
  if (declared != null && declared > maxBytes) {
    await _cancelStream(response.stream);
    throw _tooLarge(maxBytes, url);
  }
  if (cancel != null && cancel.isCancelled) {
    await _cancelStream(response.stream);
    throw _cancelled(cancel.reason, url);
  }
  final builder = BytesBuilder(copy: false);
  final done = Completer<Uint8List>();
  StreamSubscription<List<int>>? sub;
  Timer? timer;
  CancellationRegistration? cancelReg;
  var finished = false;
  var pendingCancelSub = false;

  void finishError(Object error, [StackTrace? stackTrace]) {
    if (finished) return;
    finished = true;
    timer?.cancel();
    cancelReg?.cancel();
    final activeSub = sub;
    if (activeSub != null) {
      unawaited(activeSub.cancel());
    } else {
      pendingCancelSub = true;
    }
    if (!done.isCompleted) done.completeError(error, stackTrace);
  }

  sub = response.stream.listen(
    (List<int> chunk) {
      if (finished) return;
      if (builder.length + chunk.length > maxBytes) {
        finishError(_tooLarge(maxBytes, url));
        return;
      }
      builder.add(chunk);
    },
    onError: (Object e, StackTrace st) {
      if (finished) return;
      finished = true;
      timer?.cancel();
      cancelReg?.cancel();
      if (!done.isCompleted) done.completeError(e, st);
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
  if (pendingCancelSub) {
    unawaited(sub.cancel());
  }

  if (!finished && timeout != null) {
    timer = Timer(timeout, () {
      finishError(TimeoutException('Response body timed out after $timeout', timeout));
    });
  }
  if (!finished && cancel != null) {
    cancelReg = cancel.addListener(() {
      finishError(_cancelled(cancel.reason, url));
    });
  }
  return done.future;
}

Future<void> _cancelStream(Stream<List<int>> stream) async {
  try {
    await stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
  } on Object {
    // Best-effort cleanup of an already-closing or single-subscription stream.
  }
}

HostCallError _tooLarge(int maxBytes, String url) => HostCallError(
  '[resource-limit] Response body exceeds $maxBytes bytes (the source JS memory limit)',
  details: <String, Object?>{'url': url, 'maxBytes': maxBytes},
);

HostCallError _cancelled(String? reason, String url) => HostCallError(
  '[cancelled] ${reason ?? 'Response body read cancelled'}',
  details: <String, Object?>{'url': url},
);
