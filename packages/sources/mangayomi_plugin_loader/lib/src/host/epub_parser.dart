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

  static ParsedEpubBook parseBytes(
    Uint8List bytes, {
    int maxUncompressedBytes = defaultMaxUncompressedBytes,
  }) {
    final Archive archive = ZipDecoder().decodeBytes(bytes);
    final files = <String, Uint8List>{};
    var totalSize = 0;
    for (final ArchiveFile file in archive.files) {
      if (!file.isFile) continue;
      final String normalized = p.posix.normalize(file.name.replaceAll(r'\', '/'));
      if (normalized.startsWith('..')) continue;
      totalSize += file.size;
      if (totalSize > maxUncompressedBytes) {
        throw FormatException('EPUB uncompressed content exceeds $maxUncompressedBytes bytes');
      }
      final content = file.content as List<int>;
      files[normalized] = Uint8List.fromList(content);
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

    final spineHrefs = <String>[
      for (final XmlElement itemref in opfDoc.findAllElements('itemref'))
        if (itemref.getAttribute('idref') case final String idref when manifest.containsKey(idref)) manifest[idref]!,
    ];

    final chapters = <ParsedEpubChapter>[];
    for (var i = 0; i < spineHrefs.length; i++) {
      final String href = spineHrefs[i];
      final Uint8List? raw = files[href];
      if (raw == null) continue;
      final String html = utf8.decode(raw, allowMalformed: true);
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
    final RegExpMatch? h = RegExp('<h[1-3][^>]*>(.*?)</h[1-3]>', caseSensitive: false, dotAll: true).firstMatch(html);
    if (h != null) {
      final String stripped = h.group(1)!.replaceAll(RegExp('<[^>]+>'), '').trim();
      if (stripped.isNotEmpty) return stripped;
    }
    final RegExpMatch? t = RegExp('<title[^>]*>(.*?)</title>', caseSensitive: false, dotAll: true).firstMatch(html);
    if (t != null) {
      final String stripped = t.group(1)!.replaceAll(RegExp('<[^>]+>'), '').trim();
      if (stripped.isNotEmpty) return stripped;
    }
    return null;
  }
}
