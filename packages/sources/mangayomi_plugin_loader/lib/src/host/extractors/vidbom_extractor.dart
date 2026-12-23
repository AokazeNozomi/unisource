import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// VidBom / VidShare video extractor (`vidBomExtractor`).
Future<List<MVideo>> extractVidBom(MangayomiExtractorContext ctx, String url) async {
  try {
    final http.Response res = await ctx.get(url);
    final String body = res.body;
    final Iterable<RegExpMatch> matches = RegExp(r'''file\s*:\s*["'](https?://[^"']+)["']''').allMatches(body);
    final labelPattern = RegExp(r'''label\s*:\s*["']([^"']+)["']''');
    final videos = <MVideo>[];
    for (final m in matches) {
      final String file = m.group(1)!.trim();
      final int tailStart = m.end;
      final int tailEnd = tailStart + 256 < body.length ? tailStart + 256 : body.length;
      String tail = body.substring(tailStart, tailEnd);
      final int braceIdx = tail.indexOf('}');
      if (braceIdx != -1) tail = tail.substring(0, braceIdx);
      final String label =
          (tail.contains('label') ? labelPattern.firstMatch(tail)?.group(1) : null)?.trim() ?? 'VidBom';
      if (file.contains('.m3u8')) {
        videos.addAll(await ctx.extractHlsVariants(file, prefix: 'VidBom'));
      } else {
        videos.add(MVideo(file, 'VidBom - $label', file));
      }
    }
    return videos;
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
