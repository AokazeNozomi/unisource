import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Quark Drive and UC Drive extractors (`quarkVideosExtractor`,
/// `ucVideosExtractor`, `quarkFilesExtractor`, `ucFilesExtractor`).
abstract final class QuarkUcExtractors {
  static Future<List<MVideo>> extractQuarkVideos(MangayomiExtractorContext ctx, String url, String cookie) =>
      _extractDriveVideos(ctx, url, cookie, apiHost: 'https://drive-pc.quark.cn', label: 'Quark');

  static Future<List<MVideo>> extractUcVideos(MangayomiExtractorContext ctx, String url, String cookie) =>
      _extractDriveVideos(ctx, url, cookie, apiHost: 'https://pc-api.uc.cn', label: 'UC');

  static Future<List<String>> extractQuarkFiles(MangayomiExtractorContext ctx, List<String> urls, String cookie) =>
      _extractDriveFiles(ctx, urls, cookie, apiHost: 'https://drive-pc.quark.cn');

  static Future<List<String>> extractUcFiles(MangayomiExtractorContext ctx, List<String> urls, String cookie) =>
      _extractDriveFiles(ctx, urls, cookie, apiHost: 'https://pc-api.uc.cn');

  static Future<List<MVideo>> _extractDriveVideos(
    MangayomiExtractorContext ctx,
    String url,
    String cookie, {
    required String apiHost,
    required String label,
  }) async {
    try {
      final String fid = _extractFid(url);
      if (fid.isEmpty) return const <MVideo>[];
      final headers = <String, String>{
        'Cookie': cookie,
        'Content-Type': 'application/json',
        'Referer': '$apiHost/',
      };
      final http.Response res = await ctx.post(
        '$apiHost/1/clouddrive/file/v2/play?pr=ucpro&fr=pc',
        headers: headers,
        body: <String, Object?>{'fid': fid, 'resolutions': 'normal,low,high,super,2k,4k', 'supports': 'fmp4,m3u8'},
      );
      final Object? decoded = jsonDecode(res.body);
      if (decoded is! Map<Object?, Object?>) return const <MVideo>[];
      final Object? data = decoded['data'];
      if (data is! Map<Object?, Object?>) return const <MVideo>[];
      final Object? videoList = data['video_list'];
      if (videoList is! List<Object?>) return const <MVideo>[];
      final videos = <MVideo>[];
      for (final Object? entry in videoList) {
        if (entry is! Map<Object?, Object?>) continue;
        final Object? info = entry['video_info'];
        if (info is! Map<Object?, Object?>) continue;
        final String streamUrl = (info['url'] ?? '').toString().trim();
        final String resolution = (entry['resolution'] ?? 'Auto').toString().trim();
        if (streamUrl.startsWith('http')) {
          videos.add(MVideo(streamUrl, '$label - $resolution', streamUrl, headers: <String, String>{'Cookie': cookie}));
        }
      }
      return videos;
    } on Object catch (e) {
      if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
      return const <MVideo>[];
    }
  }

  static Future<List<String>> _extractDriveFiles(
    MangayomiExtractorContext ctx,
    List<String> urls,
    String cookie, {
    required String apiHost,
  }) async {
    final files = <String>[];
    final headers = <String, String>{'Cookie': cookie, 'Content-Type': 'application/json', 'Referer': '$apiHost/'};
    for (final url in urls) {
      try {
        final String pwdId = _extractShareId(url);
        if (pwdId.isEmpty) continue;
        final http.Response tokenRes = await ctx.post(
          '$apiHost/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc',
          headers: headers,
          body: <String, Object?>{'pwd_id': pwdId, 'passcode': ''},
        );
        final Object? tokenJson = jsonDecode(tokenRes.body);
        final stoken = tokenJson is Map<Object?, Object?> && tokenJson['data'] is Map<Object?, Object?>
            ? ((tokenJson['data']! as Map<Object?, Object?>)['stoken'] ?? '').toString()
            : '';
        if (stoken.isEmpty) continue;
        final http.Response listRes = await ctx.get(
          '$apiHost/1/clouddrive/share/sharepage/detail?pr=ucpro&fr=pc&pwd_id=$pwdId&stoken=${Uri.encodeQueryComponent(stoken)}&pdir_fid=0&_size=100',
          headers: headers,
        );
        final Object? listJson = jsonDecode(listRes.body);
        if (listJson is! Map<Object?, Object?> || listJson['data'] is! Map<Object?, Object?>) continue;
        final Object? list = (listJson['data']! as Map<Object?, Object?>)['list'];
        if (list is! List<Object?>) continue;
        for (final Object? item in list) {
          if (item is! Map<Object?, Object?>) continue;
          final fid = (item['fid'] ?? '').toString();
          final fileName = (item['file_name'] ?? '').toString();
          if (fid.isNotEmpty) files.add('$fileName\$$fid');
        }
      } on Object catch (e) {
        if (shouldRethrowExtractorError(e, cancel: ctx.cancel)) rethrow;
        // Continue to next share URL.
      }
    }
    return files;
  }

  static String _extractFid(String url) {
    final Uri? parsed = Uri.tryParse(url);
    if (parsed != null) {
      final String? q = parsed.queryParameters['fid'];
      if (q != null && q.isNotEmpty) return q;
      if (parsed.pathSegments.isNotEmpty) return parsed.pathSegments.last;
    }
    return url.trim();
  }

  static String _extractShareId(String url) {
    final RegExpMatch? match = RegExp('/s/([A-Za-z0-9]+)').firstMatch(url);
    return match?.group(1) ?? '';
  }
}
