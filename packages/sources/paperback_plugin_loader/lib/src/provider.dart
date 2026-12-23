import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:paperback_plugin_loader/src/admission.dart';
import 'package:paperback_plugin_loader/src/catalog.dart';
import 'package:paperback_plugin_loader/src/host/network.dart';
import 'package:paperback_plugin_loader/src/paperback_runtime.dart';
import 'package:paperback_plugin_loader/src/runtime/bounded_body.dart';
import 'package:paperback_plugin_loader/src/runtime/paperback_isolate.dart';
import 'package:paperback_plugin_loader/src/runtime/promise_bridge.dart';
import 'package:paperback_plugin_loader/src/runtime/runtime_limits.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Decides whether a bundle may run, asked for its `(trustKey, fingerprint)`
/// pair (KTD6): `null` admits it, a [TrustFailure] refuses it with its reason.
typedef PaperbackTrustCheck = Future<TrustFailure?> Function(Uri trustKey, String fingerprint);

/// The cache profile of admitted Paperback bundles.
ArtifactProfile paperbackArtifactProfile(PaperbackApiFamily family) =>
    ArtifactProfile(producer: 'paperback-bundle', converterVersion: '1', hostCompatibility: family.wire);

/// Paperback [SourceProvider]: discovers repository catalogs, admits bundles
/// through trust and digest checks into the artifact cache, and runs each
/// opened bundle in a dedicated QuickJS worker isolate (like Aidoku).
final class PaperbackSourceProvider implements SourceProvider {
  PaperbackSourceProvider({
    required this.client,
    required this.cache,
    required this.trust,
    http.Client? siteClient,
    this.browserPort,
    this.interactionTimeout,
    PaperbackRuntimeLimits? limits,
    this.cloudflareAutoSolveWait = paperbackCloudflareAutoSolveWait,
    this.onLog,
  }) : _siteClient = siteClient ?? client,
       limits = limits ?? PaperbackRuntimeLimits.defaults();

  /// Fetches catalogs and bundles.
  final http.Client client;
  final http.Client _siteClient;
  final ArtifactCache cache;
  final PaperbackTrustCheck trust;
  final BrowserPort? browserPort;
  final Duration? interactionTimeout;
  final PaperbackRuntimeLimits limits;
  final Duration cloudflareAutoSolveWait;
  final void Function(String line)? onLog;

  /// Maximum bytes downloaded for a single catalog or bundle file (64 MiB).
  static const int maxDownloadBytes = 64 * 1024 * 1024;

  final Map<String, PaperbackCatalogEntry> _admitted = <String, PaperbackCatalogEntry>{};
  final Map<String, PaperbackCatalogEntry> _entries = <String, PaperbackCatalogEntry>{};

  @override
  String get ecosystem => 'paperback';

  Future<({int statusCode, Uint8List bodyBytes})?> _getBounded(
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

  /// Fetches and parses [repository]'s catalog.
  Future<SourceOutcome<PaperbackCatalog>> fetchCatalog(Uri repository, {CancellationToken? cancel}) async {
    if (cancel != null && cancel.isCancelled) {
      return SourceFailed<PaperbackCatalog>(CancelledFailure(cancel.reason ?? 'cancelled'));
    }
    final Uri url = PaperbackCatalog.catalogUrl(repository);
    try {
      final ({int statusCode, Uint8List bodyBytes})? response = await _getBounded(url, cancel: cancel);
      if (response == null) {
        return SourceFailed<PaperbackCatalog>(CancelledFailure(cancel?.reason ?? 'cancelled'));
      }
      if (response.statusCode != 200) {
        return SourceFailed<PaperbackCatalog>(SourceErrorFailure('Catalog $url answered HTTP ${response.statusCode}'));
      }
      final PaperbackCatalog catalog = PaperbackCatalog.parse(repository, utf8.decode(response.bodyBytes));
      for (final PaperbackCatalogEntry e in catalog.entries) {
        _entries[e.packageId] = e;
      }
      return SourceSuccess<PaperbackCatalog>(catalog);
    } on FormatException catch (e) {
      return SourceFailed<PaperbackCatalog>(UnsupportedApiFailure('Catalog $url: ${e.message}'));
    } on Object catch (e) {
      if (cancel != null && cancel.isCancelled) {
        return SourceFailed<PaperbackCatalog>(CancelledFailure(cancel.reason ?? 'cancelled'));
      }
      return SourceFailed<PaperbackCatalog>(SourceErrorFailure('Catalog $url could not be fetched: $e'));
    }
  }

  /// The catalog entry behind a package ID seen by [fetchCatalog].
  PaperbackCatalogEntry? entryFor(String packageId) => _entries[packageId];

  /// Downloads [entry]'s bundle from its installation entry point.
  Future<SourceOutcome<Uint8List>> downloadBundle(
    PaperbackCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    try {
      final ({int statusCode, Uint8List bodyBytes})? response = await _getBounded(
        entry.bundleUrl,
        cancel: cancel,
      );
      if (response == null) {
        return SourceFailed<Uint8List>(CancelledFailure(cancel?.reason ?? 'cancelled'));
      }
      if (response.statusCode != 200) {
        return SourceFailed<Uint8List>(
          SourceErrorFailure('Bundle ${entry.bundleUrl} answered HTTP ${response.statusCode}'),
        );
      }
      return SourceSuccess<Uint8List>(response.bodyBytes);
    } on Object catch (e) {
      if (cancel != null && cancel.isCancelled) {
        return SourceFailed<Uint8List>(CancelledFailure(cancel.reason ?? 'cancelled'));
      }
      return SourceFailed<Uint8List>(SourceErrorFailure('Bundle ${entry.bundleUrl} could not be fetched: $e'));
    }
  }

  /// Admits [bytes] as [entry]'s bundle: trust check, static family check, and
  /// staging in the cache. Nothing is evaluated.
  Future<SourceOutcome<ArtifactLease>> admit(PaperbackCatalogEntry entry, Uint8List bytes) async {
    final binding = ArtifactBinding(
      sha256: bundleDigest(bytes),
      kind: entry.family.artifactKind,
      version: entry.version,
    );
    try {
      final ArtifactLease lease = await cache.admit(
        bytes,
        binding: binding,
        profile: paperbackArtifactProfile(entry.family),
        verifier: (Uint8List b, ArtifactBinding a) => _verify(entry, b, a),
      );
      _admitted[binding.sha256] = entry;
      return SourceSuccess<ArtifactLease>(lease);
    } on BundleAdmissionException catch (e) {
      return SourceFailed<ArtifactLease>(e.failure);
    } on ArtifactIntegrityException catch (e) {
      return SourceFailed<ArtifactLease>(ArtifactIncompatibleFailure(e.message));
    }
  }

  Future<void> _verify(PaperbackCatalogEntry entry, Uint8List bytes, ArtifactBinding binding) async {
    final PaperbackApiFamily family = admitBundle(bytes, binding);
    final Uri key = bundleTrustKey(entry.repository, entry.sourceId);
    final String fingerprint = bundleTrustFingerprint(family, binding.sha256);
    final TrustFailure? refused = await trust(key, fingerprint);
    if (refused != null) {
      throw BundleAdmissionException(
        TrustFailure(refused.reason, 'The bundle for ${entry.packageId} (${binding.sha256}): ${refused.message}'),
      );
    }
  }

  @override
  Future<SourceOutcome<SourcePackage>> openPackage(
    VerifiedArtifact artifact,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    final PaperbackCatalogEntry? entry = _admitted[artifact.binding.sha256];
    if (artifact is! ArtifactLease || entry == null) {
      return const SourceFailed<SourcePackage>(
        TrustFailure(
          TrustFailureReason.firstSeen,
          'Paperback bundles must be admitted through PaperbackSourceProvider.admit',
        ),
      );
    }
    final Uint8List bytes;
    try {
      bytes = await artifact.readVerified();
    } on Object catch (e) {
      return SourceFailed<SourcePackage>(ArtifactIncompatibleFailure('Could not read verified bundle: $e'));
    }
    PaperbackIsolateHost? spawnedHost;
    final BrowserPort? port = browserPort;
    final PaperbackHostBrowser? browser = port == null
        ? null
        : PaperbackHostBrowser.overPort(
            port,
            identityFor: (String sourceId) => SourceIdentity(
              ecosystem: ecosystem,
              packageId: entry.packageId,
              sourceId: sourceId,
              artifact: artifact.binding,
            ),
            resultTimeout: limits.operationDeadline,
            interactionTimeout: interactionTimeout,
            cloudflareAutoSolveWait: cloudflareAutoSolveWait,
            pauseDeadline: () => spawnedHost?.pauseDeadline(),
            resumeDeadline: () => spawnedHost?.resumeDeadline(),
          );
    final PaperbackIsolateHost isolateHost = spawnedHost = await PaperbackIsolateHost.spawn(
      limits: limits,
      http: PaperbackHttp(_siteClient),
      browser: browser,
      maxPauseBudget: interactionTimeout == null ? null : interactionTimeout! * 2,
      onLog: onLog,
    );
    final SourceOutcome<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})> loaded = await isolateHost
        .load(
          bytes: bytes,
          binding: artifact.binding,
          settings: settings,
          apiFamily: entry.family.wire,
          cancel: cancel,
        );
    switch (loaded) {
      case SourceFailed<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})>(
        :final SourceFailure failure,
      ):
        await isolateHost.close();
        return SourceFailed<SourcePackage>(failure);
      case SourceSuccess<({PaperbackApiFamily family, List<PaperbackLoadedSource> sources})>(:final value):
        final bool usesBrowser = _mentions(bytes, 'executeInWebView');
        final bool bypasses = _mentions(bytes, 'getCloudflareBypassRequestAsync');
        final pkg = _PaperbackPackage(
          isolateHost,
          entry.packageId,
          value.family,
          settings.revision,
        );
        pkg.sessions.addAll(<SourceSession>[
          for (final PaperbackLoadedSource s in value.sources)
            _PaperbackSession(
              package: pkg,
              identity: SourceIdentity(
                ecosystem: ecosystem,
                packageId: entry.packageId,
                sourceId: s.sourceId,
                artifact: artifact.binding,
              ),
              displayName: entry.name,
              capabilities: SourceCapabilities(
                operations: <SourceOperation>{
                  SourceOperation.search,
                  SourceOperation.mangaDetails,
                  SourceOperation.chapterList,
                  SourceOperation.chapterPages,
                  SourceOperation.browse,
                  SourceOperation.filters,
                  SourceOperation.settings,
                  if ((usesBrowser || bypasses) && port != null) SourceOperation.browser,
                },
                apiFamilies: <String>{value.family.wire},
                requiresBrowser: usesBrowser,
              ),
            ),
        ]);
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

final class _PaperbackPackage implements SourcePackage {
  _PaperbackPackage(this.host, this.packageId, this.family, this.settingsRevision);

  final PaperbackIsolateHost host;

  @override
  final String packageId;

  final PaperbackApiFamily family;
  String settingsRevision;

  @override
  final List<SourceSession> sessions = <SourceSession>[];

  bool _closed = false;
  bool get isClosed => _closed;

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await host.close();
  }
}

final class _PaperbackSession implements ReaderSourceSession {
  _PaperbackSession({
    required this.package,
    required this.identity,
    required this.displayName,
    required this.capabilities,
  });

  final _PaperbackPackage package;

  @override
  final SourceIdentity identity;

  @override
  final String displayName;

  @override
  final SourceCapabilities capabilities;

  @override
  String get settingsRevision => package.settingsRevision;

  bool _closed = false;

  SourceFailed<T>? _guard<T>({SourceOperation? operation, NativeMangaRef? ref}) => guardSessionCall<T>(
    this,
    isClosed: _closed || package.isClosed,
    operation: operation,
    ref: ref,
    closedFailure: const CancelledFailure('Paperback session is closed'),
  );

  Future<SourceOutcome<void>> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) async {
    if (_guard<void>() case final SourceFailed<void> failed) return failed;
    final SourceOutcome<void> updated = await package.host.updateSettings(
      settings,
      cancel: cancel,
    );
    if (updated is SourceSuccess<void>) package.settingsRevision = settings.revision;
    return updated;
  }

  @override
  Future<SourceOutcome<SearchPage>> search(SearchRequest request, {CancellationToken? cancel}) async {
    if (_guard<SearchPage>(operation: SourceOperation.search) case final SourceFailed<SearchPage> failed) return failed;
    final String rev = package.settingsRevision;
    final SourceOutcome<PaperbackSearchPage> page = await package.host.search(
      identity.sourceId,
      request.query,
      request.cursor,
      filters: request.filters,
      cancel: cancel,
    );
    return page.map(
      (PaperbackSearchPage p) => p.toSearchPage(identity: identity, settingsRevision: rev, family: package.family),
    );
  }

  @override
  Future<SourceOutcome<MangaSnapshot>> fetchManga(NativeMangaRef ref, {CancellationToken? cancel}) async {
    if (_guard<MangaSnapshot>(operation: SourceOperation.mangaDetails, ref: ref)
        case final SourceFailed<MangaSnapshot> failed) {
      return failed;
    }
    final SourceOutcome<PaperbackDetailsResult> details = await package.host.details(
      identity.sourceId,
      ref.mangaId,
      cancel: cancel,
    );
    return details.map(
      (PaperbackDetailsResult d) => MangaSnapshot(
        ref: ref,
        metadata: d.metadata,
        chapters: d.chapters,
      ),
    );
  }

  @override
  Future<SourceOutcome<SearchPage>> browse(BrowseRequest request, {CancellationToken? cancel}) async {
    if (_guard<SearchPage>(operation: SourceOperation.browse) case final SourceFailed<SearchPage> failed) return failed;
    final String rev = package.settingsRevision;
    final SourceOutcome<PaperbackSearchPage> page = await package.host.browse(
      identity.sourceId,
      request.mode.name,
      request.listingId,
      request.cursor,
      filters: request.filters,
      cancel: cancel,
    );
    return page.map(
      (PaperbackSearchPage p) => p.toSearchPage(identity: identity, settingsRevision: rev, family: package.family),
    );
  }

  @override
  Future<SourceOutcome<List<CatalogListing>>> fetchListings({CancellationToken? cancel}) async {
    if (_guard<List<CatalogListing>>(operation: SourceOperation.browse)
        case final SourceFailed<List<CatalogListing>> failed) {
      return failed;
    }
    return package.host.listings(identity.sourceId, cancel: cancel);
  }

  @override
  Future<SourceOutcome<List<SourceFilterDescriptor>>> fetchFilters({CancellationToken? cancel}) async {
    if (_guard<List<SourceFilterDescriptor>>(operation: SourceOperation.filters)
        case final SourceFailed<List<SourceFilterDescriptor>> failed) {
      return failed;
    }
    return package.host.filters(identity.sourceId, cancel: cancel);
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
    final chapterContext = <String, Object?>{
      if (chapter.title != null) 'title': chapter.title,
      if (chapter.chapterNumber != null) 'chapNum': chapter.chapterNumber,
      if (chapter.volumeNumber != null) 'volume': chapter.volumeNumber,
      if (chapter.language != null) 'langCode': chapter.language,
      if (chapter.scanlators.isNotEmpty) 'version': chapter.scanlators.first,
      ...chapter.context,
    };
    return package.host.chapterPages(
      identity.sourceId,
      manga.mangaId,
      chapter.chapterId,
      chapterContext: chapterContext,
      cancel: cancel,
    );
  }

  @override
  Future<void> close() async {
    _closed = true;
  }
}
