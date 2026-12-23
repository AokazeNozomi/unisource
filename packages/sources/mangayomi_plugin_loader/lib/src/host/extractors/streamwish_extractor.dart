import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/js_unpacker.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// StreamWish video extractor (`streamWishExtractor`).
Future<List<MVideo>> extractStreamWish(MangayomiExtractorContext ctx, String url, String prefix) async {
  try {
    final http.Response res = await ctx.get(url);
    final doc = MDocument.parse(res.body);
    String script = res.body;
    for (final MElement el in doc.select('script')) {
      if (el.text.contains('eval(function(p,a,c,k,e,d)')) {
        final String unpacked = MangayomiJsUnpacker.unpackJsAndCombine(el.text);
        if (unpacked.isNotEmpty) {
          script = unpacked;
          break;
        }
      }
    }
    String? matchedM3u8;
    for (final RegExpMatch match in RegExp(r'''file\s*:\s*["'](https?://[^"']+)["']''').allMatches(script)) {
      final String candidate = match.group(1)!;
      if (candidate.contains('.m3u8')) {
        matchedM3u8 = candidate;
        break;
      }
    }
    final String m3u8 =
        matchedM3u8 ?? MangayomiTextHelpers.substringBefore(MangayomiTextHelpers.substringAfter(script, 'file:"'), '"');
    if (!m3u8.startsWith('http')) return const <MVideo>[];
    final Uri uri = Uri.parse(url);
    final headers = <String, String>{
      'Referer': url,
      'Origin': '${uri.scheme}://${uri.host}',
    };
    return await ctx.extractHlsVariants(m3u8, prefix: prefix.isEmpty ? 'StreamWish' : prefix, headers: headers);
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
