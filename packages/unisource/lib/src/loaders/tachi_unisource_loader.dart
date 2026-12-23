import 'dart:async';
import 'dart:typed_data';

import 'package:tachi_plugin_loader/tachi_plugin_loader.dart';
import 'package:unisource/src/loaders/bounded_http.dart';
import 'package:unisource/src/loaders/package_session_closer.dart';
import 'package:unisource/src/loaders/trust_gate.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Host-supplied Tachiyomi / Mihon / Aniyomi runtime factory (desktop JVM
/// worker, Android isolated service, or embedded iOS VM).
abstract interface class TachiHostRuntime {
  TachiFetch get fetch;
  TachiArtifactPolicy get policy;
  SourceOutcome<TachiRuntime> runtime();
}

final class _AdmittedTachi {
  const _AdmittedTachi(this.listing, this.choice, this.trust);

  final TachiPackageListing listing;
  final TachiArtifactChoice choice;
  final TachiTrustIdentity trust;
}

/// Unified [UnisourceLoader] for Tachiyomi / Mihon / Aniyomi extension
/// repositories (`repo.json` -> `index.json`, signature-verified APKs/JARs).
final class TachiUnisourceLoader extends UnisourceLoader {
  TachiUnisourceLoader({
    required this.host,
    this.trust = const AllowAllTrustGate(),
    super.cache,
    super.settingsFor,
    super.onSettings,
  });

  final TachiHostRuntime host;
  final UnisourceTrustGate trust;
  final Map<String, _AdmittedTachi> _admitted = <String, _AdmittedTachi>{};
  final Map<String, TrustFailure> _refused = <String, TrustFailure>{};

  @override
  String get ecosystem => tachiEcosystem;

  TachiCatalog get _catalog => TachiCatalog(host.fetch);

  @override
  Future<List<UnisourceCatalogEntry>> fetchCatalogs(
    List<String> repositoryUrls, {
    void Function(String warning)? onWarning,
    CancellationToken? cancel,
  }) async {
    final entries = <UnisourceCatalogEntry>[];
    for (final url in repositoryUrls) {
      if (cancel?.isCancelled ?? false) break;
      final Uri repoUri;
      try {
        repoUri = Uri.parse(url);
      } on FormatException catch (e) {
        onWarning?.call('Invalid Tachi repository URL "$url": $e');
        continue;
      }
      if (!isAllowedHttpUri(repoUri)) {
        onWarning?.call('Disallowed Tachi repository URL "$url": only http and https URLs with a host are allowed');
        continue;
      }
      final TachiRepository repository;
      try {
        repository = await _catalog.fetchRepository(repoUri);
      } on Exception catch (e) {
        onWarning?.call('Failed to fetch Tachi repository $url: $e');
        continue;
      }
      final TrustFailure? refused = await trust.check(
        ecosystem,
        repository.baseUrl,
        repository.signingKeyFingerprint,
      );
      if (refused != null) {
        _refused[repository.baseUrl.toString()] = refused;
        onWarning?.call(
          'Repository ${repository.baseUrl} was not admitted (${refused.reason.wire}): ${refused.message}',
        );
        continue;
      }
      _refused.remove(repository.baseUrl.toString());
      final trustIdentity = TachiTrustIdentity(
        repository: repository.baseUrl,
        fingerprint: repository.signingKeyFingerprint,
      );
      final List<TachiPackageListing> listings;
      try {
        listings = await _catalog.fetchPackages(repository);
      } on Exception catch (e) {
        onWarning?.call('Failed to read index of ${repository.baseUrl}: $e');
        continue;
      }
      for (final listing in listings) {
        switch (host.policy.select(listing)) {
          case SourceFailed<TachiArtifactChoice>(:final SourceFailure failure):
            onWarning?.call(failure.message);
          case SourceSuccess<TachiArtifactChoice>(value: final TachiArtifactChoice choice):
            final entry = UnisourceCatalogEntry(
              id: listing.packageId,
              name: listing.name,
              ecosystem: ecosystem,
              version: listing.versionName.startsWith('v') ? listing.versionName : 'v${listing.versionName}',
              cacheKey: 'tachi:${listing.packageId}:${listing.versionCode}:${choice.kind.name}',
              languages: listing.languages,
              contentRating: listing.contentRating,
              repositoryUrl: repository.baseUrl.toString(),
              apiFamily: choice.kind.name,
              sourceIds: <String>[for (final TachiIndexSource s in listing.sources) s.id.decimal],
              extra: <String, Object?>{
                'versionCode': listing.versionCode,
                'artifactKind': choice.kind.name,
              },
            );
            _admitted[_keyOf(entry)] = _AdmittedTachi(listing, choice, trustIdentity);
            entries.add(entry);
        }
      }
    }
    return entries;
  }

  @override
  Future<SourceOutcome<Uint8List>> downloadArtifact(
    UnisourceCatalogEntry entry, {
    CancellationToken? cancel,
  }) async {
    if (cancel?.isCancelled ?? false) {
      return SourceFailed<Uint8List>(CancelledFailure(cancel!.reason ?? 'cancelled'));
    }
    final _AdmittedTachi? admitted = _admitted[_keyOf(entry)];
    if (admitted == null) return SourceFailed<Uint8List>(_notAdmitted(entry));
    if (!isAllowedHttpUri(admitted.choice.url)) {
      return SourceFailed<Uint8List>(
        SourceErrorFailure(
          'Download of ${admitted.choice.url} rejected: only http and https URLs with a host are allowed',
        ),
      );
    }
    try {
      return SourceSuccess<Uint8List>(await host.fetch(admitted.choice.url));
    } on Exception catch (e) {
      return SourceFailed<Uint8List>(SourceErrorFailure('Download of ${admitted.choice.url} failed: $e'));
    }
  }

  @override
  Future<SourceOutcome<List<UnisourceSession>>> openArtifact(
    UnisourceCatalogEntry entry,
    Uint8List bytes,
    SettingsSnapshot settings, {
    CancellationToken? cancel,
  }) async {
    final _AdmittedTachi? admitted = _admitted[_keyOf(entry)];
    if (admitted == null) return SourceFailed<List<UnisourceSession>>(_notAdmitted(entry));
    return host.runtime().andThen(
      (TachiRuntime tachi) => tachi
          .prepare(admitted.listing, admitted.choice, trust: admitted.trust, bytes: bytes)
          .andThen((TachiPreparedArtifact artifact) => tachi.openPackage(artifact, settings, cancel: cancel))
          .andThen((SourcePackage package) async {
            final closer = PackageSessionCloser(package.sessions.length, package.close);
            return SourceSuccess<List<UnisourceSession>>(<UnisourceSession>[
              for (final SourceSession session in package.sessions)
                SourceSessionAdapter(
                  session,
                  language: session is TachiSourceSession ? session.language : null,
                  onClose: closer.sessionClose(),
                ),
            ]);
          }),
    );
  }

  static String _keyOf(UnisourceCatalogEntry entry) => '${entry.repositoryUrl ?? ''}|${entry.cacheKey}';

  SourceFailure _notAdmitted(UnisourceCatalogEntry entry) =>
      _refused[entry.repositoryUrl] ??
      TrustFailure(
        TrustFailureReason.firstSeen,
        '${entry.id} was not listed by an admitted Tachi repository in this run',
      );
}
