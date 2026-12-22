import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:source_runtime/source_contracts.dart';

/// Directory-backed [ArtifactByteCache] storing downloaded extension artifacts
/// keyed by the SHA-256 digest of their cache key so arbitrary URLs and IDs
/// stay filesystem-safe across Windows, macOS, Linux, Android, and iOS.
final class FileArtifactByteCache implements ArtifactByteCache {
  FileArtifactByteCache(this.directory);

  final Directory directory;

  File _fileFor(String cacheKey) {
    final digest = sha256.convert(utf8.encode(cacheKey)).toString();
    return File(p.join(directory.path, '$digest.bin'));
  }

  @override
  bool contains(String cacheKey) => _fileFor(cacheKey).existsSync();

  @override
  Uint8List? get(String cacheKey) {
    final File file = _fileFor(cacheKey);
    if (!file.existsSync()) return null;
    try {
      return file.readAsBytesSync();
    } on FileSystemException {
      return null;
    }
  }

  @override
  void put(String cacheKey, Uint8List bytes) {
    directory.createSync(recursive: true);
    final File target = _fileFor(cacheKey);
    final tmp = File('${target.path}.${pid}_${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      tmp.writeAsBytesSync(bytes, flush: true);
      tmp.renameSync(target.path);
    } finally {
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } on FileSystemException {
          // Best-effort temp cleanup.
        }
      }
    }
  }

  @override
  void remove(String cacheKey) {
    final File file = _fileFor(cacheKey);
    if (!file.existsSync()) return;
    try {
      file.deleteSync();
    } on FileSystemException {
      // Best-effort cleanup.
    }
  }
}
