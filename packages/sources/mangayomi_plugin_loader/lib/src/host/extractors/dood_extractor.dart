import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// DoodStream video extractor (`doodExtractor`).
Future<List<MVideo>> extractDood(MangayomiExtractorContext ctx, String url, String? quality) async {
  try {
    final http.Response response = await ctx.get(url);
    final String body = response.body;
    final String newUrl = response.request?.url.toString() ?? url;
    final host = 'https://${Uri.parse(newUrl).host}';
    if (!body.contains("'/pass_md5/")) return const <MVideo>[];
    final String md5Path = MangayomiTextHelpers.substringBefore(
      MangayomiTextHelpers.substringAfter(body, "'/pass_md5/"),
      "'",
    );
    final String token = md5Path.split('/').last;
    final headers = <String, String>{'Referer': newUrl};
    final http.Response md5Res = await ctx.get('$host/pass_md5/$md5Path', headers: headers);
    final videoUrl = '${md5Res.body}${_randomToken(10)}?token=$token&expiry=${DateTime.now().millisecondsSinceEpoch}';
    final label = quality != null && quality.isNotEmpty ? '$quality - DoodStream' : 'DoodStream';
    return <MVideo>[MVideo(videoUrl, label, videoUrl, headers: headers)];
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}

String _randomToken(int length) {
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  final rng = Random.secure();
  return List<String>.generate(length, (_) => alphabet[rng.nextInt(alphabet.length)]).join();
}
