import 'dart:convert';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/models/filter_info.dart';
import 'package:aidoku_plugin_loader/src/models/language_info.dart';
import 'package:aidoku_plugin_loader/src/models/setting_item.dart';
import 'package:aidoku_plugin_loader/src/models/source_info.dart';
import 'package:archive/archive.dart';

class AixBundle {
  const AixBundle({
    required this.sourceInfo,
    required this.wasmBytes,
    this.filters,
    this.settings,
    this.languageInfos = const <LanguageInfo>[],
    this.languageSelectType,
  });

  final SourceInfo sourceInfo;
  final Uint8List wasmBytes;
  final List<FilterInfo>? filters;
  final List<SettingItem>? settings;

  /// Parsed language entries from the manifest (preserves isDefault metadata).
  final List<LanguageInfo> languageInfos;

  /// From the manifest's `languageSelectType` field (e.g. "single", "multi").
  final String? languageSelectType;
}

class AixParser {
  AixParser._();

  /// Maximum total uncompressed bytes permitted when parsing an `.aix` archive (64 MiB).
  static const int defaultMaxUncompressedBytes = 64 * 1024 * 1024;

  /// Maximum number of ZIP entries permitted in an `.aix` archive.
  static const int defaultMaxEntries = 2048;

  static AixBundle parse(
    Uint8List aixBytes, {
    int maxUncompressedBytes = defaultMaxUncompressedBytes,
    int maxEntries = defaultMaxEntries,
  }) {
    _prevalidateZipArchive(
      aixBytes,
      maxUncompressedBytes: maxUncompressedBytes,
      maxEntries: maxEntries,
    );

    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(aixBytes, verify: true);
    } on FormatException catch (e, st) {
      throw AixParseException('Invalid .aix archive: ${e.message}', cause: e, stackTrace: st);
    }
    if (archive.files.length > maxEntries) {
      throw AixParseException('AIX archive exceeds maximum entry count ($maxEntries)');
    }
    for (final ArchiveFile file in archive.files) {
      if (file.isSymbolicLink) {
        throw const AixParseException('AIX archive must not contain symbolic links');
      }
      if (_isUnsafeEntryName(file.name)) {
        throw AixParseException('AIX archive contains unsafe entry path: "${file.name}"');
      }
    }

    var totalExtractedBytes = 0;
    Uint8List readBoundedEntry(ArchiveFile file) {
      if (file.isSymbolicLink) {
        throw const AixParseException('AIX archive must not contain symbolic links');
      }
      final int remaining = maxUncompressedBytes - totalExtractedBytes;
      if (file.size < 0 || file.size > remaining) {
        throw AixParseException('AIX uncompressed content exceeds $maxUncompressedBytes bytes');
      }
      final bounded = _BoundedOutputStream(maxBytes: remaining, totalLimit: maxUncompressedBytes);
      try {
        file.writeContent(bounded);
      } on AixParseException {
        rethrow;
      } on FormatException catch (e, st) {
        throw AixParseException('AIX uncompressed content exceeds limit: ${e.message}', cause: e, stackTrace: st);
      }
      final Uint8List decompressed = bounded.toUint8List();
      totalExtractedBytes += decompressed.length;
      if (totalExtractedBytes > maxUncompressedBytes) {
        throw AixParseException('AIX uncompressed content exceeds $maxUncompressedBytes bytes');
      }
      return decompressed;
    }

    final ArchiveFile? sourceFile = archive.findFile('Payload/source.json');
    if (sourceFile == null) throw const AixParseException('Payload/source.json not found in .aix archive');
    final sourceJson = jsonDecode(utf8.decode(readBoundedEntry(sourceFile))) as Map<String, Object?>;

    // Support both flat format { "id": ..., "language": ... }
    // and nested format { "info": { "id": ..., "languages": [...] } }
    final Map<String, Object?> infoJson = (sourceJson['info'] as Map<String, Object?>?) ?? sourceJson;
    final languageSelectType = sourceJson['languageSelectType'] as String?;

    final rawLangs = infoJson['languages'] as List<Object?>?;
    List<LanguageInfo> languageInfos = rawLangs != null
        ? rawLangs.map((Object? e) => LanguageInfo.fromJson(e!)).toList()
        : <LanguageInfo>[];
    // Flat-format fallback: single 'language' string.
    if (languageInfos.isEmpty) {
      final single = infoJson['language'] as String?;
      if (single != null) languageInfos = <LanguageInfo>[LanguageInfo.fromJson(single)];
    }
    final List<String> languages = languageInfos.map((LanguageInfo l) => l.effectiveValue).toList();

    // Listings may be at root level or inside the info block.
    final listingsRaw = (sourceJson['listings'] ?? infoJson['listings']) as List<Object?>?;
    final List<SourceListing> listings =
        listingsRaw?.map((Object? l) {
          final m = l! as Map<String, Object?>;
          return SourceListing(
            id: m['id']! as String,
            name: (m['name'] as String?) ?? m['id']! as String,
            kind: (m['kind'] as int?) ?? 0,
          );
        }).toList() ??
        const <SourceListing>[];

    final info = SourceInfo(
      id: infoJson['id']! as String,
      name: infoJson['name']! as String,
      version: (infoJson['version'] as num?)?.toInt() ?? 0,
      languages: languages,
      url: infoJson['url'] as String?,
      contentRating: (infoJson['contentRating'] as int?) ?? 0,
      listings: listings,
    );

    // Find the .wasm file (may be at root or in a subdirectory)
    final ArchiveFile? wasmFile = archive.files
        .where((ArchiveFile f) => f.isFile && f.name.endsWith('.wasm'))
        .firstOrNull;
    if (wasmFile == null) throw const AixParseException('No .wasm file found in .aix archive');
    final Uint8List wasmBytes = readBoundedEntry(wasmFile);

    final ArchiveFile? filtersFile = archive.findFile('Payload/filters.json');
    final ArchiveFile? settingsFile = archive.findFile('Payload/settings.json');

    List<FilterInfo>? filters;
    if (filtersFile != null) {
      final rawFilters = jsonDecode(utf8.decode(readBoundedEntry(filtersFile))) as List<Object?>;
      filters = rawFilters.whereType<Map<String, Object?>>().map(FilterInfo.fromJson).toList();
    }

    List<SettingItem>? settings;
    if (settingsFile != null) {
      final rawSettings = jsonDecode(utf8.decode(readBoundedEntry(settingsFile))) as List<Object?>;
      settings = rawSettings.whereType<Map<String, Object?>>().map(SettingItem.fromJson).toList();
    }

    return AixBundle(
      sourceInfo: info,
      wasmBytes: wasmBytes,
      filters: filters,
      settings: settings,
      languageInfos: languageInfos,
      languageSelectType: languageSelectType,
    );
  }

  /// Pre-validates raw ZIP End-of-Central-Directory and Central Directory
  /// headers before passing bytes to `package:archive`'s `ZipDecoder`.
  ///
  /// Rejects Unix symlink entries (`0xa000`, which `ZipDecoder` eagerly
  /// decompresses without bounds), ZIP bombs, excessive entry counts, ZIP64
  /// sentinels, and path traversal entry names.
  static void _prevalidateZipArchive(
    Uint8List bytes, {
    required int maxUncompressedBytes,
    required int maxEntries,
  }) {
    if (bytes.length < 22) {
      throw const AixParseException('Invalid ZIP archive: truncated data');
    }
    final bd = ByteData.sublistView(bytes);
    final int minEocdOffset = bytes.length > 22 + 65535 ? bytes.length - 22 - 65535 : 0;
    var eocdOffset = -1;
    for (int i = bytes.length - 22; i >= minEocdOffset; i--) {
      if (bd.getUint32(i, Endian.little) == 0x06054b50) {
        final int commentLen = bd.getUint16(i + 20, Endian.little);
        if (i + 22 + commentLen == bytes.length) {
          eocdOffset = i;
          break;
        }
      }
    }
    if (eocdOffset < 0) {
      throw const AixParseException('Invalid ZIP archive: End of Central Directory not found');
    }

    // Reject ZIP64 End of Central Directory Locator (0x07064b50) even when
    // standard EOCD fields are not 0xFFFF/0xFFFFFFFF sentinels, because
    // archive's ZipDirectory._readZip64Data unconditionally overrides CD
    // fields whenever the locator is present.
    if (eocdOffset >= 20 && bd.getUint32(eocdOffset - 20, Endian.little) == 0x07064b50) {
      throw const AixParseException('Invalid ZIP archive: ZIP64 archives are not supported');
    }

    final int diskNumber = bd.getUint16(eocdOffset + 4, Endian.little);
    final int cdStartDisk = bd.getUint16(eocdOffset + 6, Endian.little);
    final int entriesOnDisk = bd.getUint16(eocdOffset + 8, Endian.little);
    final int totalEntries = bd.getUint16(eocdOffset + 10, Endian.little);
    final int cdSize = bd.getUint32(eocdOffset + 12, Endian.little);
    final int cdOffset = bd.getUint32(eocdOffset + 16, Endian.little);

    if (entriesOnDisk == 0xFFFF || totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF) {
      throw const AixParseException('Invalid ZIP archive: ZIP64 archives are not supported');
    }
    if (diskNumber != 0 || cdStartDisk != 0 || entriesOnDisk != totalEntries) {
      throw const AixParseException('Invalid ZIP archive: multi-disk archives are not supported');
    }
    if (totalEntries > maxEntries) {
      throw AixParseException('AIX archive exceeds maximum entry count ($maxEntries)');
    }
    if (cdOffset > eocdOffset || cdSize > eocdOffset - cdOffset || cdOffset + cdSize != eocdOffset) {
      throw const AixParseException('Invalid ZIP archive: Central Directory out of bounds');
    }

    final int cdEnd = cdOffset + cdSize;
    var pos = cdOffset;
    var declaredTotalBytes = 0;

    for (var idx = 0; idx < totalEntries; idx++) {
      if (pos + 46 > cdEnd) {
        throw const AixParseException('Invalid ZIP archive: truncated Central Directory header');
      }
      if (bd.getUint32(pos, Endian.little) != 0x02014b50) {
        throw const AixParseException('Invalid ZIP archive: bad Central Directory signature');
      }
      final int flags = bd.getUint16(pos + 8, Endian.little);
      final int compressedSize = bd.getUint32(pos + 20, Endian.little);
      final int uncompressedSize = bd.getUint32(pos + 24, Endian.little);
      final int fileNameLen = bd.getUint16(pos + 28, Endian.little);
      final int extraLen = bd.getUint16(pos + 30, Endian.little);
      final int commentLen = bd.getUint16(pos + 32, Endian.little);
      final int externalAttrs = bd.getUint32(pos + 38, Endian.little);
      final int localHeaderOffset = bd.getUint32(pos + 42, Endian.little);

      final int nextPos = pos + 46 + fileNameLen + extraLen + commentLen;
      if (nextPos > cdEnd) {
        throw const AixParseException('Invalid ZIP archive: Central Directory entry out of bounds');
      }

      if (compressedSize == 0xFFFFFFFF || uncompressedSize == 0xFFFFFFFF || localHeaderOffset == 0xFFFFFFFF) {
        throw const AixParseException('Invalid ZIP archive: ZIP64 entries are not supported');
      }
      if (_hasZip64ExtraField(bd, pos + 46 + fileNameLen, extraLen)) {
        throw const AixParseException('Invalid ZIP archive: ZIP64 extra fields are not supported');
      }

      // Reject Unix symlinks (S_IFLNK = 0xa000) before ZipDecoder can eagerly
      // read their unbounded payload into memory.
      final int unixMode = (externalAttrs >> 16) & 0xF000;
      if (unixMode == 0xA000) {
        throw const AixParseException('AIX archive must not contain symbolic link entries');
      }

      if (uncompressedSize > maxUncompressedBytes) {
        throw AixParseException('AIX entry exceeds $maxUncompressedBytes bytes');
      }
      declaredTotalBytes += uncompressedSize;
      if (declaredTotalBytes > maxUncompressedBytes) {
        throw AixParseException('AIX uncompressed content exceeds $maxUncompressedBytes bytes');
      }

      if (localHeaderOffset < 0 ||
          localHeaderOffset + 30 > cdOffset ||
          bd.getUint32(localHeaderOffset, Endian.little) != 0x04034b50) {
        throw const AixParseException('Invalid ZIP archive: local file header out of bounds or corrupt');
      }
      final int localFlags = bd.getUint16(localHeaderOffset + 6, Endian.little);
      final int localFileNameLen = bd.getUint16(localHeaderOffset + 26, Endian.little);
      final int localExtraLen = bd.getUint16(localHeaderOffset + 28, Endian.little);
      final int localDataStart = localHeaderOffset + 30 + localFileNameLen + localExtraLen;
      if (localDataStart > cdOffset || compressedSize > cdOffset - localDataStart) {
        throw const AixParseException('Invalid ZIP archive: local file data overlaps Central Directory');
      }
      if (_hasZip64ExtraField(bd, localHeaderOffset + 30 + localFileNameLen, localExtraLen)) {
        throw const AixParseException('Invalid ZIP archive: ZIP64 extra fields are not supported');
      }
      if (((flags & 0x08) != 0 || (localFlags & 0x08) != 0) && uncompressedSize == 0) {
        throw const AixParseException('Invalid ZIP archive: data descriptor with zero uncompressed size');
      }
      if ((flags & 0x08) == 0) {
        final int localUncompressed = bd.getUint32(localHeaderOffset + 22, Endian.little);
        if (localUncompressed == 0xFFFFFFFF || localUncompressed > maxUncompressedBytes) {
          throw AixParseException('AIX entry exceeds $maxUncompressedBytes bytes');
        }
      }

      final String entryName = utf8.decode(
        bytes.sublist(pos + 46, pos + 46 + fileNameLen),
        allowMalformed: true,
      );
      if (_isUnsafeEntryName(entryName)) {
        throw AixParseException('AIX archive contains unsafe entry path: "$entryName"');
      }

      pos = nextPos;
    }

    if (pos != cdEnd) {
      throw const AixParseException('Invalid ZIP archive: Central Directory trailing bytes or entry count mismatch');
    }
  }

  static bool _hasZip64ExtraField(ByteData bd, int start, int length) {
    var offset = start;
    final int end = start + length;
    while (offset + 4 <= end) {
      final int headerId = bd.getUint16(offset, Endian.little);
      final int dataSize = bd.getUint16(offset + 2, Endian.little);
      if (headerId == 0x0001) return true;
      offset += 4 + dataSize;
      if (offset > end) break;
    }
    return false;
  }

  static bool _isUnsafeEntryName(String name) {
    if (name.isEmpty) return true;
    if (name.contains('\u0000') || name.contains(r'\') || name.startsWith('/')) return true;
    if (name.length >= 2 && name[1] == ':' && RegExp('^[A-Za-z]:').hasMatch(name)) return true;
    for (final String segment in name.split('/')) {
      if (segment == '..') return true;
    }
    return false;
  }
}

/// Bounded [OutputMemoryStream] that aborts decompression immediately if
/// actual inflated bytes exceed [maxBytes], defending against spoofed ZIP
/// uncompressed-size headers.
final class _BoundedOutputStream extends OutputMemoryStream {
  _BoundedOutputStream({required this.maxBytes, required this.totalLimit})
    : super(size: maxBytes < OutputMemoryStream.defaultBufferSize ? maxBytes : OutputMemoryStream.defaultBufferSize);

  final int maxBytes;
  final int totalLimit;

  void _checkAdd(int count) {
    if (count < 0 || length + count > maxBytes) {
      throw AixParseException('AIX uncompressed content exceeds $totalLimit bytes');
    }
  }

  @override
  void reserve(int total) {
    if (total > maxBytes) {
      throw AixParseException('AIX uncompressed content exceeds $totalLimit bytes');
    }
    super.reserve(total);
  }

  @override
  void writeByte(int value) {
    _checkAdd(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    final int count = length ?? bytes.length;
    _checkAdd(count);
    super.writeBytes(bytes, length: count);
  }

  @override
  void writeRange(Uint8List bytes, int start, int end) {
    _checkAdd(end - start);
    super.writeRange(bytes, start, end);
  }

  @override
  void writeStream(InputStream stream) {
    const int chunkSize = 64 * 1024;
    while (!stream.isEOS) {
      final Uint8List chunk = stream.readBytes(chunkSize).toUint8List();
      if (chunk.isEmpty) break;
      _checkAdd(chunk.length);
      super.writeBytes(chunk);
    }
  }

  Uint8List toUint8List() => Uint8List.fromList(getBytes());
}

class AixParseException implements Exception {
  const AixParseException(this.message, {this.cause, this.stackTrace});

  final String message;

  /// The underlying error that caused this exception, if any.
  final Object? cause;

  /// The stack trace of the [cause], if available.
  final StackTrace? stackTrace;

  @override
  String toString() => 'AixParseException: $message';
}
