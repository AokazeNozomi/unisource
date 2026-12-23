import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:xml/xml.dart';

/// MyTV video extractor (`myTvExtractor`).
Future<List<MVideo>> extractMyTv(MangayomiExtractorContext ctx, String url) async {
  try {
    final http.Response res = await ctx.get(url);
    final videos = <MVideo>[];
    final RegExpMatch? match = RegExp('v=([^&"]+)', caseSensitive: false).firstMatch(res.body);
    if (match != null) {
      final String decoded = Uri.decodeFull(match.group(1)!);
      if (decoded.startsWith('http')) {
        videos.add(MVideo(decoded, 'MyTV', decoded));
        return videos;
      }
    }
    try {
      final xml = XmlDocument.parse(res.body);
      for (final XmlElement el in xml.findAllElements('video')) {
        final String text = el.innerText.trim();
        if (text.startsWith('http')) videos.add(MVideo(text, 'MyTV', text));
      }
    } on Object {
      // Non-XML response body.
    }
    return videos;
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
