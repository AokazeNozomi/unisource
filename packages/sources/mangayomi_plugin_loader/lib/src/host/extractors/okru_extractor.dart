import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Ok.ru video extractor (`okruExtractor`).
Future<List<MVideo>> extractOkru(MangayomiExtractorContext ctx, String url) async {
  try {
    final http.Response res = await ctx.get(url);
    final doc = MDocument.parse(res.body);
    final String? optionsRaw = doc.selectFirst('div[data-options]')?.attr('data-options');
    if (optionsRaw == null || optionsRaw.isEmpty) return const <MVideo>[];
    final Object? options = jsonDecode(optionsRaw);
    if (options is! Map<Object?, Object?>) return const <MVideo>[];
    final Object? flashvars = options['flashvars'];
    if (flashvars is! Map<Object?, Object?>) return const <MVideo>[];
    final Object? metadataRaw = flashvars['metadata'];
    if (metadataRaw is! String) return const <MVideo>[];
    final Object? metadata = jsonDecode(metadataRaw);
    if (metadata is! Map<Object?, Object?>) return const <MVideo>[];
    final Object? videosRaw = metadata['videos'];
    if (videosRaw is! List<Object?>) return const <MVideo>[];
    final videos = <MVideo>[];
    for (final Object? entry in videosRaw) {
      if (entry is! Map<Object?, Object?>) continue;
      final String videoUrl = (entry['url'] ?? '').toString().trim();
      final String quality = _fixQuality((entry['name'] ?? '').toString());
      if (videoUrl.startsWith('http')) {
        videos.add(MVideo(videoUrl, 'Okru - $quality', videoUrl));
      }
    }
    return videos;
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}

String _fixQuality(String name) => switch (name.toLowerCase()) {
  'mobile' => '144p',
  'lowest' => '240p',
  'low' => '360p',
  'sd' => '480p',
  'hd' => '720p',
  'full' => '1080p',
  'quad' => '2000p',
  'ultra' => '4000p',
  _ => name.isEmpty ? 'Auto' : name,
};
