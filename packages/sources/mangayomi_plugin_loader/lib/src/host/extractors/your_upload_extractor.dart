import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// YourUpload video extractor (`yourUploadExtractor`).
Future<List<MVideo>> extractYourUpload(
  MangayomiExtractorContext ctx,
  String url,
  Map<String, String> headers,
  String? name,
  String prefix,
) async {
  try {
    final reqHeaders = <String, String>{...headers, 'Referer': 'https://www.yourupload.com/'};
    final http.Response res = await ctx.get(url, headers: reqHeaders);
    final doc = MDocument.parse(res.body);
    var baseUrl = '';
    for (final MElement script in doc.select('script')) {
      final RegExpMatch? m = RegExp(r'''file\s*:\s*['"](https?://[^'"]+)['"]''').firstMatch(script.text);
      if (m != null) {
        baseUrl = m.group(1)!;
        break;
      }
    }
    if (!baseUrl.startsWith('http')) return const <MVideo>[];
    final String baseName = name != null && name.isNotEmpty ? name : 'YourUpload';
    final label = prefix.isEmpty ? baseName : '$prefix - $baseName';
    return <MVideo>[MVideo(baseUrl, label, baseUrl, headers: reqHeaders)];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
