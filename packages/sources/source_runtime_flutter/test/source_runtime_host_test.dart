@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart' show TestOn, test;
import 'package:source_runtime_flutter/source_runtime_flutter_io.dart';

void main() {
  test('start with mismatched requiredPlatform fails without starting runtimes', () async {
    final SourceOutcome<SourceRuntimeHost> androidResult = await SourceRuntimeHost.start(
      SourceRuntimeHostConfig(storageDirectoryPath: Directory.systemTemp.path),
      requiredPlatform: SourceRuntimePlatform.android,
    );
    check(androidResult.failureOrNull?.code).equals('runtime-unavailable');

    final SourceOutcome<SourceRuntimeHost> iosResult = await SourceRuntimeHost.start(
      SourceRuntimeHostConfig(storageDirectoryPath: Directory.systemTemp.path),
      requiredPlatform: SourceRuntimePlatform.ios,
    );
    check(iosResult.failureOrNull?.code).equals('runtime-unavailable');
  });

  test('start on desktop initializes Aidoku, Paperback, Mangayomi, and Tachi probes', () async {
    final Directory tmp = Directory.systemTemp.createTempSync('source_runtime_host_test_');
    try {
      final SourceOutcome<SourceRuntimeHost> started = await SourceRuntimeHost.start(
        SourceRuntimeHostConfig(
          storageDirectoryPath: tmp.path,
          interactionTimeout: const Duration(seconds: 30),
          allowInteraction: false,
        ),
        requiredPlatform: SourceRuntimePlatform.desktop,
      );
      check(started).isA<SourceSuccess<SourceRuntimeHost>>();
      final SourceRuntimeHost host = started.valueOrNull!;
      try {
        check(host.platform).equals(SourceRuntimePlatform.desktop);
        check(host.aidoku).isA<SourceSuccess<SourceProvider>>();
        check(host.paperback).isA<SourceSuccess<SourceProvider>>();
        check(host.mangayomi).isA<SourceSuccess<SourceProvider>>();
        check(host.paperbackProbe()).isNull();
        check(host.mangayomiProbe()).isNull();
        final SourceFailure? tachiProbe = host.tachiProbe();
        if (tachiProbe != null) {
          check(tachiProbe).isA<RuntimeUnavailableFailure>();
        }
      } finally {
        await host.close();
      }
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });
}
