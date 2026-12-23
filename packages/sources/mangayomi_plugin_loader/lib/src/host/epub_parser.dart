import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

/// Parsed EPUB metadata and chapters returned by [MangayomiEpubParser].
final class ParsedEpubBook {
  const ParsedEpubBook({
    required this.title,
    required this.author,
    required this.chapters,
  });

  final String title;
  final String author;
  final List<ParsedEpubChapter> chapters;
}

final class ParsedEpubChapter {
  const ParsedEpubChapter({required this.title, required this.content});

  final String title;
  final String content;
}

/// Pure-Dart, strictly in-memory EPUB parser for Mangayomi's `parseEpub` and
/// `parseEpubChapter` host calls.
///
/// Never writes extension-controlled filenames to disk (preventing path
/// traversal and temp-file leaks) and bounds total uncompressed entry bytes
/// to protect against zip bombs.
abstract final class MangayomiEpubParser {
  /// Maximum total uncompressed bytes read from an EPUB archive (64 MiB).
  static const int defaultMaxUncompressedBytes = 64 * 1024 * 1024;

  /// Maximum number of ZIP entries permitted in an EPUB archive.
  static const int defaultMaxEntries = 2048;

  /// Maximum number of spine chapter entries permitted in an EPUB archive.
  static const int defaultMaxSpineChapters = 2048;

  /// Maximum prefix of chapter HTML scanned for `<h1..h3>` / `<title>` extraction.
  static const int _maxTitleScanLength = 32 * 1024;

  static ParsedEpubBook parseBytes(
    Uint8List bytes, {
    int maxUncompressedBytes = defaultMaxUncompressedBytes,
    int maxEntries = defaultMaxEntries,
    int maxSpineChapters = defaultMaxSpineChapters,
    int? maxDecodedBytes,
  }) {
    final int effectiveMaxDecodedBytes = maxDecodedBytes ?? maxUncompressedBytes;
    _prevalidateZipArchive(
      bytes,
      maxUncompressedBytes: maxUncompressedBytes,
      maxEntries: maxEntries,
    );
    final Archive archive = ZipDecoder().decodeBytes(bytes, verify: true);
    if (archive.files.length > maxEntries) {
      throw FormatException('EPUB archive exceeds maximum entry count ($maxEntries)');
    }
    final files = <String, Uint8List>{};
    var totalSize = 0;
    for (final ArchiveFile file in archive.files) {
      if (file.isSymbolicLink) {
        throw const FormatException('EPUB archive must not contain symbolic link entries');
      }
      if (!file.isFile) continue;
      if (_isUnsafeEntryName(file.name)) {
        throw FormatException('EPUB archive contains unsafe entry path: "${file.name}"');
      }
      final String normalized = p.posix.normalize(file.name);
      if (normalized.startsWith('..') || normalized.startsWith('/')) {
        throw FormatException('EPUB archive contains unsafe entry path: "${file.name}"');
      }
      final int remaining = maxUncompressedBytes - totalSize;
      if (file.size < 0 || file.size > remaining) {
        throw FormatException('EPUB uncompressed content exceeds $maxUncompressedBytes bytes');
      }
      final bounded = _BoundedOutputStream(maxBytes: remaining, totalLimit: maxUncompressedBytes);
      file.writeContent(bounded);
      final Uint8List decompressed = bounded.toUint8List();
      totalSize += decompressed.length;
      if (totalSize > maxUncompressedBytes) {
        throw FormatException('EPUB uncompressed content exceeds $maxUncompressedBytes bytes');
      }
      files[normalized] = decompressed;
    }

    final String? opfPath = _locateOpfPath(files);
    if (opfPath == null || !files.containsKey(opfPath)) {
      throw const FormatException('EPUB is missing META-INF/container.xml or OPF package document');
    }
    final String opfDir = p.posix.dirname(opfPath);
    final opfDoc = XmlDocument.parse(utf8.decode(files[opfPath]!, allowMalformed: true));

    final String title = _firstText(opfDoc, 'title') ?? '';
    final String author = _firstText(opfDoc, 'creator') ?? '';

    final manifest = <String, String>{};
    for (final XmlElement item in opfDoc.findAllElements('item')) {
      final String? id = item.getAttribute('id');
      final String? href = item.getAttribute('href');
      if (id != null && href != null) {
        manifest[id] = _resolveEntryPath(opfDir, href);
      }
    }

    final spineHrefs = <String>[];
    var spineItemRefCount = 0;
    for (final XmlElement itemref in opfDoc.findAllElements('itemref')) {
      spineItemRefCount++;
      if (spineItemRefCount > maxSpineChapters) {
        throw FormatException('EPUB spine exceeds maximum chapter count ($maxSpineChapters)');
      }
      if (itemref.getAttribute('idref') case final String idref when manifest.containsKey(idref)) {
        spineHrefs.add(manifest[idref]!);
      }
    }

    final chapters = <ParsedEpubChapter>[];
    var totalDecodedBytes = 0;
    for (var i = 0; i < spineHrefs.length; i++) {
      final String href = spineHrefs[i];
      final Uint8List? raw = files[href];
      if (raw == null) continue;
      if (raw.length > effectiveMaxDecodedBytes - totalDecodedBytes) {
        throw FormatException('EPUB decoded chapter content exceeds $effectiveMaxDecodedBytes bytes');
      }
      final String html = utf8.decode(raw, allowMalformed: true);
      final int chapterBytes = html.length > raw.length ? html.length : raw.length;
      if (chapterBytes > effectiveMaxDecodedBytes - totalDecodedBytes) {
        throw FormatException('EPUB decoded chapter content exceeds $effectiveMaxDecodedBytes bytes');
      }
      totalDecodedBytes += chapterBytes;
      final String chapterTitle = _extractTitle(html) ?? 'Chapter ${i + 1}';
      chapters.add(ParsedEpubChapter(title: chapterTitle, content: html));
    }
    return ParsedEpubBook(title: title, author: author, chapters: chapters);
  }

  static String? _locateOpfPath(Map<String, Uint8List> files) {
    final Uint8List? containerBytes = files['META-INF/container.xml'];
    if (containerBytes != null) {
      final doc = XmlDocument.parse(utf8.decode(containerBytes, allowMalformed: true));
      for (final XmlElement rootfile in doc.findAllElements('rootfile')) {
        final String? fullPath = rootfile.getAttribute('full-path');
        if (fullPath != null && fullPath.isNotEmpty) {
          return p.posix.normalize(fullPath.replaceAll(r'\', '/'));
        }
      }
    }
    for (final String path in files.keys) {
      if (path.toLowerCase().endsWith('.opf')) return path;
    }
    return null;
  }

  static String _resolveEntryPath(String baseDir, String href) {
    final String decoded = Uri.decodeFull(href.split('#').first);
    if (baseDir == '.' || baseDir.isEmpty) return p.posix.normalize(decoded);
    return p.posix.normalize(p.posix.join(baseDir, decoded));
  }

  static String? _firstText(XmlDocument doc, String localName) {
    for (final XmlElement el in doc.descendants.whereType<XmlElement>()) {
      if (el.name.local == localName) {
        final String text = el.innerText.trim();
        if (text.isNotEmpty) return text;
      }
    }
    return null;
  }

  static String? _extractTitle(String html) {
    final String head = html.length > _maxTitleScanLength ? html.substring(0, _maxTitleScanLength) : html;
    final String lower = head.toLowerCase();
    final String? heading = _extractEarliestTagText(head, lower, const <String>['h1', 'h2', 'h3']);
    if (heading != null) return heading;
    return _extractEarliestTagText(head, lower, const <String>['title']);
  }

  /// Linear-time `O(N)` tag scanner avoiding `.*?` backtracking over unclosed
  /// tags. Returns the stripped inner text of the earliest non-empty matching
  /// tag among [tagNames].
  static String? _extractEarliestTagText(String original, String lower, List<String> tagNames) {
    int bestPos = original.length + 1;
    String? bestText;
    for (final tag in tagNames) {
      final ({int start, String text})? found = _findFirstTagText(original, lower, tag);
      if (found != null && found.start < bestPos) {
        bestPos = found.start;
        bestText = found.text;
      }
    }
    return bestText;
  }

  static ({int start, String text})? _findFirstTagText(String original, String lower, String tag) {
    final openNeedle = '<$tag';
    final closeNeedle = '</$tag>';
    var pos = 0;
    while (pos < lower.length) {
      final int openIdx = lower.indexOf(openNeedle, pos);
      if (openIdx < 0) return null;
      final int afterTag = openIdx + openNeedle.length;
      if (afterTag >= lower.length) return null;
      final int nextChar = lower.codeUnitAt(afterTag);
      // Require tag boundary (`>`, whitespace, or `/`) so `<h10>` doesn't match `<h1>`.
      if (nextChar != 0x3E &&
          nextChar != 0x2F &&
          nextChar != 0x20 &&
          nextChar != 0x09 &&
          nextChar != 0x0A &&
          nextChar != 0x0D) {
        pos = afterTag;
        continue;
      }
      final int openEnd = lower.indexOf('>', afterTag);
      if (openEnd < 0) return null;
      final int contentStart = openEnd + 1;
      final int closeIdx = lower.indexOf(closeNeedle, contentStart);
      if (closeIdx < 0) {
        // No closing tag exists anywhere in the remainder of `lower`; stop immediately.
        return null;
      }
      final String stripped = _stripHtmlTags(original.substring(contentStart, closeIdx)).trim();
      if (stripped.isNotEmpty) {
        return (start: openIdx, text: stripped);
      }
      pos = closeIdx + closeNeedle.length;
    }
    return null;
  }

  static String _stripHtmlTags(String input) {
    final int lastGt = input.lastIndexOf('>');
    if (lastGt < 0) return input;
    final out = StringBuffer();
    var inTag = false;
    for (var i = 0; i < input.length; i++) {
      final int c = input.codeUnitAt(i);
      if (!inTag && c == 0x3C && i < lastGt) {
        inTag = true;
      } else if (inTag && c == 0x3E) {
        inTag = false;
      } else if (!inTag) {
        out.writeCharCode(c);
      }
    }
    return out.toString();
  }

  /// Pre-validates raw ZIP End-of-Central-Directory and Central Directory
  /// entries before passing [bytes] to `package:archive`'s `ZipDecoder`.
  ///
  /// Prevents `ZipDecoder` from eagerly decompressing Unix symlink entries
  /// (`0xa000`) without size bounds, and rejects ZIP bombs, excessive entry
  /// counts, ZIP64 sentinels, multi-disk archives, and path traversal names.
  static void _prevalidateZipArchive(
    Uint8List bytes, {
    required int maxUncompressedBytes,
    required int maxEntries,
  }) {
    if (bytes.length < 22) {
      throw const FormatException('Invalid EPUB ZIP archive: truncated data');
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
      throw const FormatException('Invalid EPUB ZIP archive: End of Central Directory not found');
    }

    // Reject ZIP64 End of Central Directory Locator (0x07064b50) even when
    // standard EOCD fields are not 0xFFFF/0xFFFFFFFF sentinels, because
    // archive's ZipDirectory._readZip64Data unconditionally overrides CD
    // fields whenever the locator is present.
    if (eocdOffset >= 20 && bd.getUint32(eocdOffset - 20, Endian.little) == 0x07064b50) {
      throw const FormatException('Invalid EPUB ZIP archive: ZIP64 archives are not supported');
    }

    final int diskNumber = bd.getUint16(eocdOffset + 4, Endian.little);
    final int cdStartDisk = bd.getUint16(eocdOffset + 6, Endian.little);
    final int entriesOnDisk = bd.getUint16(eocdOffset + 8, Endian.little);
    final int totalEntries = bd.getUint16(eocdOffset + 10, Endian.little);
    final int cdSize = bd.getUint32(eocdOffset + 12, Endian.little);
    final int cdOffset = bd.getUint32(eocdOffset + 16, Endian.little);

    if (entriesOnDisk == 0xFFFF || totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF) {
      throw const FormatException('Invalid EPUB ZIP archive: ZIP64 archives are not supported');
    }
    if (diskNumber != 0 || cdStartDisk != 0 || entriesOnDisk != totalEntries) {
      throw const FormatException('Invalid EPUB ZIP archive: multi-disk archives are not supported');
    }
    if (totalEntries > maxEntries) {
      throw FormatException('EPUB archive exceeds maximum entry count ($maxEntries)');
    }
    if (cdOffset > eocdOffset || cdSize > eocdOffset - cdOffset || cdOffset + cdSize != eocdOffset) {
      throw const FormatException('Invalid EPUB ZIP archive: Central Directory out of bounds');
    }

    final int cdEnd = cdOffset + cdSize;
    var pos = cdOffset;
    var declaredTotalBytes = 0;

    for (var idx = 0; idx < totalEntries; idx++) {
      if (pos + 46 > cdEnd) {
        throw const FormatException('Invalid EPUB ZIP archive: truncated Central Directory header');
      }
      if (bd.getUint32(pos, Endian.little) != 0x02014b50) {
        throw const FormatException('Invalid EPUB ZIP archive: bad Central Directory signature');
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
        throw const FormatException('Invalid EPUB ZIP archive: Central Directory entry out of bounds');
      }

      if (compressedSize == 0xFFFFFFFF || uncompressedSize == 0xFFFFFFFF || localHeaderOffset == 0xFFFFFFFF) {
        throw const FormatException('Invalid EPUB ZIP archive: ZIP64 entries are not supported');
      }
      if (_hasZip64ExtraField(bd, pos + 46 + fileNameLen, extraLen)) {
        throw const FormatException('Invalid EPUB ZIP archive: ZIP64 extra fields are not supported');
      }

      // Reject Unix symlinks (S_IFLNK = 0xa000) before ZipDecoder can eagerly
      // read their unbounded payload into memory.
      final int unixMode = (externalAttrs >> 16) & 0xF000;
      if (unixMode == 0xA000) {
        throw const FormatException('EPUB archive must not contain symbolic link entries');
      }

      if (uncompressedSize > maxUncompressedBytes) {
        throw FormatException('EPUB uncompressed content exceeds $maxUncompressedBytes bytes');
      }
      declaredTotalBytes += uncompressedSize;
      if (declaredTotalBytes > maxUncompressedBytes) {
        throw FormatException('EPUB uncompressed content exceeds $maxUncompressedBytes bytes');
      }

      if (localHeaderOffset < 0 ||
          localHeaderOffset + 30 > cdOffset ||
          bd.getUint32(localHeaderOffset, Endian.little) != 0x04034b50) {
        throw const FormatException('Invalid EPUB ZIP archive: local file header out of bounds or corrupt');
      }
      final int localFlags = bd.getUint16(localHeaderOffset + 6, Endian.little);
      final int localFileNameLen = bd.getUint16(localHeaderOffset + 26, Endian.little);
      final int localExtraLen = bd.getUint16(localHeaderOffset + 28, Endian.little);
      final int localDataStart = localHeaderOffset + 30 + localFileNameLen + localExtraLen;
      if (localDataStart > cdOffset || compressedSize > cdOffset - localDataStart) {
        throw const FormatException('Invalid EPUB ZIP archive: local file data overlaps Central Directory');
      }
      if (_hasZip64ExtraField(bd, localHeaderOffset + 30 + localFileNameLen, localExtraLen)) {
        throw const FormatException('Invalid EPUB ZIP archive: ZIP64 extra fields are not supported');
      }
      if (((flags & 0x08) != 0 || (localFlags & 0x08) != 0) && uncompressedSize == 0) {
        throw const FormatException('Invalid EPUB ZIP archive: data descriptor with zero uncompressed size');
      }
      if ((flags & 0x08) == 0) {
        final int localUncompressed = bd.getUint32(localHeaderOffset + 22, Endian.little);
        if (localUncompressed == 0xFFFFFFFF || localUncompressed > maxUncompressedBytes) {
          throw FormatException('EPUB uncompressed content exceeds $maxUncompressedBytes bytes');
        }
      }

      final String entryName = utf8.decode(
        bytes.sublist(pos + 46, pos + 46 + fileNameLen),
        allowMalformed: true,
      );
      if (_isUnsafeEntryName(entryName)) {
        throw FormatException('EPUB archive contains unsafe entry path: "$entryName"');
      }

      pos = nextPos;
    }

    if (pos != cdEnd) {
      throw const FormatException(
        'Invalid EPUB ZIP archive: Central Directory trailing bytes or entry count mismatch',
      );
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
      throw FormatException('EPUB uncompressed content exceeds $totalLimit bytes');
    }
  }

  @override
  void reserve(int total) {
    if (total > maxBytes) {
      throw FormatException('EPUB uncompressed content exceeds $totalLimit bytes');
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
