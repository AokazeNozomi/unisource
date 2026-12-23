import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// SendVid video extractor (`sendVidExtractor`).
Future<List<MVideo>> extractSendVid(
  MangayomiExtractorContext ctx,
  String url,
  Map<String, String> headers,
  String prefix,
) async {
  try {
    final http.Response res = await ctx.get(url, headers: headers);
    final doc = MDocument.parse(res.body);
    final String masterUrl = doc.selectFirst('source#video_source')?.attr('src')?.trim() ?? '';
    if (!masterUrl.startsWith('http')) return const <MVideo>[];
    final reqHeaders = <String, String>{...headers, 'Referer': url};
    if (masterUrl.contains('.m3u8')) {
      return await ctx.extractHlsVariants(masterUrl, prefix: prefix.isEmpty ? 'SendVid' : prefix, headers: reqHeaders);
    }
    return <MVideo>[
      MVideo(masterUrl, prefix.isEmpty ? 'SendVid' : '$prefix - SendVid', masterUrl, headers: reqHeaders),
    ];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
