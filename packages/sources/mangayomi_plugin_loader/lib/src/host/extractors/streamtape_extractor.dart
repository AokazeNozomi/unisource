import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// StreamTape video extractor (`streamTapeExtractor`).
Future<List<MVideo>> extractStreamTape(MangayomiExtractorContext ctx, String url, String? quality) async {
  try {
    final http.Response res = await ctx.get(url);
    final String body = res.body;
    final RegExpMatch? tokenMatch = RegExp(
      r'''(?:document\.getElementById\(['"](?:robotlink|ideoooolink)['"]\)\.innerHTML\s*=\s*['"])([^'"]+)['"]\s*\+\s*\(['"]([^'"]+)['"]\)\.substring\((\d+)\)''',
    ).firstMatch(body);
    var videoUrl = '';
    if (tokenMatch != null) {
      final String base = tokenMatch.group(1)!;
      final String tail = tokenMatch.group(2)!;
      final int offset = int.tryParse(tokenMatch.group(3)!) ?? 0;
      final String combined = base + (offset < tail.length ? tail.substring(offset) : tail);
      videoUrl = combined.startsWith('http') ? combined : 'https:$combined';
    } else if (body.contains("document.getElementById('robotlink')")) {
      final String after = MangayomiTextHelpers.substringAfter(
        body,
        "document.getElementById('robotlink').innerHTML = '",
      );
      final String first = MangayomiTextHelpers.substringBefore(after, "'");
      final String second = MangayomiTextHelpers.substringBefore(
        MangayomiTextHelpers.substringAfter(after, "+ ('"),
        "'",
      );
      if (first.isNotEmpty && second.length > 3) {
        final String combined = first + second.substring(3);
        videoUrl = combined.startsWith('http') ? combined : 'https:$combined';
      }
    }
    if (!videoUrl.startsWith('http')) return const <MVideo>[];
    final String label = quality != null && quality.isNotEmpty ? quality : 'StreamTape';
    return <MVideo>[MVideo(videoUrl, label, videoUrl)];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
