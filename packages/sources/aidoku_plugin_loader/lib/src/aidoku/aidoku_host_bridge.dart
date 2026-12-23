import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_isolate_exited_exception.dart';
import 'package:aidoku_plugin_loader/src/aidoku/aidoku_user_agent.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_isolate.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_semaphore_io.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_shared_state_io.dart';
import 'package:http/http.dart' as http;

/// Watches the WASM isolate's exit and error notifications.
final class AidokuIsolateExit {
  AidokuIsolateExit() {
    port.handler = (Object? message) {
      if (message is List && message.isNotEmpty) {
        // onError: [error, stackTrace] as strings.
        _error ??= '${message.first}';
        return;
      }
      // onExit: null.
      close();
    };
  }

  /// Fails pending and future [race] calls immediately while keeping [port]
  /// open until the isolate actually reports `onExit`.
  void failPendingCalls() {
    if (!_callsFailed.isCompleted) _callsFailed.complete();
  }

  /// Treats the isolate as gone from now on and closes the exit port.
  void close() {
    port.close();
    if (!_callsFailed.isCompleted) _callsFailed.complete();
    if (!_exited.isCompleted) _exited.complete();
  }

  final RawReceivePort port = RawReceivePort();
  final Completer<void> _callsFailed = Completer<void>();
  final Completer<void> _exited = Completer<void>();
  String? _error;

  bool get isExited => _exited.isCompleted;
  Future<void> get exited => _exited.future;

  /// Waits for the first message on [reply], or fails with
  /// [AidokuIsolateExitedException] once the isolate has exited or disposal
  /// begins. Closes [reply] either way.
  ///
  /// Returns `dynamic`, like `ReceivePort.first`, so call sites keep their
  /// existing reply casts.
  Future<dynamic> race(ReceivePort reply, String operation) async {
    final Future<dynamic> first = reply.first;
    // The loser of the race must not surface as an unhandled error.
    first.ignore();
    try {
      return await Future.any(<Future<dynamic>>[
        first,
        _callsFailed.future.then<dynamic>(
          (_) => throw AidokuIsolateExitedException(operation, error: _error),
        ),
      ]);
    } finally {
      reply.close();
    }
  }
}

/// Host-side async handler for messages emitted by the Aidoku WASM isolate
/// (HTTP requests, sleeps, rate-limit updates, logs, and partial home results).
final class AidokuAsyncBridge {
  AidokuAsyncBridge({
    required this._semaphore,
    required this._sharedState,
    required this._httpClient,
    required this._onPartialResult,
    this._onLog,
  });

  final WasmSemaphore _semaphore;
  final WasmSharedState _sharedState;
  final http.Client _httpClient;
  final void Function(HomePartialResult) _onPartialResult;
  final void Function(String line)? _onLog;

  bool _disposed = false;
  final Completer<void> _disposeCompleter = Completer<void>();
  final Set<Timer> _activeTimers = <Timer>{};
  final Set<void Function()> _pendingWakeups = <void Function()>{};
  RateLimiter? _rateLimiter;

  static const int _maxHttpResponseBytes = 32 * 1024 * 1024;
  static const int _maxSleepSeconds = 30;
  static const List<String> _httpMethodNames = <String>['GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD'];

  /// Clamps a plugin-requested sleep duration (in seconds) into `[0, 30]`,
  /// treating non-finite or negative values as `0`.
  static int clampSleepSeconds(num seconds) {
    if (!seconds.isFinite || seconds <= 0) return 0;
    if (seconds >= _maxSleepSeconds) return _maxSleepSeconds;
    return seconds.toInt().clamp(0, _maxSleepSeconds);
  }

  /// Dispatches one message from the WASM isolate's async port.
  Future<void> handleMessage(Object? msg) async {
    try {
      if (msg is WasmHttpMsg) {
        await _handleHttpMsg(msg);
      } else if (msg is WasmSleepMsg) {
        await _handleSleepMsg(msg);
      } else if (msg is WasmLogMsg) {
        final line = msg.stackTrace.isEmpty ? '[wasm] ${msg.message}' : '[wasm] ${msg.message}\n${msg.stackTrace}';
        _onLog?.call(line);
      } else if (msg is WasmRateLimitMsg) {
        _rateLimiter = RateLimiter(
          RateLimitConfig(permits: msg.permits, periodMs: msg.periodMs),
        );
      } else if (msg is WasmPartialResultMsg) {
        final HomePartialResult? decoded = decodeHomePartialResultFromBytes(msg.data);
        if (decoded != null) _onPartialResult(decoded);
      }
    } on Object catch (e, st) {
      _onLog?.call('[wasm/async] unhandled error: $e\n$st');
    }
  }

  /// Aborts in-flight waits/HTTP reads immediately so the worker semaphore can
  /// be woken and native resources released after the isolate exits.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_disposeCompleter.isCompleted) _disposeCompleter.complete();
    for (final void Function() wakeup in _pendingWakeups.toList()) {
      wakeup();
    }
    _activeTimers.clear();
    _pendingWakeups.clear();
  }

  Future<void> _waitCancellable(Duration duration) {
    if (_disposed || duration <= Duration.zero) return Future<void>.value();
    final completer = Completer<void>();
    late final Timer timer;
    void finish() {
      _activeTimers.remove(timer);
      _pendingWakeups.remove(finish);
      if (timer.isActive) timer.cancel();
      if (!completer.isCompleted) completer.complete();
    }

    timer = Timer(duration, finish);
    _activeTimers.add(timer);
    _pendingWakeups.add(finish);
    return completer.future;
  }

  Future<void> _handleSleepMsg(WasmSleepMsg msg) async {
    try {
      final int seconds = clampSleepSeconds(msg.seconds);
      if (!_disposed && seconds > 0) {
        await _waitCancellable(Duration(seconds: seconds));
      }
    } finally {
      if (_disposed && !_sharedState.isDisposed) {
        _sharedState.writeError();
      }
      if (!_semaphore.isDisposed) {
        _semaphore.signal();
      }
    }
  }

  Future<void> _handleHttpMsg(WasmHttpMsg msg) async {
    try {
      if (_disposed) {
        _sharedState.writeError();
        return;
      }
      final Uri? uri = Uri.tryParse(msg.url);
      if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || !uri.hasAuthority || uri.host.isEmpty) {
        _sharedState.writeError();
        return;
      }
      final String methodStr = msg.method >= 0 && msg.method < _httpMethodNames.length
          ? _httpMethodNames[msg.method]
          : 'GET';
      final int timeoutSeconds = (msg.timeout.isFinite && msg.timeout > 0) ? msg.timeout.toInt().clamp(1, 300) : 30;
      final attemptTimeout = Duration(seconds: timeoutSeconds);

      const maxRetries = 3;
      for (var attempt = 0; attempt <= maxRetries; attempt++) {
        if (_disposed) {
          _sharedState.writeError();
          return;
        }
        // Enforce rate limiting before every attempt (first and retries).
        final RateLimiter? limiter = _rateLimiter;
        if (limiter != null) {
          final Duration wait = limiter.waitDuration();
          if (wait > Duration.zero) {
            await _waitCancellable(wait);
          }
          if (_disposed) {
            _sharedState.writeError();
            return;
          }
          limiter.recordRequest();
        }

        final request = http.Request(methodStr, uri);
        request.headers.addAll(msg.headers);
        // Aidoku's own host adds its WebView user agent when the source sets
        // none (WasmNet.swift, AidokuRunner.swift). Some sites (Weeb Central)
        // refuse the Dart client's default `Dart/<version> (dart:io)`.
        if (!request.headers.keys.any((String k) => k.toLowerCase() == 'user-agent')) {
          request.headers['User-Agent'] = aidokuDefaultUserAgent;
        }
        if (msg.body != null) {
          request.bodyBytes = Uint8List.fromList(msg.body!);
        }
        final elapsed = Stopwatch()..start();
        final Future<http.StreamedResponse> sendFuture = _httpClient.send(request).timeout(attemptTimeout);
        final http.StreamedResponse? maybeResponse = await Future.any<http.StreamedResponse?>(
          <Future<http.StreamedResponse?>>[
            sendFuture,
            _disposeCompleter.future.then((_) => null),
          ],
        );
        if (_disposed || maybeResponse == null) {
          unawaited(
            sendFuture.then(
              (http.StreamedResponse s) => s.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel(),
              onError: (Object _, StackTrace _) {},
            ),
          );
          _sharedState.writeError();
          return;
        }
        final http.StreamedResponse response = maybeResponse;
        final Duration remaining = attemptTimeout - elapsed.elapsed;
        final Uint8List body = await _readBoundedResponseBody(
          response,
          maxBytes: _maxHttpResponseBytes,
          timeout: remaining <= Duration.zero ? Duration.zero : remaining,
          abort: _disposeCompleter.future,
        );

        if (response.statusCode == 429 && attempt < maxRetries) {
          final int delayMs = _retryDelayMs(response.headers['retry-after'], attempt);
          await _waitCancellable(Duration(milliseconds: delayMs));
          continue;
        }

        // Collect response headers (lowercased keys for case-insensitive lookup).
        final respHeaders = <String, String>{};
        response.headers.forEach((String key, String value) {
          respHeaders[key.toLowerCase()] = value;
        });
        _sharedState.writeResponse(statusCode: response.statusCode, body: body, headers: respHeaders);
        return;
      }
    } on Object {
      if (!_sharedState.isDisposed) {
        _sharedState.writeError();
      }
    } finally {
      if (!_semaphore.isDisposed) {
        _semaphore.signal();
      }
    }
  }

  static Future<Uint8List> _readBoundedResponseBody(
    http.StreamedResponse response, {
    required int maxBytes,
    required Duration timeout,
    Future<void>? abort,
  }) async {
    Future<void> cancelStream() async {
      try {
        await response.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
      } on Object {
        // Best-effort stream cleanup.
      }
    }

    final int? declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      await cancelStream();
      throw FormatException('HTTP response exceeds $maxBytes bytes');
    }
    if (timeout <= Duration.zero) {
      await cancelStream();
      throw TimeoutException('HTTP response timed out');
    }
    final builder = BytesBuilder(copy: false);
    final done = Completer<Uint8List>();
    StreamSubscription<List<int>>? sub;
    var finished = false;
    var pendingCancelSub = false;
    Timer? timer;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (finished) return;
      finished = true;
      timer?.cancel();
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
          fail(FormatException('HTTP response exceeds $maxBytes bytes'));
          return;
        }
        builder.add(chunk);
      },
      onError: (Object e, StackTrace st) {
        if (finished) return;
        finished = true;
        timer?.cancel();
        if (!done.isCompleted) done.completeError(e, st);
      },
      onDone: () {
        if (finished) return;
        finished = true;
        timer?.cancel();
        if (!done.isCompleted) done.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    if (pendingCancelSub) {
      unawaited(sub.cancel());
    }
    if (!finished) {
      timer = Timer(timeout, () {
        fail(TimeoutException('HTTP response body timed out after $timeout', timeout));
      });
    }
    if (!finished && abort != null) {
      unawaited(
        abort.then((_) {
          fail(const AidokuIsolateExitedException('http'));
        }),
      );
    }
    return done.future;
  }

  /// Parse `Retry-After` header (integer seconds or HTTP-date) and return delay
  /// in milliseconds, falling back to exponential backoff: 1s, 2s, 4s.
  /// Uses exponential backoff as a floor so `Retry-After: 0` doesn't cause
  /// immediate retries. Clamped to 60 seconds max.
  static int _retryDelayMs(String? retryAfter, int attempt) {
    const maxDelayMs = 60000;
    final int backoffMs = (1000 * (1 << attempt)).clamp(0, maxDelayMs);
    if (retryAfter != null) {
      final int? seconds = int.tryParse(retryAfter);
      if (seconds != null) {
        final int headerMs = (seconds * 1000).clamp(0, maxDelayMs);
        return headerMs > backoffMs ? headerMs : backoffMs;
      }
      try {
        final DateTime date = HttpDate.parse(retryAfter);
        final int headerMs = date.difference(DateTime.now()).inMilliseconds.clamp(0, maxDelayMs);
        return headerMs > backoffMs ? headerMs : backoffMs;
      } on Object {
        // Fall through to exponential backoff.
      }
    }
    return backoffMs;
  }
}
