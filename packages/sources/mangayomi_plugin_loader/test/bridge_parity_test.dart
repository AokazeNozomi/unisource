@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:crypto/crypto.dart';
import 'package:mangayomi_plugin_loader/mangayomi_plugin_loader.dart';
import 'package:mangayomi_plugin_loader/src/javascript/js_assets.g.dart';
import 'package:test/scaffolding.dart';

Directory _packageDir() {
  final Directory cwd = Directory.current;
  final nested = Directory('${cwd.path}/packages/sources/mangayomi_plugin_loader');
  if (nested.existsSync()) return nested;
  return cwd;
}

void main() {
  test('embedded JS assets match committed assets/*.js byte-for-byte', () {
    final Directory dir = _packageDir();
    final embedded = <String, String>{
      'prelude.js': mangayomiPreludeJs,
      'operations.js': mangayomiOperationsJs,
    };
    for (final MapEntry<String, String> entry in embedded.entries) {
      final String onDisk = File('${dir.path}/assets/${entry.key}').readAsStringSync().replaceAll('\r\n', '\n');
      check(entry.value).equals(onDisk);
      final digest = sha256.convert(utf8.encode(onDisk)).toString();
      check(mangayomiEmbeddedAssetSha256[entry.key]).equals(digest);
    }
  });

  test('JS prelude and Dart d4rt bridge expose identical Mangayomi host functions and extractors', () {
    final Set<String> dartFns = MangayomiDartBridgeRegistry.topLevelFunctionNames.toSet();
    for (final String extractor in MangayomiExtractorRegistry.extractorNames) {
      check(dartFns.contains(extractor)).isTrue();
      check(mangayomiPreludeJs.contains("'$extractor'")).isTrue();
    }
    const sharedGlobals = <String>[
      'cryptoHandler',
      'encryptAESCryptoJS',
      'decryptAESCryptoJS',
      'decryptAESGCM',
      'deobfuscateJsPassword',
      'unpackJs',
      'unpackJsAndCombine',
      'substringAfter',
      'substringAfterLast',
      'substringBefore',
      'substringBeforeLast',
      'substringBetween',
      'getUrlWithoutDomain',
      'getMapValue',
      'parseStatus',
      'parseDates',
      'regExp',
      'sortMapList',
      'parseHtml',
      'xpath',
      'evaluateJavascriptViaWebview',
      'createHlsProxyUrl',
      'parseEpub',
      'parseEpubChapter',
    ];
    for (final name in sharedGlobals) {
      check(dartFns.contains(name)).isTrue();
      check(mangayomiPreludeJs.contains('globalThis.$name')).isTrue();
    }
  });
}
