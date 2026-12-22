import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:source_runtime/source_contracts.dart';

/// In-memory [VerifiedArtifact] backed by already-downloaded bytes.
final class BytesArtifact implements VerifiedArtifact {
  BytesArtifact(Uint8List bytes, {required String kind, required String version})
    : _bytes = Uint8List.fromList(bytes),
      binding = ArtifactBinding(
        sha256: sha256.convert(bytes).toString(),
        kind: kind,
        version: version,
      );

  final Uint8List _bytes;

  @override
  final ArtifactBinding binding;

  @override
  Future<Uint8List> readVerified() async => Uint8List.fromList(_bytes);
}
