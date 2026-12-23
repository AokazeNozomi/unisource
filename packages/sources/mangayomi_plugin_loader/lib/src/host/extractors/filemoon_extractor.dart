import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/js_unpacker.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Filemoon video extractor (`filemoonExtractor`).
Future<List<MVideo>> extractFilemoon(
  MangayomiExtractorContext ctx,
  String url,
  String prefix,
  String suffix,
) async {
  try {
    final http.Response res = await ctx.get(url);
    final doc = MDocument.parse(res.body);
    var packed = '';
    for (final MElement script in doc.select('script')) {
      if (script.text.contains('eval(function(p,a,c,k,e,d)')) {
        packed = script.text;
        break;
      }
    }
    String unpacked = packed.isEmpty ? res.body : MangayomiJsUnpacker.unpackJsAndCombine(packed);
    if (unpacked.isEmpty) unpacked = res.body;
    final String m3u8 = MangayomiTextHelpers.substringBefore(
      MangayomiTextHelpers.substringAfter(unpacked, 'file:"'),
      '"',
    );
    if (!m3u8.startsWith('http')) return const <MVideo>[];
    final Uri uri = Uri.parse(url);
    final headers = <String, String>{
      'Referer': url,
      'Origin': '${uri.scheme}://${uri.host}',
    };
    return await ctx.extractHlsVariants(
      m3u8,
      prefix: prefix.isEmpty ? 'Filemoon' : prefix,
      suffix: suffix,
      headers: headers,
    );
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
