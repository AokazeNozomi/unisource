import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:paperback_plugin_loader/paperback_plugin_loader.dart';
import 'package:unisource/src/loaders/bounded_http.dart';
import 'package:unisource/src/loaders/package_session_closer.dart';
import 'package:unisource/src/loaders/trust_gate.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Unified [UnisourceLoader] for Paperback 0.8 and 0.9 QuickJS repositories.
final class PaperbackUnisourceLoader extends UnisourceLoader {
  PaperbackUnisourceLoader({
    required this.client,
    required ArtifactCache artifacts,
    http.Client? siteClient,
    BrowserPort? browserPort,
    Duration? interactionTimeout,
    PaperbackRuntimeLimits? limits,
    BackgroundGate? gate,
    void Function(String line)? onLog,
    UnisourceTrustGate trust = const AllowAllTrustGate(),
    this.maxDownloadBytes = defaultMaxDownloadBytes,
    this.downloadTimeout = defaultDownloadTimeout,
    super.cache,
    super.settingsFor,
    super.onSettings,
  }) : assert(maxDownloadBytes > 0, 'maxDownloadBytes must be positive') {
    final boundedClient = BoundedHttpClient(
      client,
      maxBytes: maxDownloadBytes,
      timeout: downloadTimeout,
    );
    _rawProvider = PaperbackSourceProvider(
      client: boundedClient,
      siteClient: siteClient ?? client,
      cache: artifacts,
      browserPort: browserPort,
      interactionTimeout: interactionTimeout,
      limits: limits,
      onLog: onLog,
      trust: (Uri key, String fingerprint) => trust.check(ecosystem, key, fingerprint),
    );
    _openProvider = gate == null ? _rawProvider : gate.provider(_rawProvider);
  }

  final http.Client client;
  final int maxDownloadBytes;
  final Duration downloadTimeout;
  late final PaperbackSourceProvider _rawProvider;
  late final SourceProvider _openProvider;

  @override
  String get ecosystem => 'paperback';

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    final entries = <UnisourceCatalogEntry>[];
    for (final url in repositoryUrls) {
      if (cancel?.isCancelled ?? false) break;
      final Uri uri;
      try {
        uri = Uri.parse(url);
      } on FormatException catch (e) {
        onWarning?.call('Invalid Paperback repository URL "$url": $e');
        continue;
      }
      if (!isAllowedHttpUri(uri)) {
        onWarning?.call('Disallowed Paperback repository URL "$url": only http and https URLs with a host are allowed');
        continue;
      }
      final SourceOutcome<PaperbackCatalog> catalog = await _rawProvider.fetchCatalog(uri, cancel: cancel);
      switch (catalog) {
        case SourceFailed<PaperbackCatalog>(:final SourceFailure failure):
          onWarning?.call('Failed to fetch Paperback repository $url: ${failure.message}');
        case SourceSuccess<PaperbackCatalog>(:final PaperbackCatalog value):
          for (final PaperbackCatalogEntry item in value.entries) {
            entries.add(_toCatalogEntry(item));
          }
      }
    }
    return entries;
  }

  static UnisourceCatalogEntry _toCatalogEntry(PaperbackCatalogEntry item) => UnisourceCatalogEntry(
    id: item.packageId,
    name: item.name,
    ecosystem: 'paperback',
    version: item.version.startsWith('v') ? item.version : 'v${item.version}',
    cacheKey: 'paperback:${item.repository}:${item.sourceId}:${item.version}',
    languages: item.languages,
    contentRating: item.contentRating,
    repositoryUrl: item.repository.toString(),
    apiFamily: item.family.wire,
    sourceIds: <String>[item.sourceId],
    extra: <String, Object?>{
      'sourceId': item.sourceId,
      'bundleUrl': item.bundleUrl.toString(),
      'rawVersion': item.version,
    },
  );

  PaperbackCatalogEntry _fromCatalogEntry(UnisourceCatalogEntry entry) =>
      _rawProvider.entryFor(entry.id) ??
      PaperbackCatalogEntry(
        repository: Uri.parse(entry.repositoryUrl ?? ''),
        family: PaperbackApiFamily.fromWire(entry.apiFamily ?? '') ?? PaperbackApiFamily.v09,
        sourceId: (entry.extra['sourceId'] as String?) ?? entry.id,
        name: entry.name,
        version: (entry.extra['rawVersion'] as String?) ?? entry.version,
        bundleUrl: Uri.parse((entry.extra['bundleUrl'] as String?) ?? ''),
        contentRating: entry.contentRating,
        languages: entry.languages,
      );

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Uint8List>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final Uri bundleUrl;
    try {
      bundleUrl = _fromCatalogEntry(entry).bundleUrl;
    } on FormatException catch (e) {
      return SourceFailed<Uint8List>(SourceErrorFailure('Invalid Paperback bundle URL: $e'));
    }
    return boundedHttpGet(
      bundleUrl,
      client: client,
      maxBytes: maxDownloadBytes,
      timeout: downloadTimeout,
      cancel: cancel,
    );
  }

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) => _rawProvider
      .admit(_fromCatalogEntry(entry), bytes)
      .andThen((ArtifactLease lease) => _openAdmitted(entry, lease, settings, cancel));

  Future<SourceOutcome<List<UnisourceSession>>> _openAdmitted(
    UnisourceCatalogEntry entry,
    ArtifactLease lease,
    SettingsSnapshot settings,
    CancellationToken? cancel,
  ) async {
    switch (await _openProvider.openPackage(lease, settings, cancel: cancel)) {
      case SourceFailed<SourcePackage>(:final SourceFailure failure):
        lease.release();
        return SourceFailed<List<UnisourceSession>>(failure);
      case SourceSuccess<SourcePackage>(value: final SourcePackage package):
        final closer = PackageSessionCloser(package.sessions.length, () async {
          await package.close();
          lease.release();
        });
        return SourceSuccess<List<UnisourceSession>>(<UnisourceSession>[
          for (final SourceSession session in package.sessions)
            SourceSessionAdapter(
              session,
              language: entry.languages.isEmpty ? null : entry.languages.first,
              onClose: closer.sessionClose(),
            ),
        ]);
    }
  }
}
