@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart' show TestOn, test;
import 'package:unisource_flutter/io.dart';

final class _FakeOverridePlatform extends UnisourcePlatform {
  bool started = false;
  bool licensesRegistered = false;

  @override
  SourceRuntimePlatform get platform => SourceRuntimePlatform.desktop;

  @override
  Future<SourceOutcome<SourceRuntimeHost>> startHost(SourceRuntimeHostConfig config) async {
    started = true;
    return const SourceFailed<SourceRuntimeHost>(
      RuntimeUnavailableFailure('fake-override'),
    );
  }

  @override
  void registerLicenses() {
    licensesRegistered = true;
  }
}

void main() {
  test('start with mismatched requiredPlatform fails without starting runtimes', () async {
    final SourceOutcome<SourceRuntimeHost> androidResult = await startUnisourceHost(
      SourceRuntimeHostConfig(storageDirectoryPath: Directory.systemTemp.path),
      requiredPlatform: SourceRuntimePlatform.android,
    );
    check(androidResult.failureOrNull?.code).equals('runtime-unavailable');

    final SourceOutcome<SourceRuntimeHost> iosResult = await startUnisourceHost(
      SourceRuntimeHostConfig(storageDirectoryPath: Directory.systemTemp.path),
      requiredPlatform: SourceRuntimePlatform.ios,
    );
    check(iosResult.failureOrNull?.code).equals('runtime-unavailable');
  });

  test('start on desktop initializes Aidoku, Paperback, Mangayomi, and Tachi probes', () async {
    final Directory tmp = Directory.systemTemp.createTempSync('source_runtime_host_test_');
    try {
      final SourceOutcome<SourceRuntimeHost> started = await startUnisourceHost(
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
      // After close, openTachi / openTachiScope refuse new scopes cleanly.
      check(host.openTachiScope().failureOrNull?.code).equals('runtime-unavailable');
      check(host.openTachi().failureOrNull?.code).equals('runtime-unavailable');
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test('UnisourcePlatform.instance can be overridden by consumers', () async {
    ensureDefaultUnisourcePlatformRegistered();
    final UnisourcePlatform previous = UnisourcePlatform.instance;
    final fake = _FakeOverridePlatform();
    UnisourcePlatform.instance = fake;
    try {
      final SourceOutcome<SourceRuntimeHost> result = await startUnisourceHost(
        SourceRuntimeHostConfig(storageDirectoryPath: Directory.systemTemp.path),
      );
      check(fake.started).isTrue();
      check(result.failureOrNull?.message).equals('fake-override');
      registerPlatformSourceRuntimeLicenses();
      check(fake.licensesRegistered).isTrue();
    } finally {
      UnisourcePlatform.instance = previous;
    }
  });
}
