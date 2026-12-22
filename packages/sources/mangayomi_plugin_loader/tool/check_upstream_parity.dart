// ignore_for_file: avoid_print
// Compares upstream Mangayomi `lib/eval/` bridge registrations against
// `mangayomi_plugin_loader` to surface newly added upstream APIs quickly.
//
//     dart run packages/sources/mangayomi_plugin_loader/tool/check_upstream_parity.dart <path-to-mangayomi>
import 'dart:io';

void main(List<String> args) {
  if (args.isEmpty) {
    stderr.writeln('Usage: dart run tool/check_upstream_parity.dart <path-to-mangayomi-repo>');
    exitCode = 2;
    return;
  }
  final upstreamEval = Directory('${args.first}/lib/eval');
  if (!upstreamEval.existsSync()) {
    stderr.writeln('Not found: ${upstreamEval.path}');
    exitCode = 2;
    return;
  }

  final String packageRoot = File.fromUri(Platform.script).parent.parent.path;
  final Set<String> upstreamJsMsgs = _scanRegex(
    Directory('${upstreamEval.path}/javascript'),
    RegExp(r'''onMessage\(\s*['"]([^'"]+)['"]'''),
  );
  final Set<String> upstreamDartFns = _scanRegex(
    Directory('${upstreamEval.path}/dart'),
    RegExp(r'''registertopLevelFunction\(\s*['"]([^'"]+)['"]'''),
  );
  final Set<String> upstreamDartClasses = _scanRegex(
    Directory('${upstreamEval.path}/dart'),
    RegExp(r'''name:\s*['"]([A-Z][A-Za-z0-9_]+)['"]'''),
  );

  final String localPrelude = File('$packageRoot/assets/prelude.js').readAsStringSync();
  final String localDartText = _readAllDart(Directory('$packageRoot/lib/src/dart_eval'));

  final missingDartFns = <String>{
    for (final String fn in upstreamDartFns)
      if (!localDartText.contains("'$fn'") && !localDartText.contains('"$fn"')) fn,
  };
  final missingDartClasses = <String>{
    for (final String cls in upstreamDartClasses)
      if (!localDartText.contains("'$cls'") && !localDartText.contains('"$cls"')) cls,
  };
  final missingJsSymbols = <String>{
    for (final String msg in upstreamJsMsgs)
      if (!localPrelude.contains(msg) && !_knownJsInternal(msg)) msg,
  };

  print(
    'Upstream JS handlers: ${upstreamJsMsgs.length}, Dart top-level functions: ${upstreamDartFns.length}, Dart classes: ${upstreamDartClasses.length}',
  );
  _report('Missing Dart top-level functions', missingDartFns);
  _report('Missing Dart bridged classes', missingDartClasses);
  _report('Potentially unmapped JS messages', missingJsSymbols);

  if (missingDartFns.isNotEmpty || missingDartClasses.isNotEmpty) {
    exitCode = 1;
  }
}

bool _knownJsInternal(String msg) =>
    msg.startsWith('http_') ||
    msg.startsWith('doc_') ||
    msg.startsWith('ele_') ||
    msg.startsWith('get_doc_') ||
    msg.startsWith('get_element_') ||
    msg == 'log' ||
    msg == 'get' ||
    msg == 'getString' ||
    msg == 'setString' ||
    msg == 'xpath' ||
    msg == 'xpathFirst';

Set<String> _scanRegex(Directory dir, RegExp pattern) {
  final out = <String>{};
  if (!dir.existsSync()) return out;
  for (final FileSystemEntity entity in dir.listSync(recursive: true)) {
    if (entity is! File || !entity.path.endsWith('.dart')) continue;
    final String text = entity.readAsStringSync();
    for (final RegExpMatch m in pattern.allMatches(text)) {
      final String? g = m.group(1);
      if (g != null && g.isNotEmpty) out.add(g);
    }
  }
  return out;
}

String _readAllDart(Directory dir) {
  final buf = StringBuffer();
  if (!dir.existsSync()) return '';
  for (final FileSystemEntity entity in dir.listSync(recursive: true)) {
    if (entity is File && entity.path.endsWith('.dart')) {
      buf.writeln(entity.readAsStringSync());
    }
  }
  return buf.toString();
}

void _report(String label, Set<String> items) {
  if (items.isEmpty) {
    print('$label: none');
    return;
  }
  final List<String> sorted = items.toList()..sort();
  print('$label (${sorted.length}): ${sorted.join(', ')}');
}
