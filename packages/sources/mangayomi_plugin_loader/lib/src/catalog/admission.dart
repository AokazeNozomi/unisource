import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mangayomi_plugin_loader/src/catalog/catalog.dart';
import 'package:mangayomi_plugin_loader/src/models/item_type.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Lowercase hex SHA-256 of [bytes].
String mangayomiSourceDigest(List<int> bytes) => sha256.convert(bytes).toString();

/// Trust fingerprint binding the language and exact source bytes:
/// `mangayomi-js:sha256:<hex>` or `mangayomi-dart:sha256:<hex>`.
String mangayomiTrustFingerprint(MangayomiSourceLanguage language, String sha256Hex) =>
    '${language.wire}:sha256:$sha256Hex';

/// Per-source trust key (`<repository>#<sourceId>`).
Uri mangayomiTrustKey(Uri repository, String sourceId) => repository.replace(fragment: sourceId);

/// Cache profile for admitted Mangayomi artifacts.
ArtifactProfile mangayomiArtifactProfile(MangayomiSourceLanguage language) =>
    ArtifactProfile(producer: language.artifactKind, converterVersion: '1', hostCompatibility: language.wire);

/// Why a Mangayomi source artifact was refused before execution.
final class MangayomiAdmissionException implements Exception {
  const MangayomiAdmissionException(this.failure);

  final SourceFailure failure;

  @override
  String toString() => 'MangayomiAdmissionException($failure)';
}

/// Verified Mangayomi source artifact binding a cached [ArtifactLease] to its
/// specific [MangayomiCatalogEntry].
///
/// Multisrc Mangayomi extensions (e.g. `madara.dart`, `mangathemesia.dart`)
/// share identical source bytes and SHA-256 across dozens of catalog entries,
/// so binding [entry] on the admitted artifact avoids SHA-256 collisions.
final class MangayomiAdmittedArtifact implements VerifiedArtifact {
  const MangayomiAdmittedArtifact({required this.lease, required this.entry});

  final ArtifactLease lease;
  final MangayomiCatalogEntry entry;

  @override
  ArtifactBinding get binding => lease.binding;

  @override
  Future<Uint8List> readVerified() => lease.readVerified();
}

/// Performs pre-evaluation verification on Mangayomi source [bytes]:
/// checks the SHA-256 digest against [binding] and verifies the source's
/// static structure matches the expected language before running any code.
MangayomiSourceLanguage admitMangayomiSource(
  Uint8List bytes,
  ArtifactBinding binding, {
  MangayomiSourceLanguage? expectedLanguage,
}) {
  final String digest = mangayomiSourceDigest(bytes);
  if (digest != binding.sha256) {
    throw MangayomiAdmissionException(
      TrustFailure(
        TrustFailureReason.changed,
        'Source bytes changed: SHA-256 $digest does not match admitted ${binding.sha256}',
      ),
    );
  }
  final MangayomiSourceLanguage? byKind = MangayomiSourceLanguage.fromArtifactKind(binding.kind);
  final MangayomiSourceLanguage language =
      expectedLanguage ??
      byKind ??
      (throw MangayomiAdmissionException(
        UnsupportedApiFailure('Unsupported Mangayomi artifact kind "${binding.kind}"'),
      ));
  if (byKind != null && byKind != language) {
    throw MangayomiAdmissionException(
      ArtifactIncompatibleFailure(
        'Artifact admitted as ${language.wire} but binding kind "${binding.kind}" names ${byKind.wire}',
      ),
    );
  }
  final String text = utf8.decode(bytes, allowMalformed: true);
  if (text.trim().isEmpty) {
    throw const MangayomiAdmissionException(ArtifactIncompatibleFailure('Mangayomi source file is empty'));
  }
  switch (language) {
    case MangayomiSourceLanguage.javascript:
      final bool hasClass = RegExp(r'\bclass\s+DefaultExtension\b|\bextends\s+MProvider\b').hasMatch(text);
      if (!hasClass) {
        throw const MangayomiAdmissionException(
          ArtifactIncompatibleFailure('JavaScript source does not declare DefaultExtension or MProvider'),
        );
      }
    case MangayomiSourceLanguage.dart:
      final bool hasProvider = RegExp(r'\bextends\s+MProvider\b|\bMProvider\s+main\s*\(').hasMatch(text);
      if (!hasProvider) {
        throw const MangayomiAdmissionException(
          ArtifactIncompatibleFailure('Dart source does not declare an MProvider implementation or main entry point'),
        );
      }
  }
  return language;
}
