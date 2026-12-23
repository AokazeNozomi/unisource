import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Streamlare video extractor (`streamlareExtractor`).
Future<List<MVideo>> extractStreamlare(
  MangayomiExtractorContext ctx,
  String url,
  String prefix,
  String suffix,
) async {
  try {
    final Uri uri = Uri.parse(url);
    final List<String> segments = uri.pathSegments.where((String s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return const <MVideo>[];
    final String id = segments.last;
    final apiUrl = '${uri.scheme}://${uri.host}/api/video/stream/get';
    final http.Response res = await ctx.post(
      apiUrl,
      headers: const <String, String>{'Content-Type': 'application/json'},
      body: <String, Object?>{'id': id},
    );
    final Object? decoded = jsonDecode(res.body);
    if (decoded is! Map<Object?, Object?>) return const <MVideo>[];
    final Object? result = decoded['result'];
    if (result is! Map<Object?, Object?>) return const <MVideo>[];
    final videos = <MVideo>[];
    final headers = <String, String>{'Referer': '${uri.scheme}://${uri.host}/'};
    for (final MapEntry<Object?, Object?> entry in result.entries) {
      final Object? val = entry.value;
      if (val is Map<Object?, Object?>) {
        final String file = (val['file'] ?? val['src'] ?? '').toString().trim();
        final String quality = (val['label'] ?? entry.key ?? 'Streamlare').toString().trim();
        if (!file.startsWith('http')) continue;
        final String label =
            '${prefix.isEmpty ? '' : '$prefix - '}Streamlare:$quality${suffix.isEmpty ? '' : ' $suffix'}'.trim();
        if (file.contains('.m3u8')) {
          videos.addAll(
            await ctx.extractHlsVariants(
              file,
              prefix: prefix.isEmpty ? 'Streamlare' : prefix,
              suffix: suffix,
              headers: headers,
            ),
          );
        } else {
          videos.add(MVideo(file, label, file, headers: headers));
        }
      }
    }
    return videos;
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
