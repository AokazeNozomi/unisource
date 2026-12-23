import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Voe video extractor (`voeExtractor`).
Future<List<MVideo>> extractVoe(MangayomiExtractorContext ctx, String url, String? quality) async {
  try {
    final http.Response res = await ctx.get(url);
    final String body = res.body;
    final String label = quality != null && quality.isNotEmpty ? quality : 'Voe';
    final RegExpMatch? directHls = RegExp(r'''['"]hls['"]\s*:\s*['"]([^'"]+)['"]''').firstMatch(body);
    if (directHls != null) {
      String hls = directHls.group(1)!;
      if (!hls.startsWith('http')) {
        try {
          hls = utf8.decode(base64.decode(hls));
        } on Object {
          // Leave as-is if not base64.
        }
      }
      if (hls.startsWith('http')) {
        return await ctx.extractHlsVariants(hls, prefix: label);
      }
    }
    final RegExpMatch? mp4Match = RegExp(r'''['"]mp4['"]\s*:\s*['"](https?://[^'"]+)['"]''').firstMatch(body);
    if (mp4Match != null) {
      final String mp4 = mp4Match.group(1)!;
      return <MVideo>[MVideo(mp4, label, mp4)];
    }
    return const <MVideo>[];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
