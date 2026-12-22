import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:source_runtime/src/backends/artifact_cache.dart';
import 'package:source_runtime/src/backends/protocol.dart';
import 'package:source_runtime/src/backends/redaction.dart';
import 'package:source_runtime/src/backends/worker_types.dart';
import 'package:source_runtime/src/contracts/cancellation.dart';
import 'package:source_runtime/src/contracts/identity.dart';
import 'package:source_runtime/src/contracts/outcome.dart';

/// Owns the supervisor's loaded-package registry and `artifact.prepare`
/// staging/admission workflow (KTD5).
final class WorkerArtifactManager {
  WorkerArtifactManager({
    required this.workerLabel,
    required this.redactor,
    required this.log,
  });

  final String workerLabel;
  final Redactor redactor;
  final void Function(String line) log;

  final Map<String, WorkerPackage> _packages = <String, WorkerPackage>{};

  Iterable<String> get packageIds => _packages.keys;

  bool contains(String packageId) => _packages.containsKey(packageId);

  SettingsSnapshot? settingsOf(String packageId) => _packages[packageId]?.settings;

  ArtifactBinding? artifactOf(String packageId) => _packages[packageId]?.artifact.binding;

  List<WorkerPackage> snapshot() => _packages.values.toList();

  void put(WorkerPackage package) {
    _packages[package.packageId] = package;
  }

  void remove(String packageId) {
    _packages.remove(packageId);
  }

  void updateSettings(String packageId, SettingsSnapshot settings) {
    final WorkerPackage? current = _packages[packageId];
    if (current != null) {
      _packages[packageId] = current.withSettings(settings);
    }
  }

  void clear() {
    _packages.clear();
  }

  /// Registers secrets in [package] and verifies its staged artifact path.
  Future<PackageLoadRequest> buildLoadRequest(WorkerPackage package) async {
    package.settings.allSecretValues.forEach(redactor.addSecret);
    final String path = await package.artifact.verifiedPath();
    return PackageLoadRequest(
      artifact: package.artifact.binding,
      path: path,
      settings: package.settings,
    );
  }

  /// Prepares [input] via `artifact.prepare` and admits the verified output
  /// into [cache].
  Future<SourceOutcome<ArtifactLease>> prepareArtifact({
    required String packageId,
    required ArtifactLease input,
    required ArtifactTrustAnchor trust,
    required ArtifactCache cache,
    required String hostCompatibility,
    required Future<SourceOutcome<HandshakeResponse>> Function() ensureStarted,
    required Future<SourceOutcome<ArtifactPrepareResponse>> Function(
      String packageId,
      ArtifactPrepareRequest request, {
      CancellationToken? cancel,
    })
    sendPrepare,
    ArtifactVerifier? verifier,
    CancellationToken? cancel,
  }) async {
    if (trust.signerFingerprints.isEmpty) {
      return SourceFailed<ArtifactLease>(
        TrustFailure(
          TrustFailureReason.firstSeen,
          'No trusted signer is stored for $packageId; approve its repository first',
        ),
      );
    }
    final SourceOutcome<HandshakeResponse> started = await ensureStarted();
    if (started case SourceFailed<HandshakeResponse>(:final SourceFailure failure)) {
      return SourceFailed<ArtifactLease>(failure);
    }
    final String inputPath;
    try {
      inputPath = await input.verifiedPath();
    } on ArtifactIntegrityException catch (e) {
      return SourceFailed<ArtifactLease>(TrustFailure(TrustFailureReason.changed, e.message));
    }
    final Directory staging = await cache.createScratchDirectory();
    try {
      final String outputPath = p.join(staging.path, 'prepared.bin');
      final SourceOutcome<ArtifactPrepareResponse> prepared = await sendPrepare(
        packageId,
        ArtifactPrepareRequest(
          artifact: input.binding,
          inputPath: inputPath,
          outputPath: outputPath,
          trustedSigners: trust.signerFingerprints,
        ),
        cancel: cancel,
      );
      return switch (prepared) {
        SourceFailed<ArtifactPrepareResponse>(:final SourceFailure failure) => SourceFailed<ArtifactLease>(failure),
        SourceSuccess<ArtifactPrepareResponse>(:final ArtifactPrepareResponse value) => await admitPrepared(
          File(outputPath),
          value,
          cache,
          hostCompatibility,
          verifier,
        ),
      };
    } finally {
      try {
        await staging.delete(recursive: true);
      } on Object catch (e) {
        log('[$workerLabel] could not delete prepare staging ${staging.path}: $e');
      }
    }
  }

  /// Re-hashes [output] against [reply] and admits it into [cache].
  Future<SourceOutcome<ArtifactLease>> admitPrepared(
    File output,
    ArtifactPrepareResponse reply,
    ArtifactCache cache,
    String hostCompatibility,
    ArtifactVerifier? verifier,
  ) async {
    if (!output.existsSync()) {
      return SourceFailed<ArtifactLease>(
        ArtifactIncompatibleFailure('$workerLabel worker reported success but wrote no prepared artifact'),
      );
    }
    final Uint8List bytes = await output.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    if (digest != reply.artifact.sha256) {
      return SourceFailed<ArtifactLease>(
        ArtifactIncompatibleFailure(
          'Prepared artifact digest $digest does not match the reported ${reply.artifact.sha256}',
        ),
      );
    }
    try {
      return SourceSuccess<ArtifactLease>(
        await cache.admit(
          bytes,
          binding: ArtifactBinding(sha256: digest, kind: reply.artifact.kind, version: reply.artifact.version),
          profile: ArtifactProfile(
            producer: reply.producer,
            converterVersion: reply.converterVersion,
            hostCompatibility: hostCompatibility,
          ),
          verifier: verifier ?? acceptVerifiedArtifact,
        ),
      );
    } on ArtifactIntegrityException catch (e) {
      return SourceFailed<ArtifactLease>(ArtifactIncompatibleFailure(e.message));
    }
  }

  /// No-op verifier used when the worker already verified the signature.
  static void acceptVerifiedArtifact(Uint8List bytes, ArtifactBinding binding) {}
}
