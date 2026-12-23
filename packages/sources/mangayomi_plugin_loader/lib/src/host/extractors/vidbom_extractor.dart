import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// VidBom / VidShare video extractor (`vidBomExtractor`).
Future<List<MVideo>> extractVidBom(MangayomiExtractorContext ctx, String url) async {
  try {
    final http.Response res = await ctx.get(url);
    final Iterable<RegExpMatch> matches = RegExp(
      r'''file\s*:\s*["'](https?://[^"']+)["'](?:[^}]*label\s*:\s*["']([^"']+)["'])?''',
    ).allMatches(res.body);
    final videos = <MVideo>[];
    for (final m in matches) {
      final String file = m.group(1)!.trim();
      final String label = (m.group(2) ?? 'VidBom').trim();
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
