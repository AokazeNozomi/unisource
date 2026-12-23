// ignore_for_file: avoid_print
// Local verification suite for unisource.
//
//   dart run scripts/verify_local.dart [--list] [--only a,b] [--skip a,b]
import 'dart:io';

import 'package:args/args.dart';

const List<String> _testPackages = <String>[
  'unisource',
  'unisource_api',
  'unisource_runner',
  'unisource_platform_interface',
  'unisource_flutter',
  'sources/js_source_runtime',
  'sources/aidoku_plugin_loader',
  'sources/mangayomi_plugin_loader',
  'sources/paperback_plugin_loader',
  'sources/tachi_plugin_loader',
  'platforms/unisource_android',
  'platforms/unisource_ios',
  'engines/jsoup',
  'engines/quickjs',
  'engines/wasm3',
  'dev/unisource_test',
];

final class _Step {
  const _Step(this.name, this.command, {this.dir});

  final String name;
  final List<String> command;
  final String? dir;
}

List<_Step> _steps(String os) {
  final gradlew = os == 'windows' ? r'.\gradlew.bat' : './gradlew';
  return <_Step>[
    const _Step('format', <String>['melos', 'run', 'verify_format']),
    const _Step('analyze', <String>['dart', 'analyze', '--fatal-infos']),
    _Step('gradle', <String>[
      gradlew,
      'test',
      'installDist',
      'fixtureJar_prefs',
      'fixtureJar_cloudflare',
    ], dir: 'tools/tachi-source-runner'),
    for (final p in _testPackages)
      _Step('test:${p.split('/').last}', <String>[
        'flutter',
        'test',
        'packages/$p/test',
        '--no-pub',
      ]),
    const _Step('test:unisource_webview', <String>[
      'flutter',
      'test',
      'packages/unisource_webview/test',
      '--no-pub',
      '--concurrency',
      '1',
    ]),
    const _Step('cargo:unisource_webview', <String>[
      'cargo',
      'test',
    ], dir: 'packages/unisource_webview/helper'),
    const _Step('cargo:scraper', <String>[
      'cargo',
      'test',
    ], dir: 'packages/engines/scraper/rust'),
    const _Step('test:web-dart', <String>['melos', 'run', 'dart_web_test']),
  ];
}

Future<void> main(List<String> args) async {
  final parser = ArgParser()
    ..addFlag('list', negatable: false, help: 'List the steps and exit.')
    ..addMultiOption('only', help: 'Run only these steps.')
    ..addMultiOption('skip', help: 'Skip these steps.');
  final ArgResults opts = parser.parse(args);
  final String os = Platform.isWindows
      ? 'windows'
      : Platform.isLinux
      ? 'linux'
      : Platform.isMacOS
      ? 'macos'
      : throw UnsupportedError('Unsupported host OS: ${Platform.operatingSystem}');
  final List<String> only = opts.multiOption('only');
  final List<String> skip = opts.multiOption('skip');
  final List<_Step> steps = _steps(os)
      .where(
        (s) => (only.isEmpty || only.contains(s.name)) && !skip.contains(s.name),
      )
      .toList();
  if (opts.flag('list')) {
    for (final s in steps) {
      print('${s.name.padRight(28)} ${s.dir ?? '.'}\$ ${s.command.join(' ')}');
    }
    return;
  }

  final String root = File.fromUri(Platform.script).parent.parent.path;
  final Map<String, String>? gradleEnv = _gradleEnvironment();
  final results = <(String, String, Duration)>[];
  for (final s in steps) {
    print('\n=== ${s.name}: ${s.command.join(' ')}');
    final watch = Stopwatch()..start();
    int code;
    try {
      final Process process = await Process.start(
        s.command.first,
        s.command.skip(1).toList(),
        workingDirectory: s.dir == null ? root : '$root/${s.dir}',
        environment: s.name == 'gradle' ? gradleEnv : null,
        runInShell: Platform.isWindows,
        mode: ProcessStartMode.inheritStdio,
      );
      code = await process.exitCode;
    } on ProcessException catch (e) {
      print(e.message);
      code = -1;
    }
    results.add((s.name, code == 0 ? 'PASS' : 'FAIL ($code)', watch.elapsed));
  }

  print('\n=== Summary ($os)');
  for (final (name, outcome, elapsed) in results) {
    print('${outcome.padRight(10)} ${name.padRight(28)} ${elapsed.inSeconds}s');
  }
  final int failed = results.where((r) => r.$2 != 'PASS').length;
  print('${results.length - failed} passed, $failed failed');
  exitCode = failed == 0 ? 0 : 1;
}

Map<String, String>? _gradleEnvironment() {
  final exe = Platform.isWindows ? 'java.exe' : 'java';
  final String? explicit = Platform.environment['TACHI_JAVA_HOME'] ?? Platform.environment['JAVA_HOME'];
  if (explicit != null && File('$explicit/bin/$exe').existsSync()) {
    return <String, String>{...Platform.environment, 'JAVA_HOME': explicit};
  }
  return null;
}
