import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/source_list/source_entry.dart';
import 'package:aidoku_plugin_loader/src/source_list/source_list.dart';
import 'package:http/http.dart' as http;

const Duration _kTimeout = Duration(seconds: 15);
const int _kDefaultMaxResponseBytes = 64 * 1024 * 1024;

class SourceListManager {
  SourceListManager({
    List<String> initialUrls = const <String>[],
    http.Client? httpClient,
    this.maxResponseBytes = _kDefaultMaxResponseBytes,
  }) : _urls = List<String>.of(initialUrls),
       _client = httpClient ?? http.Client();

  final List<String> _urls;
  final http.Client _client;

  /// Maximum permitted response body size in bytes.
  final int maxResponseBytes;

  List<String> get sourceListUrls => List<String>.unmodifiable(_urls);

  /// Adds [url] to the list. No-op if already present.
  void addSourceList(String url) {
    if (!_urls.contains(url)) _urls.add(url);
  }

  /// Removes [url] from the list. No-op if not present.
  void removeSourceList(String url) => _urls.remove(url);

  /// Fetches and parses a single source list from [url].
  ///
  /// Enforces `http`/`https` schemes, timeout, and streaming byte cap.
  /// Throws on network or parse errors. Returns a non-200 status as a
  /// [SourceListFetchException].
  Future<RemoteSourceList> fetchRemoteSourceList(String url) async {
    final Uri uri = Uri.parse(url);
    if ((uri.scheme != 'http' && uri.scheme != 'https') || !uri.hasAuthority || uri.host.isEmpty) {
      throw FormatException('Only http and https source list URLs are allowed: $url');
    }
    final elapsed = Stopwatch()..start();
    final http.StreamedResponse response = await _client.send(http.Request('GET', uri)).timeout(_kTimeout);
    if (response.statusCode != 200) {
      await _cancelStream(response.stream);
      throw SourceListFetchException(url: url, statusCode: response.statusCode);
    }
    final Duration remaining = _kTimeout - elapsed.elapsed;
    final Uint8List bodyBytes = await _readBoundedBytes(
      response,
      maxBytes: maxResponseBytes,
      timeout: remaining <= Duration.zero ? Duration.zero : remaining,
    );

    final json = jsonDecode(utf8.decode(bodyBytes)) as Map<String, dynamic>;
    final String name = json['name'] as String? ?? '';
    final List<dynamic> rawSources = json['sources'] as List<dynamic>? ?? const <dynamic>[];
    final List<SourceEntry> sources = rawSources.map((e) => SourceEntry.fromJson(e as Map<String, dynamic>)).toList();

    return RemoteSourceList(url: url, name: name, sources: sources);
  }

  static Future<void> _cancelStream(Stream<List<int>> stream) async {
    try {
      await stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
    } on Object {
      // Best-effort stream cleanup.
    }
  }

  static Future<Uint8List> _readBoundedBytes(
    http.StreamedResponse response, {
    required int maxBytes,
    required Duration timeout,
  }) async {
    final int? declared = response.contentLength;
    if (declared != null && declared > maxBytes) {
      await _cancelStream(response.stream);
      throw FormatException('Source list response exceeds $maxBytes bytes');
    }
    if (timeout <= Duration.zero) {
      await _cancelStream(response.stream);
      throw TimeoutException('Source list response timed out');
    }
    final builder = BytesBuilder(copy: false);
    final done = Completer<Uint8List>();
    late final StreamSubscription<List<int>> sub;
    var finished = false;
    late final Timer timer;

    void fail(Object error, [StackTrace? stackTrace]) {
      if (finished) return;
      finished = true;
      timer.cancel();
      unawaited(sub.cancel());
      if (!done.isCompleted) done.completeError(error, stackTrace);
    }

    sub = response.stream.listen(
      (List<int> chunk) {
        if (finished) return;
        if (builder.length + chunk.length > maxBytes) {
          fail(FormatException('Source list response exceeds $maxBytes bytes'));
          return;
        }
        builder.add(chunk);
      },
      onError: (Object e, StackTrace st) {
        if (finished) return;
        finished = true;
        timer.cancel();
        if (!done.isCompleted) done.completeError(e, st);
      },
      onDone: () {
        if (finished) return;
        finished = true;
        timer.cancel();
        if (!done.isCompleted) done.complete(builder.takeBytes());
      },
      cancelOnError: true,
    );
    timer = Timer(timeout, () {
      fail(TimeoutException('Source list response body timed out after $timeout', timeout));
    });
    return done.future;
  }

  /// Fetches all configured source lists concurrently.
  ///
  /// Returns a [SourceListFetchResult] with both successful lists and
  /// per-URL failures.
  Future<SourceListFetchResult> fetchAllSourceLists() async {
    final lists = <RemoteSourceList>[];
    final failures = <SourceListFetchFailure>[];

    final List<RemoteSourceList?> results = await Future.wait(
      _urls.map((url) async {
        try {
          return await fetchRemoteSourceList(url);
        } on Exception catch (e) {
          failures.add(SourceListFetchFailure(url: url, error: e));
          return null;
        }
      }),
    );

    lists.addAll(results.whereType<RemoteSourceList>());
    return SourceListFetchResult(lists: lists, failures: failures);
  }
}

/// Result of [SourceListManager.fetchAllSourceLists], containing both
/// successful fetches and per-URL failures.
class SourceListFetchResult {
  const SourceListFetchResult({required this.lists, required this.failures});

  final List<RemoteSourceList> lists;
  final List<SourceListFetchFailure> failures;
}

/// A single URL that failed during [SourceListManager.fetchAllSourceLists].
class SourceListFetchFailure {
  const SourceListFetchFailure({required this.url, required this.error});

  final String url;
  final Object error;

  @override
  String toString() => 'SourceListFetchFailure(url: $url, error: $error)';
}

/// Thrown by [SourceListManager.fetchRemoteSourceList] when the server
/// returns a non-200 status code.
class SourceListFetchException implements Exception {
  const SourceListFetchException({
    required this.url,
    required this.statusCode,
    this.cause,
    this.stackTrace,
  });

  final String url;
  final int statusCode;

  /// The underlying error that caused this exception, if any.
  final Object? cause;

  /// The stack trace of the [cause], if available.
  final StackTrace? stackTrace;

  @override
  String toString() => 'SourceListFetchException: HTTP $statusCode for $url';
}
