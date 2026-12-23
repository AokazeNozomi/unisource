import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Sibnet video extractor (`sibnetExtractor`).
Future<List<MVideo>> extractSibnet(MangayomiExtractorContext ctx, String url, String prefix) async {
  try {
    final http.Response res = await ctx.get(url);
    final String body = res.body;
    if (!body.contains('player.src')) return const <MVideo>[];
    final String path = MangayomiTextHelpers.substringBefore(
      MangayomiTextHelpers.substringAfter(body, 'player.src([{src: "'),
      '"',
    );
    if (path.isEmpty) return const <MVideo>[];
    final videoUrl = path.startsWith('http') ? path : 'https://video.sibnet.ru$path';
    final headers = <String, String>{'Referer': url};
    final label = prefix.isEmpty ? 'Sibnet' : '$prefix - Sibnet';
    return <MVideo>[MVideo(videoUrl, label, videoUrl, headers: headers)];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
