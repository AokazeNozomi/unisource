import 'package:d4rt/d4rt.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';

/// Base class bridged as `MProvider` for Mangayomi Dart extensions.
abstract class MProviderBase {
  MProviderBase();

  bool get supportsLatest => true;
  String? get baseUrl => null;
  Map<String, String> get headers => const <String, String>{};
  Future<MPages> getLatestUpdates(int page) => throw UnimplementedError('getLatestUpdates not implemented');
  Future<MPages> getPopular(int page) => throw UnimplementedError('getPopular not implemented');
  Future<MPages> search(String query, int page, MFilterList filterList) =>
      throw UnimplementedError('search not implemented');
  Future<MManga> getDetail(String url) => throw UnimplementedError('getDetail not implemented');
  Future<List<Object?>> getPageList(String url) => throw UnimplementedError('getPageList not implemented');
  Future<List<MVideo>> getVideoList(String url) => throw UnimplementedError('getVideoList not implemented');
  Future<String> getHtmlContent(String name, String url) => throw UnimplementedError('getHtmlContent not implemented');
  Future<String> cleanHtmlContent(String html) => throw UnimplementedError('cleanHtmlContent not implemented');
  List<Object?> getFilterList() => const <Object?>[];
  List<Object?> getSourcePreferences() => const <Object?>[];
}

/// Registers Mangayomi's core data model classes and enums (`MProvider`,
/// `MSource`, `MManga`, `MChapter`, `MPages`, `MPageUrl`, `MVideo`/`Video`,
/// `MTrack`/`Track`, `MStatus`/`Status`) into [interpreter].
void registerModelBridges(D4rt interpreter) {
  final mProviderBridge = BridgedClass(
    nativeType: MProviderBase,
    name: 'MProvider',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> _) => MProviderBase,
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'supportsLatest': (InterpreterVisitor? _, Object target) => (target as MProviderBase).supportsLatest,
      'baseUrl': (InterpreterVisitor? _, Object target) => (target as MProviderBase).baseUrl,
      'headers': (InterpreterVisitor? _, Object target) => (target as MProviderBase).headers,
    },
    methods: <String, BridgedMethodAdapter>{
      'getLatestUpdates': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).getLatestUpdates(intArg(pos, 0, fallback: 1)),
      'getPopular': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).getPopular(intArg(pos, 0, fallback: 1)),
      'search': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).search(
            strArg(pos, 0),
            intArg(pos, 1, fallback: 1),
            argAt(pos, 2) as MFilterList? ?? MFilterList(<Object?>[]),
          ),
      'getDetail': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).getDetail(strArg(pos, 0)),
      'getPageList': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).getPageList(strArg(pos, 0)),
      'getVideoList': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).getVideoList(strArg(pos, 0)),
      'getHtmlContent': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).getHtmlContent(strArg(pos, 0), strArg(pos, 1)),
      'cleanHtmlContent': (InterpreterVisitor _, Object target, List<Object?> pos, Map<String, Object?> _) =>
          (target as MProviderBase).cleanHtmlContent(strArg(pos, 0)),
      'getFilterList': (InterpreterVisitor _, Object target, List<Object?> _, Map<String, Object?> _) =>
          (target as MProviderBase).getFilterList(),
      'getSourcePreferences': (InterpreterVisitor _, Object target, List<Object?> _, Map<String, Object?> _) =>
          (target as MProviderBase).getSourcePreferences(),
    },
  );

  final mSourceBridge = BridgedClass(
    nativeType: MSource,
    name: 'MSource',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => MSource(
        id: (unwrapBridged(named['id']) as num?)?.toInt(),
        name: unwrapBridged(named['name'])?.toString(),
        baseUrl: unwrapBridged(named['baseUrl'])?.toString(),
        lang: unwrapBridged(named['lang'])?.toString(),
        isFullData: unwrapBridged(named['isFullData']) as bool?,
        hasCloudflare: unwrapBridged(named['hasCloudflare']) as bool?,
        dateFormat: unwrapBridged(named['dateFormat'])?.toString(),
        dateFormatLocale: unwrapBridged(named['dateFormatLocale'])?.toString(),
        apiUrl: unwrapBridged(named['apiUrl'])?.toString(),
        additionalParams: unwrapBridged(named['additionalParams'])?.toString(),
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'id': (InterpreterVisitor? _, Object target) => (target as MSource).id,
      'name': (InterpreterVisitor? _, Object target) => (target as MSource).name,
      'baseUrl': (InterpreterVisitor? _, Object target) => (target as MSource).baseUrl,
      'lang': (InterpreterVisitor? _, Object target) => (target as MSource).lang,
      'isFullData': (InterpreterVisitor? _, Object target) => (target as MSource).isFullData,
      'hasCloudflare': (InterpreterVisitor? _, Object target) => (target as MSource).hasCloudflare,
      'dateFormat': (InterpreterVisitor? _, Object target) => (target as MSource).dateFormat,
      'dateFormatLocale': (InterpreterVisitor? _, Object target) => (target as MSource).dateFormatLocale,
      'apiUrl': (InterpreterVisitor? _, Object target) => (target as MSource).apiUrl,
      'additionalParams': (InterpreterVisitor? _, Object target) => (target as MSource).additionalParams,
    },
  );

  final mMangaBridge = BridgedClass(
    nativeType: MManga,
    name: 'MManga',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => MManga(
        author: unwrapBridged(named['author'])?.toString(),
        artist: unwrapBridged(named['artist'])?.toString(),
        genre: named['genre'] == null ? null : stringListFrom(named['genre']),
        imageUrl: unwrapBridged(named['imageUrl'])?.toString(),
        link: unwrapBridged(named['link'])?.toString(),
        name: unwrapBridged(named['name'])?.toString(),
        status: _asStatus(unwrapBridged(named['status'])),
        description: unwrapBridged(named['description'])?.toString(),
        chapters: _asChapters(unwrapBridged(named['chapters'])),
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'name': (InterpreterVisitor? _, Object target) => (target as MManga).name,
      'link': (InterpreterVisitor? _, Object target) => (target as MManga).link,
      'imageUrl': (InterpreterVisitor? _, Object target) => (target as MManga).imageUrl,
      'description': (InterpreterVisitor? _, Object target) => (target as MManga).description,
      'author': (InterpreterVisitor? _, Object target) => (target as MManga).author,
      'artist': (InterpreterVisitor? _, Object target) => (target as MManga).artist,
      'status': (InterpreterVisitor? _, Object target) => (target as MManga).status,
      'genre': (InterpreterVisitor? _, Object target) => (target as MManga).genre,
      'chapters': (InterpreterVisitor? _, Object target) => (target as MManga).chapters,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'name': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).name = unwrapBridged(v)?.toString(),
      'link': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).link = unwrapBridged(v)?.toString(),
      'imageUrl': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).imageUrl = unwrapBridged(v)?.toString(),
      'description': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).description = unwrapBridged(v)?.toString(),
      'author': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).author = unwrapBridged(v)?.toString(),
      'artist': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).artist = unwrapBridged(v)?.toString(),
      'status': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).status = _asStatus(unwrapBridged(v)),
      'genre': (InterpreterVisitor? _, Object target, Object? v) => (target as MManga).genre = stringListFrom(v),
      'chapters': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MManga).chapters = _asChapters(unwrapBridged(v)),
    },
  );

  final mChapterBridge = BridgedClass(
    nativeType: MChapter,
    name: 'MChapter',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => MChapter(
        name: unwrapBridged(named['name'])?.toString(),
        url: unwrapBridged(named['url'])?.toString(),
        dateUpload: unwrapBridged(named['dateUpload'])?.toString(),
        scanlator: unwrapBridged(named['scanlator'])?.toString(),
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'name': (InterpreterVisitor? _, Object target) => (target as MChapter).name,
      'url': (InterpreterVisitor? _, Object target) => (target as MChapter).url,
      'dateUpload': (InterpreterVisitor? _, Object target) => (target as MChapter).dateUpload,
      'scanlator': (InterpreterVisitor? _, Object target) => (target as MChapter).scanlator,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'name': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MChapter).name = unwrapBridged(v)?.toString(),
      'url': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MChapter).url = unwrapBridged(v)?.toString(),
      'dateUpload': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MChapter).dateUpload = unwrapBridged(v)?.toString(),
      'scanlator': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MChapter).scanlator = unwrapBridged(v)?.toString(),
    },
  );

  final mPagesBridge = BridgedClass(
    nativeType: MPages,
    name: 'MPages',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> _) {
        final Object? rawList = argAt(pos, 0);
        final list = <MManga>[
          if (rawList is List<Object?>)
            for (final Object? item in rawList)
              if (item is MManga) item,
        ];
        return MPages(list, boolArg(pos, 1));
      },
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'list': (InterpreterVisitor? _, Object target) => (target as MPages).list,
      'hasNextPage': (InterpreterVisitor? _, Object target) => (target as MPages).hasNextPage,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'list': (InterpreterVisitor? _, Object target, Object? v) {
        final Object? unwrapped = unwrapBridged(v);
        (target as MPages).list = <MManga>[
          if (unwrapped is List<Object?>)
            for (final Object? item in unwrapped)
              if (item is MManga) item,
        ];
      },
      'hasNextPage': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MPages).hasNextPage = unwrapBridged(v) == true,
    },
  );

  final mVideoBridge = BridgedClass(
    nativeType: MVideo,
    name: 'MVideo',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> pos, Map<String, Object?> named) => MVideo(
        strArg(pos, 0),
        strArg(pos, 1),
        strArg(pos, 2, fallback: strArg(pos, 0)),
        headers: named['headers'] == null ? null : stringMapFrom(named['headers']),
        subtitles: _asTracks(unwrapBridged(named['subtitles'])),
        audios: _asTracks(unwrapBridged(named['audios'])),
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'url': (InterpreterVisitor? _, Object target) => (target as MVideo).url,
      'quality': (InterpreterVisitor? _, Object target) => (target as MVideo).quality,
      'originalUrl': (InterpreterVisitor? _, Object target) => (target as MVideo).originalUrl,
      'headers': (InterpreterVisitor? _, Object target) => (target as MVideo).headers,
      'subtitles': (InterpreterVisitor? _, Object target) => (target as MVideo).subtitles,
      'audios': (InterpreterVisitor? _, Object target) => (target as MVideo).audios,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'url': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MVideo).url = unwrapBridged(v)?.toString() ?? '',
      'quality': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MVideo).quality = unwrapBridged(v)?.toString() ?? '',
      'originalUrl': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MVideo).originalUrl = unwrapBridged(v)?.toString() ?? '',
      'headers': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MVideo).headers = v == null ? null : stringMapFrom(v),
      'subtitles': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MVideo).subtitles = _asTracks(unwrapBridged(v)),
      'audios': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MVideo).audios = _asTracks(unwrapBridged(v)),
    },
  );

  final mTrackBridge = BridgedClass(
    nativeType: MTrack,
    name: 'MTrack',
    constructors: <String, BridgedConstructorCallable>{
      '': (InterpreterVisitor _, List<Object?> _, Map<String, Object?> named) => MTrack(
        file: unwrapBridged(named['file'])?.toString(),
        label: unwrapBridged(named['label'])?.toString(),
      ),
    },
    getters: <String, BridgedInstanceGetterAdapter>{
      'file': (InterpreterVisitor? _, Object target) => (target as MTrack).file,
      'label': (InterpreterVisitor? _, Object target) => (target as MTrack).label,
    },
    setters: <String, BridgedInstanceSetterAdapter>{
      'file': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MTrack).file = unwrapBridged(v)?.toString(),
      'label': (InterpreterVisitor? _, Object target, Object? v) =>
          (target as MTrack).label = unwrapBridged(v)?.toString(),
    },
  );

  final mStatusEnum = BridgedEnumDefinition<MStatus>(name: 'MStatus', values: MStatus.values);
  final statusEnumAlias = BridgedEnumDefinition<MStatus>(name: 'Status', values: MStatus.values);

  interpreter
    ..registerBridgedClass(mProviderBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mSourceBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mMangaBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mChapterBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mPagesBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mVideoBridge, mangayomiBridgeLibrary)
    ..registerBridgedClass(mTrackBridge, mangayomiBridgeLibrary)
    ..registerBridgedEnum(mStatusEnum, mangayomiBridgeLibrary)
    ..registerBridgedEnum(statusEnumAlias, mangayomiBridgeLibrary);
}

MStatus _asStatus(Object? raw) => raw is MStatus ? raw : MStatus.fromRaw(raw);

List<MChapter> _asChapters(Object? raw) => <MChapter>[
  if (raw is List<Object?>)
    for (final Object? item in raw)
      if (item is MChapter) item,
];

List<MTrack> _asTracks(Object? raw) => <MTrack>[
  if (raw is List<Object?>)
    for (final Object? item in raw)
      if (item is MTrack) item,
];
