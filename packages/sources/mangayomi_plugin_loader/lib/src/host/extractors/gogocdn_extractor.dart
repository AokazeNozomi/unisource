import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/crypto.dart';
import 'package:mangayomi_plugin_loader/src/host/dom_document.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/text_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// GogoCDN / Vidstreaming AES-CBC video extractor (`gogoCdnExtractor`).
Future<List<MVideo>> extractGogoCdn(MangayomiExtractorContext ctx, String serverUrl) async {
  try {
    final http.Response res = await ctx.get(serverUrl);
    final doc = MDocument.parse(res.body);
    final String? cryptoData = doc.selectFirst('script[data-name="episode"]')?.attr('data-value');
    if (cryptoData == null || cryptoData.isEmpty) return const <MVideo>[];

    final Iterable<RegExpMatch> keyMatches = RegExp(r'(?:container|videocontent)-(\d+)').allMatches(res.body);
    final keys = <String>[for (final RegExpMatch m in keyMatches) m.group(1)!];
    if (keys.length < 3) return const <MVideo>[];
    final String key = keys[0];
    final String iv = keys[1];
    final String secondKey = keys[2];

    final String decrypted = MangayomiCrypto.cryptoHandler(cryptoData, iv, key, false);
    final String id = MangayomiTextHelpers.substringBefore(decrypted, '&');
    final String encryptedId = MangayomiCrypto.cryptoHandler(id, iv, key, true);
    final String rest = MangayomiTextHelpers.substringAfter(decrypted, '&');
    final Uri uri = Uri.parse(serverUrl);
    final ajaxUrl = '${uri.scheme}://${uri.host}/encrypt-ajax.php?id=$encryptedId&$rest&alias=$id';

    final http.Response ajaxRes = await ctx.get(
      ajaxUrl,
      headers: <String, String>{'X-Requested-With': 'XMLHttpRequest', 'Referer': serverUrl},
    );
    final Object? decodedAjax = jsonDecode(ajaxRes.body);
    if (decodedAjax is! Map<Object?, Object?> || decodedAjax['data'] is! String) return const <MVideo>[];
    final String decryptedJson = MangayomiCrypto.cryptoHandler(decodedAjax['data']! as String, iv, secondKey, false);
    final Object? payload = jsonDecode(decryptedJson);
    if (payload is! Map<Object?, Object?>) return const <MVideo>[];

    final videos = <MVideo>[];
    final headers = <String, String>{'Referer': '${uri.scheme}://${uri.host}/'};
    for (final listKey in const <String>['source', 'source_bk']) {
      final Object? list = payload[listKey];
      if (list is! List<Object?>) continue;
      for (final Object? entry in list) {
        if (entry is! Map<Object?, Object?>) continue;
        final String file = (entry['file'] ?? '').toString().trim();
        final String label = (entry['label'] ?? 'GogoCDN').toString().trim();
        if (file.isEmpty) continue;
        if (file.contains('.m3u8')) {
          videos.addAll(await ctx.extractHlsVariants(file, prefix: 'GogoCDN', headers: headers));
        } else {
          videos.add(MVideo(file, 'GogoCDN - $label', file, headers: headers));
        }
      }
    }
    return videos;
  } on Object catch (e) {
    if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
    return const <MVideo>[];
  }
}
