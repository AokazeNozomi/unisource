@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:test/test.dart';
import 'package:unisource/io.dart';

void main() {
  test('FileArtifactByteCache stores, reads, and removes cached extension bytes atomically', () {
    final Directory tmp = Directory.systemTemp.createTempSync('unisource_cache_test_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final cache = FileArtifactByteCache(tmp);
    const key = 'paperback:https://repo.example/v8:WeebCentral:2.4.0';
    check(cache.contains(key)).isFalse();
    cache.put(key, Uint8List.fromList(<int>[1, 2, 3, 4]));
    check(cache.contains(key)).isTrue();
    check(cache.get(key)).isNotNull().deepEquals(<int>[1, 2, 3, 4]);
    cache.remove(key);
    check(cache.contains(key)).isFalse();
  });
}
