import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/js_unpacker.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// MP4Upload video extractor (`mp4UploadExtractor`).
Future<List<MVideo>> extractMp4Upload(
  MangayomiExtractorContext ctx,
  String url,
  Map<String, String> headers,
  String prefix,
  String suffix,
) async {
  try {
    final reqHeaders = <String, String>{...headers, 'Referer': 'https://mp4upload.com/'};
    final http.Response res = await ctx.get(url, headers: reqHeaders);
    String script = res.body;
    if (script.contains('eval(function(p,a,c,k,e,d)')) {
      final String unpacked = MangayomiJsUnpacker.unpackJsAndCombine(script);
      if (unpacked.isNotEmpty) script = unpacked;
    }
    String? matchedSrc;
    for (final RegExpMatch match in RegExp(r'src\s*:\s*"(https?://[^"]+)"').allMatches(script)) {
      final String candidate = match.group(1)!;
      if (candidate.contains('.mp4')) {
        matchedSrc = candidate;
        break;
      }
    }
    final String videoUrl =
        matchedSrc ??
        RegExp(r'player\.src\("([^"]+)"\)').firstMatch(script)?.group(1) ??
        MangayomiTextHelpers.substringBefore(MangayomiTextHelpers.substringAfter(script, 'src: "'), '"');
    if (!videoUrl.startsWith('http')) return const <MVideo>[];
    final RegExpMatch? resMatch = RegExp(r'HEIGHT=(\d+)').firstMatch(script);
    final quality = resMatch == null ? 'Mp4upload' : '${resMatch.group(1)}p';
    final String label = '${prefix.isEmpty ? '' : '$prefix - '}$quality${suffix.isEmpty ? '' : ' $suffix'}'.trim();
    return <MVideo>[MVideo(videoUrl, label, videoUrl, headers: reqHeaders)];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
