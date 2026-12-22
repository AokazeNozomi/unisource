import 'package:mangayomi_plugin_loader/src/host/extractors/dood_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/filemoon_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/gogocdn_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/hls_playlist.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/mp4upload_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/mytv_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/okru_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/quark_uc_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/sendvid_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/sibnet_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/streamlare_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/streamtape_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/streamwish_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/vidbom_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/voe_extractor.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/your_upload_extractor.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';

/// Custom override handler for a named Mangayomi video/cloud extractor.
typedef MangayomiExtractorOverride = Future<Object?> Function(
  MangayomiExtractorContext context,
  List<Object?> args,
);

/// Canonical registry of all 18 Mangayomi built-in video and cloud-drive
/// extractors, shared by both JS and Dart extension bridges.
///
/// Host applications may supply overrides (via `MangayomiHostConfig`) to
/// hotfix an individual embed host without waiting on a runtime release.
final class MangayomiExtractorRegistry {
  MangayomiExtractorRegistry({
    Map<String, MangayomiExtractorOverride> overrides = const <String, MangayomiExtractorOverride>{},
  }) : _overrides = Map<String, MangayomiExtractorOverride>.unmodifiable(overrides);

  final Map<String, MangayomiExtractorOverride> _overrides;

  /// All 18 upstream Mangayomi extractor function names.
  static const List<String> extractorNames = <String>[
    'sibnetExtractor',
    'myTvExtractor',
    'okruExtractor',
    'voeExtractor',
    'vidBomExtractor',
    'streamlareExtractor',
    'sendVidExtractor',
    'yourUploadExtractor',
    'gogoCdnExtractor',
    'doodExtractor',
    'streamTapeExtractor',
    'mp4UploadExtractor',
    'streamWishExtractor',
    'filemoonExtractor',
    'quarkVideosExtractor',
    'ucVideosExtractor',
    'quarkFilesExtractor',
    'ucFilesExtractor',
  ];

  /// Invokes one of the 18 extractors by [name] with arity-tolerant [args].
  Future<Object?> invoke(String name, MangayomiExtractorContext ctx, List<Object?> args) async {
    final MangayomiExtractorOverride? override = _overrides[name];
    if (override != null) return override(ctx, args);
    return switch (name) {
      'sibnetExtractor' => extractSibnet(ctx, _str(args, 0), _str(args, 1)),
      'myTvExtractor' => extractMyTv(ctx, _str(args, 0)),
      'okruExtractor' => extractOkru(ctx, _str(args, 0)),
      'voeExtractor' => extractVoe(ctx, _str(args, 0), _strOrNull(args, 1)),
      'vidBomExtractor' => extractVidBom(ctx, _str(args, 0)),
      'streamlareExtractor' => extractStreamlare(ctx, _str(args, 0), _str(args, 1), _str(args, 2)),
      'sendVidExtractor' => extractSendVid(
        ctx,
        _str(args, 0),
        parseExtractorHeaders(_arg(args, 1)),
        _str(args, 2),
      ),
      'yourUploadExtractor' => extractYourUpload(
        ctx,
        _str(args, 0),
        parseExtractorHeaders(_arg(args, 1)),
        _strOrNull(args, 2),
        _str(args, 3),
      ),
      'gogoCdnExtractor' => extractGogoCdn(ctx, _str(args, 0)),
      'doodExtractor' => extractDood(ctx, _str(args, 0), _strOrNull(args, 1)),
      'streamTapeExtractor' => extractStreamTape(ctx, _str(args, 0), _strOrNull(args, 1)),
      'mp4UploadExtractor' => extractMp4Upload(
        ctx,
        _str(args, 0),
        parseExtractorHeaders(_arg(args, 1)),
        _str(args, 2),
        _str(args, 3),
      ),
      'streamWishExtractor' => extractStreamWish(ctx, _str(args, 0), _str(args, 1)),
      'filemoonExtractor' => extractFilemoon(ctx, _str(args, 0), _str(args, 1), _str(args, 2)),
      'quarkVideosExtractor' => QuarkUcExtractors.extractQuarkVideos(ctx, _str(args, 0), _str(args, 1)),
      'ucVideosExtractor' => QuarkUcExtractors.extractUcVideos(ctx, _str(args, 0), _str(args, 1)),
      'quarkFilesExtractor' => QuarkUcExtractors.extractQuarkFiles(ctx, _strList(args, 0), _str(args, 1)),
      'ucFilesExtractor' => QuarkUcExtractors.extractUcFiles(ctx, _strList(args, 0), _str(args, 1)),
      _ => throw ArgumentError.value(name, 'name', 'Unknown Mangayomi extractor'),
    };
  }

  /// Invokes a video extractor and normalizes its return value to `List<MVideo>`.
  Future<List<MVideo>> invokeVideos(String name, MangayomiExtractorContext ctx, List<Object?> args) async {
    final Object? result = await invoke(name, ctx, args);
    if (result is List<MVideo>) return result;
    if (result is List<Object?>) {
      return <MVideo>[
        for (final Object? item in result)
          if (item is MVideo)
            item
          else if (item is Map<Object?, Object?>)
            MVideo.fromJson(Map<String, Object?>.from(item)),
      ];
    }
    return const <MVideo>[];
  }

  /// Invokes a cloud-drive file extractor (`quarkFilesExtractor`/`ucFilesExtractor`).
  Future<List<String>> invokeFiles(String name, MangayomiExtractorContext ctx, List<Object?> args) async {
    final Object? result = await invoke(name, ctx, args);
    if (result is List<String>) return result;
    if (result is List<Object?>) return <String>[for (final Object? item in result) '$item'];
    return const <String>[];
  }

  static Object? _arg(List<Object?> args, int index) => index < args.length ? args[index] : null;
  static String _str(List<Object?> args, int index) => _arg(args, index)?.toString() ?? '';
  static String? _strOrNull(List<Object?> args, int index) => _arg(args, index)?.toString();
  static List<String> _strList(List<Object?> args, int index) {
    final Object? raw = _arg(args, index);
    if (raw is List<Object?>) return <String>[for (final Object? e in raw) '$e'];
    return const <String>[];
  }
}
