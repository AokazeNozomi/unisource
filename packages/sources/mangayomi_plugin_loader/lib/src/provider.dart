import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/catalog/admission.dart';
import 'package:mangayomi_plugin_loader/src/catalog/catalog.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/mangayomi_dart_isolate.dart';
import 'package:mangayomi_plugin_loader/src/host/extractors/extractor_registry.dart';
import 'package:mangayomi_plugin_loader/src/host/network_client.dart';
import 'package:mangayomi_plugin_loader/src/host/webview_bridge.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_host.dart';
import 'package:mangayomi_plugin_loader/src/javascript/mangayomi_js_isolate.dart';
import 'package:mangayomi_plugin_loader/src/mapping/contract_mapper.dart';
import 'package:mangayomi_plugin_loader/src/models/item_type.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Decides whether a Mangayomi source artifact may run for `(trustKey, fingerprint)`.
typedef MangayomiTrustCheck = Future<TrustFailure?> Function(Uri trustKey, String fingerprint);

/// Mangayomi [SourceProvider]: parses Mangayomi catalogs (`index.json`,
/// `anime_index.json`, `novel_index.json`), admits JS and Dart sources into
/// the artifact cache without multisrc SHA-256 collisions, and runs each
/// opened source in a dedicated killable worker isolate (QuickJS-ng for JS,
/// sandboxed `d4rt` for Dart).
final class MangayomiSourceProvider implements SourceProvider {
  MangayomiSourceProvider({
    required this.client,
    required this.cache,
    required this.trust,
    http.Client? siteClient,
    this.browserPort,
    this.interactionTimeout,
    JsRuntimeLimits? limits,
    this.cloudflareAutoSolveWait = defaultCloudflareAutoSolveWait,
    this.extractors,
    this.hlsProxyResolver,
    this.onLog,
    this.onSecret,
  }) : _siteClient = siteClient ?? client,
       limits = limits ?? JsRuntimeLimits.defaults();

  /// Fetches repository catalogs and extension source files.
  final http.Client client;
  final http.Client _siteClient;
  final ArtifactCache cache;
  final MangayomiTrustCheck trust;
  final BrowserPort? browserPort;
  final Duration? interactionTimeout;
  final JsRuntimeLimits limits;
  final Duration cloudflareAutoSolveWait;
  final MangayomiExtractorRegistry? extractors;
  final MangayomiHlsProxyUrlResolver? hlsProxyResolver;
  final void Function(String line)? onLog;
  final void Function(String secret)? onSecret;

  /// Maximum bytes downloaded for a single catalog or extension source file (64 MiB).
  static const int maxDownloadBytes = 64 * 1024 * 1024;

  final Map<String, MangayomiCatalogEntry> _entries = <String, MangayomiCatalogEntry>{};

  @override
  String get ecosystem => 'mangayomi';

  /// Fetches and parses [repository]'s catalog for [itemType].
  Future<SourceOutcome<MangayomiCatalog>> fetchCatalog(
    Uri repository, {
    MangayomiItemType itemType = MangayomiItemType.manga,
    CancellationToken? cancel,
  }) async {
    if (cancel != null && cancel.isCancelled) {
      return SourceFailed<MangayomiCatalog>(CancelledFailure(cancel.reason ?? 'cancelled'));
    }
    final Uri url = MangayomiCatalog.catalogUrl(repository, itemType: itemType);
    try {
      final ({int statusCode, Uint8List bodyBytes})? response = await _getBoundedWithCancel(url, cancel: cancel);
      if (response == null) {
        return SourceFailed<MangayomiCatalog>(CancelledFailure(cancel?.reason ?? 'cancelled'));
      }
      if (response.statusCode != 200) {
        return SourceFailed<MangayomiCatalog>(SourceErrorFailure('Catalog $url answered HTTP ${response.statusCode}'));
      }
      String? repoJson;
      try {
        final Uri repoUrl = MangayomiCatalog.normalizeRepository(repository).resolve('repo.json');
        final ({int statusCode, Uint8List bodyBytes})? repoRes = await _getBoundedWithCancel(repoUrl, cancel: cancel);
        if (repoRes == null) {
          return SourceFailed<MangayomiCatalog>(CancelledFailure(cancel?.reason ?? 'cancelled'));
        }
        if (repoRes.statusCode == 200) repoJson = utf8.decode(repoRes.bodyBytes, allowMalformed: true);
      } on Object {
        if (cancel != null && cancel.isCancelled) {
          return SourceFailed<MangayomiCatalog>(CancelledFailure(cancel.reason ?? 'cancelled'));
        }
        // Optional repo.json metadata.
      }
      final MangayomiCatalog catalog = MangayomiCatalog.parse(
        repository,
        utf8.decode(response.bodyBytes),
        repoJson: repoJson,
        defaultItemType: itemType,
      );
      for (final MangayomiCatalogEntry entry in catalog.entries) {
        _entries[entry.packageId] = entry;
      }
      return SourceSuccess<MangayomiCatalog>(catalog);
    } on FormatException catch (e) {
      return SourceFailed<MangayomiCatalog>(UnsupportedApiFailure('Catalog $url: ${e.message}'));
    } on Object catch (e) {
      if (cancel != null && cancel.isCancelled) {
        return SourceFailed<MangayomiCatalog>(CancelledFailure(cancel.reason ?? 'cancelled'));
      }
      return SourceFailed<MangayomiCatalog>(SourceErrorFailure('Catalog $url could not be fetched: $e'));
    }
  }

  Future<({int statusCode, Uint8List bodyBytes})?> _getBoundedWithCancel(
    Uri url, {
    CancellationToken? cancel,
    int maxBytes = maxDownloadBytes,
  }) async {
    if (cancel != null && cancel.isCancelled) return null;
    if ((url.scheme != 'http' && url.scheme != 'https') || !url.hasAuthority || url.host.isEmpty) {
      throw HostCallError(
        '[capability-unavailable] Only http and https URLs are allowed',
        details: <String, Object?>{'url': url.toString()},
      );
    }
    final elapsed = Stopwatch()..start();
    final Future<http.StreamedResponse> req = client.send(http.Request('GET', url)).timeout(hostRequestTimeout);
    final http.StreamedResponse? streamed;
    if (cancel == null) {
      streamed = await req;
    } else {
      streamed = await Future.any<http.StreamedResponse?>(<Future<http.StreamedResponse?>>[
        req,
        cancel.whenCancelled.then((_) => null),
      ]);
      if (cancel.isCancelled || streamed == null) {
        unawaited(
          req.then(
            (http.StreamedResponse s) => s.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel(),
            onError: (Object _, StackTrace _) {},
          ),
        );
        return null;
      }
    }
    if (streamed.statusCode != 200) {
      await streamed.stream.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
      return (statusCode: streamed.statusCode, bodyBytes: Uint8List(0));
    }
    final Duration remaining = hostRequestTimeout - elapsed.elapsed;
    final Uint8List bodyBytes = await readBoundedBody(
      streamed,
      maxBytes,
      url: url.toString(),
      timeout: remaining <= Duration.zero ? Duration.zero : remaining,
      cancel: cancel,
    );
    return (statusCode: streamed.statusCode, bodyBytes: bodyBytes);
  }

  /// Catalog entry behind [packageId] seen by [fetchCatalog].
  MangayomiCatalogEntry? entryFor(String packageId) => _entries[packageId];

  /// Downloads [entry]'s extension source file from [MangayomiCatalogEntry.sourceCodeUrl].
  Future<SourceOutcome<Uint8List>> downloadSource(
    MangayomiCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    try {
      final ({int statusCode, Uint8List bodyBytes})? response = await _getBoundedWithCancel(
        entry.sourceCodeUrl,
        cancel: cancel,
      );
      if (response == null) {
        return SourceFailed<Uint8List>(CancelledFailure(cancel?.reason ?? 'cancelled'));
      }
      if (response.statusCode != 200) {
        return SourceFailed<Uint8List>(
          SourceErrorFailure('Source ${entry.sourceCodeUrl} answered HTTP ${response.statusCode}'),
        );
      }
      return SourceSuccess<Uint8List>(response.bodyBytes);
    } on Object catch (e) {
      if (cancel != null && cancel.isCancelled) {
        return SourceFailed<Uint8List>(CancelledFailure(cancel.reason ?? 'cancelled'));
      }
      return SourceFailed<Uint8List>(SourceErrorFailure('Source ${entry.sourceCodeUrl} could not be fetched: $e'));
    }
  }

  /// Admits [bytes] for [entry]: verifies SHA-256, static language shape, and
  /// [trust] decision before staging in [cache]. Returns a
  /// [MangayomiAdmittedArtifact] binding the cached lease to [entry].
  Future<SourceOutcome<MangayomiAdmittedArtifact>> admit(MangayomiCatalogEntry entry, Uint8List bytes) async {
    final binding = ArtifactBinding(
      sha256: mangayomiSourceDigest(bytes),
      kind: entry.language.artifactKind,
      version: entry.version,
    );
    try {
      final ArtifactLease lease = await cache.admit(
        bytes,
        binding: binding,
        profile: mangayomiArtifactProfile(entry.language),
        verifier: (Uint8List b, ArtifactBinding a) => _verify(entry, b, a),
      );
      return SourceSuccess<MangayomiAdmittedArtifact>(MangayomiAdmittedArtifact(lease: lease, entry: entry));
    } on MangayomiAdmissionException catch (e) {
      return SourceFailed<MangayomiAdmittedArtifact>(e.failure);
    } on ArtifactIntegrityException catch (e) {
      return SourceFailed<MangayomiAdmittedArtifact>(ArtifactIncompatibleFailure(e.message));
    }
  }

  Future<void> _verify(MangayomiCatalogEntry entry, Uint8List bytes, ArtifactBinding binding) async {
    final MangayomiSourceLanguage language = admitMangayomiSource(bytes, binding, expectedLanguage: entry.language);
    final Uri key = mangayomiTrustKey(entry.repository, entry.sourceId);
    final String fingerprint = mangayomiTrustFingerprint(language, binding.sha256);
    final TrustFailure? refused = await trust(key, fingerprint);
    if (refused != null) {
      throw MangayomiAdmissionException(
        TrustFailure(refused.reason, 'The source for ${entry.packageId} (${binding.sha256}): ${refused.message}'),
      );
    }
  }

  @override
  Future<SourceOutcome<SourcePackage>> openPackage(
    VerifiedArtifact artifact,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    if (artifact is! MangayomiAdmittedArtifact) {
      return const SourceFailed<SourcePackage>(
        TrustFailure(
          TrustFailureReason.firstSeen,
          'Mangayomi sources must be admitted through MangayomiSourceProvider.admit',
        ),
      );
    }
    final MangayomiCatalogEntry entry = artifact.entry;
    final Uint8List bytes;
    try {
      bytes = await artifact.readVerified();
    } on Object catch (e) {
      return SourceFailed<SourcePackage>(ArtifactIncompatibleFailure('Could not read verified source: $e'));
    }

    final identity = SourceIdentity(
      ecosystem: ecosystem,
      packageId: entry.packageId,
      sourceId: entry.sourceId,
      artifact: artifact.binding,
    );

    void Function()? pauseWorkerDeadline;
    void Function()? resumeWorkerDeadline;
    final BrowserPort? port = browserPort;
    final MangayomiHostBrowser? browser = port == null
        ? null
        : MangayomiHostBrowser.overPort(
            port,
            source: identity,
            interactionTimeout: interactionTimeout,
            cloudflareAutoSolveWait: cloudflareAutoSolveWait,
            pauseDeadline: () => pauseWorkerDeadline?.call(),
            resumeDeadline: () => resumeWorkerDeadline?.call(),
          );
    final mangayomiHttp = MangayomiHttp(
      _siteClient,
      defaultMaxBodyBytes: limits.memoryLimitBytes,
      cloudflareSolver: browser?.solveCloudflare,
    );

    final Duration? maxPauseBudget = interactionTimeout == null ? null : interactionTimeout! * 2;
    final _MangayomiWorkerAdapter adapter = await switch (entry.language) {
      MangayomiSourceLanguage.javascript => () async {
        final MangayomiJsIsolateHost jsHost = await MangayomiJsIsolateHost.spawn(
          limits: limits,
          http: mangayomiHttp,
          browser: browser,
          extractors: extractors,
          hlsProxyResolver: hlsProxyResolver,
          maxPauseBudget: maxPauseBudget,
          onLog: onLog,
          onSecret: onSecret,
        );
        pauseWorkerDeadline = jsHost.pauseDeadline;
        resumeWorkerDeadline = jsHost.resumeDeadline;
        return _JsWorkerAdapter(jsHost);
      }(),
      MangayomiSourceLanguage.dart => () async {
        final MangayomiDartIsolateHost dartHost = await MangayomiDartIsolateHost.spawn(
          limits: limits,
          http: mangayomiHttp,
          browser: browser,
          extractors: extractors,
          hlsProxyResolver: hlsProxyResolver,
          maxPauseBudget: maxPauseBudget,
          onLog: onLog,
          onSecret: onSecret,
        );
        pauseWorkerDeadline = dartHost.pauseDeadline;
        resumeWorkerDeadline = dartHost.resumeDeadline;
        return _DartWorkerAdapter(dartHost);
      }(),
    };

    final SourceOutcome<MangayomiLoadedInfo> loaded = await adapter.load(
      bytes: bytes,
      binding: artifact.binding,
      source: entry.toMSource(),
      sourceId: entry.sourceId,
      settings: settings,
      cancel: cancel,
    );
    switch (loaded) {
      case SourceFailed<MangayomiLoadedInfo>(:final SourceFailure failure):
        await adapter.close();
        return SourceFailed<SourcePackage>(failure);
      case SourceSuccess<MangayomiLoadedInfo>(value: final MangayomiLoadedInfo info):
        final bool usesWebView = _mentions(bytes, 'evaluateJavascriptViaWebview');
        final bool needsBrowser = entry.hasCloudflare || usesWebView;
        final pkg = _MangayomiPackage(adapter, entry.packageId, settings.revision);
        final session = MangayomiSourceSession._(
          package: pkg,
          entry: entry,
          identity: identity,
          loadedInfo: info,
          capabilities: SourceCapabilities(
            operations: <SourceOperation>{
              SourceOperation.search,
              SourceOperation.mangaDetails,
              SourceOperation.chapterList,
              if (entry.itemType == MangayomiItemType.manga) SourceOperation.chapterPages,
              SourceOperation.browse,
              SourceOperation.filters,
              SourceOperation.settings,
              if (needsBrowser && port != null) SourceOperation.browser,
            },
            apiFamilies: <String>{entry.language.wire},
            requiresBrowser: usesWebView,
          ),
        );
        pkg.sessions.add(session);
        return SourceSuccess<SourcePackage>(pkg);
    }
  }

  static bool _mentions(Uint8List bytes, String needle) {
    final List<int> n = needle.codeUnits;
    outer:
    for (var i = 0; i + n.length <= bytes.length; i++) {
      for (var j = 0; j < n.length; j++) {
        if (bytes[i + j] != n[j]) continue outer;
      }
      return true;
    }
    return false;
  }
}

/// Mangayomi session implementing [ReaderSourceSession] and exposing Mangayomi's
/// full media API (`fetchVideos`, `fetchHtmlContent`, `cleanHtmlContent`,
/// `fetchSourcePreferences`, `fetchHeaders`) for future video/novel/game hosts.
final class MangayomiSourceSession implements ReaderSourceSession {
  MangayomiSourceSession._({
    required this._package,
    required this.entry,
    required this.identity,
    required MangayomiLoadedInfo loadedInfo,
    required this.capabilities,
  }) : _supportsLatest = loadedInfo.supportsLatest,
       _baseUrl = loadedInfo.baseUrl,
       _defaultHeaders = Map<String, String>.unmodifiable(loadedInfo.headers),
       _preferences = List<SourcePreference>.unmodifiable(loadedInfo.preferences);

  final _MangayomiPackage _package;
  final MangayomiCatalogEntry entry;
  final bool _supportsLatest;
  final String _baseUrl;
  final Map<String, String> _defaultHeaders;
  final List<SourcePreference> _preferences;

  @override
  final SourceIdentity identity;

  @override
  String get displayName => entry.name;

  @override
  final SourceCapabilities capabilities;

  @override
  String get settingsRevision => _package.settingsRevision;

  /// Content type declared by the Mangayomi catalog (`manga`, `anime`, `novel`, `game`).
  MangayomiItemType get itemType => entry.itemType;

  /// Extension implementation language (`javascript` or `dart`).
  MangayomiSourceLanguage get sourceLanguage => entry.language;

  /// Whether the extension reports `supportsLatest == true`.
  bool get supportsLatest => _supportsLatest;

  /// Resolved base URL reported by the extension (or catalog fallback).
  String get baseUrl => _baseUrl;

  bool _closed = false;

  SourceFailed<T>? _guard<T>({SourceOperation? operation, NativeMangaRef? ref}) => guardSessionCall<T>(
    this,
    isClosed: _closed || _package.isClosed,
    operation: operation,
    ref: ref,
    closedFailure: const CancelledFailure('Mangayomi session is closed'),
  );

  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) async {
    if (_guard<void>() case final SourceFailed<void> failed) return failed;
    final SourceOutcome<void> updated = await _package.worker.updateSettings(settings, cancel: cancel);
    if (updated is SourceSuccess<void>) _package.settingsRevision = settings.revision;
    return updated;
  }

  @override
  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel}) async {
    if (_guard<SearchPage>(operation: SourceOperation.search) case final SourceFailed<SearchPage> failed) return failed;
    final SourceOutcome<int> parsed = parsePositivePageCursor(request.cursor, ecosystem: 'Mangayomi');
    if (parsed case SourceFailed<int>(:final SourceFailure failure)) return SourceFailed<SearchPage>(failure);
    final int page = parsed.valueOrNull!;
    final String rev = _package.settingsRevision;
    var filters = const <Object?>[];
    final SourceOutcome<List<Object?>> base = await _package.worker.getFilterList(cancel: cancel);
    switch (base) {
      case SourceSuccess<List<Object?>>(:final List<Object?> value):
        filters = request.filters.isEmpty ? value : MangayomiContractMapper.applyFilterValues(value, request.filters);
      case SourceFailed<List<Object?>>(:final SourceFailure failure):
        if (request.filters.isNotEmpty) return SourceFailed<SearchPage>(failure);
    }
    final SourceOutcome<MPages> result = await _package.worker.search(request.query, page, filters, cancel: cancel);
    return result.map(
      (MPages p) => MangayomiContractMapper.toSearchPage(
        pages: p,
        identity: identity,
        settingsRevision: rev,
        page: page,
        warnings: _compatWarnings(),
      ),
    );
  }

  @override
  Future<SourceOutcome<MangaSnapshot>> fetchManga(NativeMangaRef ref, {CancellationToken? cancel}) async {
    if (_guard<MangaSnapshot>(operation: SourceOperation.mangaDetails, ref: ref)
        case final SourceFailed<MangaSnapshot> failed) {
      return failed;
    }
    final SourceOutcome<MManga> detail = await _package.worker.getDetail(ref.mangaId, cancel: cancel);
    return detail.map(
      (MManga m) => MangayomiContractMapper.toMangaSnapshot(
        ref: ref,
        detail: m,
        sourceRating: entry.contentRating,
        baseUrl: _baseUrl,
      ),
    );
  }

  @override
  Future<SourceOutcome<SearchPage>> browse(BrowseRequest request, {CancellationToken? cancel}) async {
    if (_guard<SearchPage>(operation: SourceOperation.browse) case final SourceFailed<SearchPage> failed) return failed;
    if (request.filters.isNotEmpty) {
      return search(
        SearchRequest(query: '', cursor: request.cursor, filters: request.filters),
        cancel: cancel,
      );
    }
    if (request.mode == BrowseMode.listing) {
      return SourceFailed<SearchPage>(
        CapabilityUnavailableFailure(
          'browse',
          'Mangayomi sources do not expose custom named listing "${request.listingId ?? ''}"',
        ),
      );
    }
    final SourceOutcome<int> parsed = parsePositivePageCursor(request.cursor, ecosystem: 'Mangayomi');
    if (parsed case SourceFailed<int>(:final SourceFailure failure)) return SourceFailed<SearchPage>(failure);
    final int page = parsed.valueOrNull!;
    final String rev = _package.settingsRevision;
    if (request.mode == BrowseMode.latest) {
      if (!_supportsLatest) {
        return const SourceFailed<SearchPage>(
          CapabilityUnavailableFailure('browse', 'Source does not support latest updates'),
        );
      }
      final SourceOutcome<MPages> latest = await _package.worker.getLatestUpdates(page, cancel: cancel);
      return latest.map(
        (MPages p) => MangayomiContractMapper.toSearchPage(
          pages: p,
          identity: identity,
          settingsRevision: rev,
          page: page,
          warnings: _compatWarnings(),
        ),
      );
    }
    final SourceOutcome<MPages> popular = await _package.worker.getPopular(page, cancel: cancel);
    return popular.map(
      (MPages p) => MangayomiContractMapper.toSearchPage(
        pages: p,
        identity: identity,
        settingsRevision: rev,
        page: page,
        warnings: _compatWarnings(),
      ),
    );
  }

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({CancellationToken? cancel}) async {
    if (_guard<List<CatalogListing>>(operation: SourceOperation.browse)
        case final SourceFailed<List<CatalogListing>> failed) {
      return failed;
    }
    return SourceSuccess<List<CatalogListing>>(<CatalogListing>[
      const CatalogListing(id: 'popular', name: 'Popular'),
      if (_supportsLatest) const CatalogListing(id: 'latest', name: 'Latest'),
    ]);
  }

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({CancellationToken? cancel}) async {
    if (_guard<List<SourceFilterDescriptor>>(operation: SourceOperation.filters)
        case final SourceFailed<List<SourceFilterDescriptor>> failed) {
      return failed;
    }
    final SourceOutcome<List<Object?>> raw = await _package.worker.getFilterList(cancel: cancel);
    return raw.map(MangayomiContractMapper.toFilterDescriptors);
  }

  @override
  Future<SourceOutcome<ChapterPageList>> fetchChapterPages(
    NativeMangaRef manga,
    NativeChapter chapter, {
    CancellationToken? cancel,
  }) async {
    if (_guard<ChapterPageList>(operation: SourceOperation.chapterPages, ref: manga)
        case final SourceFailed<ChapterPageList> failed) {
      return failed;
    }
    final String chapterUrl = (chapter.context['url'] as String?) ?? chapter.chapterId;
    final SourceOutcome<List<MPageUrl>> pages = await _package.worker.getPageList(chapterUrl, cancel: cancel);
    return pages.map(
      (List<MPageUrl> list) => MangayomiContractMapper.toChapterPageList(list, sourceHeaders: _defaultHeaders),
    );
  }

  /// Mangayomi anime API: calls `getVideoList(url)`.
  Future<SourceOutcome<List<MVideo>>> fetchVideos(String episodeUrl, {CancellationToken? cancel}) async {
    if (_guard<List<MVideo>>() case final SourceFailed<List<MVideo>> failed) return failed;
    return _package.worker.getVideoList(episodeUrl, cancel: cancel);
  }

  /// Mangayomi novel API: calls `getHtmlContent(name, url)`.
  Future<SourceOutcome<String>> fetchHtmlContent(String name, String chapterUrl, {CancellationToken? cancel}) async {
    if (_guard<String>() case final SourceFailed<String> failed) return failed;
    return _package.worker.getHtmlContent(name, chapterUrl, cancel: cancel);
  }

  /// Mangayomi novel API: calls `cleanHtmlContent(html)`.
  Future<SourceOutcome<String>> cleanHtmlContent(String html, {CancellationToken? cancel}) async {
    if (_guard<String>() case final SourceFailed<String> failed) return failed;
    return _package.worker.cleanHtmlContent(html, cancel: cancel);
  }

  /// Mangayomi source preference schema (`getSourcePreferences()`).
  Future<SourceOutcome<List<SourcePreference>>> fetchSourcePreferences({CancellationToken? cancel}) async {
    if (_guard<List<SourcePreference>>() case final SourceFailed<List<SourcePreference>> failed) return failed;
    if (_preferences.isNotEmpty) return SourceSuccess<List<SourcePreference>>(_preferences);
    return _package.worker.getSourcePreferences(cancel: cancel);
  }

  /// Mangayomi HTTP headers (`getHeaders(url)`).
  Future<SourceOutcome<Map<String, String>>> fetchHeaders({String? url, CancellationToken? cancel}) async {
    if (_guard<Map<String, String>>() case final SourceFailed<Map<String, String>> failed) return failed;
    return _package.worker.getHeaders(url ?? _baseUrl, cancel: cancel);
  }

  List<String> _compatWarnings() {
    final String? w = entry.compatibilityWarning();
    return w == null ? const <String>[] : <String>[w];
  }

  @override
  Future<void> close() async {
    _closed = true;
  }
}

final class _MangayomiPackage implements SourcePackage {
  _MangayomiPackage(this.worker, this.packageId, this.settingsRevision);

  final _MangayomiWorkerAdapter worker;

  @override
  final String packageId;

  String settingsRevision;

  @override
  final List<SourceSession> sessions = <SourceSession>[];

  bool _closed = false;
  bool get isClosed => _closed;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await worker.close();
  }
}

abstract interface class _MangayomiWorkerAdapter {
  Future<SourceOutcome<MangayomiLoadedInfo>> load({
    required Uint8List bytes,
    required ArtifactBinding binding,
    required MSource source,
    required String sourceId,
    required SettingsSnapshot settings,
    CancellationToken? cancel,
  });
  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel});
  Future<SourceOutcome<Map<String, String>>> getHeaders(String url, {CancellationToken? cancel});
  Future<SourceOutcome<MPages>> getPopular(int page, {CancellationToken? cancel});
  Future<SourceOutcome<MPages>> getLatestUpdates(int page, {CancellationToken? cancel});
  Future<SourceOutcome<MPages>> search(String query, int page, List<Object?> filters, {CancellationToken? cancel});
  Future<SourceOutcome<MManga>> getDetail(String url, {CancellationToken? cancel});
  Future<SourceOutcome<List<MPageUrl>>> getPageList(String url, {CancellationToken? cancel});
  Future<SourceOutcome<List<MVideo>>> getVideoList(String url, {CancellationToken? cancel});
  Future<SourceOutcome<String>> getHtmlContent(String name, String url, {CancellationToken? cancel});
  Future<SourceOutcome<String>> cleanHtmlContent(String html, {CancellationToken? cancel});
  Future<SourceOutcome<List<Object?>>> getFilterList({CancellationToken? cancel});
  Future<SourceOutcome<List<SourcePreference>>> getSourcePreferences({CancellationToken? cancel});
  Future<void> close();
}

final class _JsWorkerAdapter implements _MangayomiWorkerAdapter {
  _JsWorkerAdapter(this._host);

  final MangayomiJsIsolateHost _host;

  @override
  Future<SourceOutcome<MangayomiLoadedInfo>> load({
    required Uint8List bytes,
    required ArtifactBinding binding,
    required MSource source,
    required String sourceId,
    required SettingsSnapshot settings,
    CancellationToken? cancel,
  }) => _host.load(
    bytes: bytes,
    binding: binding,
    source: source,
    sourceId: sourceId,
    settings: settings,
    cancel: cancel,
  );

  @override
  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) =>
      _host.updateSettings(settings, cancel: cancel);

  @override
  Future<SourceOutcome<Map<String, String>>> getHeaders(String url, {CancellationToken? cancel}) =>
      _host.getHeaders(url, cancel: cancel);

  @override
  Future<SourceOutcome<MPages>> getPopular(int page, {CancellationToken? cancel}) =>
      _host.getPopular(page, cancel: cancel);

  @override
  Future<SourceOutcome<MPages>> getLatestUpdates(int page, {CancellationToken? cancel}) =>
      _host.getLatestUpdates(page, cancel: cancel);

  @override
  Future<SourceOutcome<MPages>> search(String query, int page, List<Object?> filters, {CancellationToken? cancel}) =>
      _host.search(query, page, filters, cancel: cancel);

  @override
  Future<SourceOutcome<MManga>> getDetail(String url, {CancellationToken? cancel}) =>
      _host.getDetail(url, cancel: cancel);

  @override
  Future<SourceOutcome<List<MPageUrl>>> getPageList(String url, {CancellationToken? cancel}) =>
      _host.getPageList(url, cancel: cancel);

  @override
  Future<SourceOutcome<List<MVideo>>> getVideoList(String url, {CancellationToken? cancel}) =>
      _host.getVideoList(url, cancel: cancel);

  @override
  Future<SourceOutcome<String>> getHtmlContent(String name, String url, {CancellationToken? cancel}) =>
      _host.getHtmlContent(name, url, cancel: cancel);

  @override
  Future<SourceOutcome<String>> cleanHtmlContent(String html, {CancellationToken? cancel}) =>
      _host.cleanHtmlContent(html, cancel: cancel);

  @override
  Future<SourceOutcome<List<Object?>>> getFilterList({CancellationToken? cancel}) =>
      _host.getFilterList(cancel: cancel);

  @override
  Future<SourceOutcome<List<SourcePreference>>> getSourcePreferences({CancellationToken? cancel}) =>
      _host.getSourcePreferences(cancel: cancel);

  @override
  Future<void> close() => _host.close();
}

final class _DartWorkerAdapter implements _MangayomiWorkerAdapter {
  _DartWorkerAdapter(this._host);

  final MangayomiDartIsolateHost _host;

  @override
  Future<SourceOutcome<MangayomiLoadedInfo>> load({
    required Uint8List bytes,
    required ArtifactBinding binding,
    required MSource source,
    required String sourceId,
    required SettingsSnapshot settings,
    CancellationToken? cancel,
  }) => _host.load(
    bytes: bytes,
    binding: binding,
    source: source,
    sourceId: sourceId,
    settings: settings,
    cancel: cancel,
  );

  @override
  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) =>
      _host.updateSettings(settings, cancel: cancel);

  @override
  Future<SourceOutcome<Map<String, String>>> getHeaders(String url, {CancellationToken? cancel}) =>
      _host.getHeaders(url, cancel: cancel);

  @override
  Future<SourceOutcome<MPages>> getPopular(int page, {CancellationToken? cancel}) =>
      _host.getPopular(page, cancel: cancel);

  @override
  Future<SourceOutcome<MPages>> getLatestUpdates(int page, {CancellationToken? cancel}) =>
      _host.getLatestUpdates(page, cancel: cancel);

  @override
  Future<SourceOutcome<MPages>> search(String query, int page, List<Object?> filters, {CancellationToken? cancel}) =>
      _host.search(query, page, filters, cancel: cancel);

  @override
  Future<SourceOutcome<MManga>> getDetail(String url, {CancellationToken? cancel}) =>
      _host.getDetail(url, cancel: cancel);

  @override
  Future<SourceOutcome<List<MPageUrl>>> getPageList(String url, {CancellationToken? cancel}) =>
      _host.getPageList(url, cancel: cancel);

  @override
  Future<SourceOutcome<List<MVideo>>> getVideoList(String url, {CancellationToken? cancel}) =>
      _host.getVideoList(url, cancel: cancel);

  @override
  Future<SourceOutcome<String>> getHtmlContent(String name, String url, {CancellationToken? cancel}) =>
      _host.getHtmlContent(name, url, cancel: cancel);

  @override
  Future<SourceOutcome<String>> cleanHtmlContent(String html, {CancellationToken? cancel}) =>
      _host.cleanHtmlContent(html, cancel: cancel);

  @override
  Future<SourceOutcome<List<Object?>>> getFilterList({CancellationToken? cancel}) =>
      _host.getFilterList(cancel: cancel);

  @override
  Future<SourceOutcome<List<SourcePreference>>> getSourcePreferences({CancellationToken? cancel}) =>
      _host.getSourcePreferences(cancel: cancel);

  @override
  Future<void> close() => _host.close();
}
