import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:unisource_runner/unisource_runner.dart'
    show CancellationToken, CancelledFailure, InteractionRequiredFailure, ReplayMissException, SourceFailure;

/// Shared HTTP + HLS context passed to every built-in Mangayomi video/cloud
/// extractor so all requests honor session cookies, bounded bodies, capture
/// replay, and cancellation.
final class MangayomiExtractorContext {
  const MangayomiExtractorContext({
    required this.httpClient,
    this.cancel,
  });

  final MangayomiHttp httpClient;
  final CancellationToken? cancel;

  Future<http.Response> get(String url, {Map<String, String>? headers, Map<String, Object?>? reqCopyWith}) =>
      httpClient.sendResponse(
        method: 'GET',
        url: Uri.parse(url),
        headers: headers,
        reqCopyWith: reqCopyWith,
        cancel: cancel,
      );

  Future<http.Response> post(
    String url, {
    Map<String, String>? headers,
    Object? body,
    Map<String, Object?>? reqCopyWith,
  }) => httpClient.sendResponse(
    method: 'POST',
    url: Uri.parse(url),
    headers: headers,
    body: body,
    reqCopyWith: reqCopyWith,
    cancel: cancel,
  );

  /// Parses an HLS master playlist into one [MVideo] per quality variant, or
  /// falls back to a single video entry if [playlistUrl] is a media playlist.
  Future<List<MVideo>> extractHlsVariants(
    String playlistUrl, {
    String prefix = '',
    String suffix = '',
    Map<String, String>? headers,
    List<MTrack> subtitles = const <MTrack>[],
  }) async {
    final http.Response res = await get(playlistUrl, headers: headers);
    final String body = res.body;
    final Uri base = Uri.parse(playlistUrl);
    if (!body.contains('#EXT-X-STREAM-INF:')) {
      final String label = '$prefix${prefix.isNotEmpty ? ' - ' : ''}Auto$suffix'.trim();
      return <MVideo>[
        MVideo(playlistUrl, label, playlistUrl, headers: headers, subtitles: subtitles),
      ];
    }
    final videos = <MVideo>[];
    final List<String> lines = const LineSplitter().convert(body);
    for (var i = 0; i < lines.length; i++) {
      final String line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
      String? variantLine;
      for (int j = i + 1; j < lines.length; j++) {
        final String candidate = lines[j].trim();
        if (candidate.isEmpty || candidate.startsWith('#')) continue;
        variantLine = candidate;
        i = j;
        break;
      }
      if (variantLine == null) continue;
      final resolved = base.resolve(variantLine).toString();
      final RegExpMatch? resMatch = RegExp(r'RESOLUTION=\d+x(\d+)').firstMatch(line);
      final height = resMatch == null ? 'Auto' : '${resMatch.group(1)}p';
      final String label = '${prefix.isEmpty ? '' : '$prefix - '}$height${suffix.isEmpty ? '' : ' $suffix'}'.trim();
      videos.add(MVideo(resolved, label, resolved, headers: headers, subtitles: subtitles));
    }
    if (videos.isEmpty) {
      videos.add(
        MVideo(playlistUrl, '${prefix.isEmpty ? 'Auto' : prefix}$suffix'.trim(), playlistUrl, headers: headers),
      );
    }
    return videos;
  }
}

/// Decodes an optional JSON-encoded headers string (matching Mangayomi's JS &
/// Dart extractor signatures where `headers` is passed as a JSON string or
/// `Map`).
Map<String, String> parseExtractorHeaders(Object? raw) {
  if (raw is Map<Object?, Object?>) {
    return <String, String>{
      for (final MapEntry<Object?, Object?> e in raw.entries)
        if (e.key != null && e.value != null) '${e.key}': '${e.value}',
    };
  }
  if (raw is String && raw.trim().isNotEmpty) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<Object?, Object?>) return parseExtractorHeaders(decoded);
    } on Object {
      return const <String, String>{};
    }
  }
  return const <String, String>{};
}

/// Returns true when [error] is a host control-flow signal (`[capture-miss]`,
/// `[interaction-required]`, or cancellation) that video/file extractors must
/// propagate rather than swallow as an empty result list.
bool shouldRethrowExtractorError(Object error, {CancellationToken? cancel}) {
  if (cancel != null && cancel.isCancelled) return true;
  if (error is ReplayMissException) return true;
  if (error is BrowserStepException) {
    final SourceFailure f = error.failure;
    return f is InteractionRequiredFailure ||
        f is CancelledFailure ||
        f.message.contains('[capture-miss]') ||
        f.message.contains('[resource-limit]') ||
        f.message.contains('No committed capture');
  }
  if (error is HostCallError) {
    return error.message.contains('[capture-miss]') ||
        error.message.contains('[interaction-required]') ||
        error.message.contains('[resource-limit]') ||
        error.message.contains('[cancelled]');
  }
  final text = '$error';
  return text.contains('[capture-miss]') ||
      text.contains('[interaction-required]') ||
      text.contains('[resource-limit]') ||
      text.contains('[cancelled]');
}
