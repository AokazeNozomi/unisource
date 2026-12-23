@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:path/path.dart' as p;
import 'package:test/scaffolding.dart';

/// Verifies that every `message` and field number in `proto/worker_rpc.proto`
/// matches the hand-maintained `@Serializable` + `@ProtoNumber` classes in
/// `tools/tachi-source-runner/src/main/kotlin/protocol/{Payloads,Wire}.kt`.
///
/// This guards against silent wire-schema drift without pulling `protobuf-java`
/// (~1.7 MiB) into the Android/iOS embedded JVM payload.
void main() {
  test('proto/worker_rpc.proto messages and field numbers match Kotlin protocol classes', () {
    final Directory? repoRoot = _findRepoRoot();
    if (repoRoot == null) {
      throw StateError('Could not locate repository root containing proto/worker_rpc.proto');
    }

    final protoFile = File(p.join(repoRoot.path, 'proto', 'worker_rpc.proto'));
    final payloadsFile = File(
      p.join(repoRoot.path, 'tools', 'tachi-source-runner', 'src', 'main', 'kotlin', 'protocol', 'Payloads.kt'),
    );
    final wireFile = File(
      p.join(repoRoot.path, 'tools', 'tachi-source-runner', 'src', 'main', 'kotlin', 'protocol', 'Wire.kt'),
    );

    final Map<String, Map<int, String>> protoMessages = _parseProtoMessages(protoFile.readAsStringSync());
    final kotlinMessages = <String, Map<int, String>>{
      ..._parseKotlinProtoClasses(payloadsFile.readAsStringSync()),
      ..._parseKotlinProtoClasses(wireFile.readAsStringSync()),
    };

    check(protoMessages).isNotEmpty();

    const kotlinClassAliases = <String, String>{
      'RpcFrame': 'Frame',
      'BrowserCookie': 'BrowserCookieJson',
      'HostBrowserOpenRequest': 'HostBrowserOpen',
      'HostBrowserOpenResponse': 'HostBrowserOpened',
      'HostBrowserLoadRequest': 'HostBrowserLoad',
      'HostBrowserLoadDataRequest': 'HostBrowserLoadData',
      'HostBrowserPageResponse': 'HostBrowserPage',
      'HostBrowserEvaluateRequest': 'HostBrowserEvaluate',
      'HostBrowserEvaluateResponse': 'HostBrowserEvaluated',
      'HostBrowserSetMessageHandlerRequest': 'HostBrowserSetMessageHandler',
      'HostBrowserGetCookiesRequest': 'HostBrowserGetCookies',
      'HostBrowserCookiesResponse': 'HostBrowserCookies',
      'HostBrowserSetCookieRequest': 'HostBrowserSetCookie',
      'HostBrowserSetUserAgentRequest': 'HostBrowserSetUserAgent',
      'HostBrowserShowRequest': 'HostBrowserShow',
      'HostBrowserShowResponse': 'HostBrowserShown',
      'HostBrowserSessionRequest': 'HostBrowserClose',
      'HostBrowserMessageEvent': 'HostBrowserMessage',
      'InteractionStartedEvent': 'InteractionStarted',
      'InteractionEndedEvent': 'InteractionEnded',
    };
    const fieldNameAliases = <String, Map<int, String>>{
      'RpcFrame': <int, String>{1: 'v', 2: 't'},
    };

    for (final MapEntry<String, Map<int, String>> entry in protoMessages.entries) {
      final String messageName = entry.key;
      if (messageName == 'Empty') continue;
      final String kotlinName = kotlinClassAliases[messageName] ?? messageName;
      final expectedFields = <int, String>{
        ...entry.value,
        ...?fieldNameAliases[messageName],
      };
      final Map<int, String>? ktFields = kotlinMessages[kotlinName];
      check(
        because: 'Kotlin class $kotlinName for proto message $messageName must exist in Payloads.kt or Wire.kt',
        ktFields,
      ).isNotNull();
      check(
        because: 'Field numbers and camelCase names for $messageName ($kotlinName) must match proto/worker_rpc.proto',
        ktFields!,
      ).deepEquals(expectedFields);
    }
  });
}

Directory? _findRepoRoot() {
  Directory dir = Directory.current.absolute;
  while (true) {
    if (File(p.join(dir.path, 'proto', 'worker_rpc.proto')).existsSync()) {
      return dir;
    }
    final Directory parent = dir.parent;
    if (parent.path == dir.path) return null;
    dir = parent;
  }
}

Map<String, Map<int, String>> _parseProtoMessages(String source) {
  final result = <String, Map<int, String>>{};
  final msgHeader = RegExp(r'^\s*message\s+([A-Za-z0-9_]+)\s*\{');
  final fieldLine = RegExp(
    r'^\s*(?:optional\s+|repeated\s+)?(?:map<[^>]+>|[A-Za-z0-9_.]+)\s+([a-zA-Z0-9_]+)\s*=\s*(\d+)\b',
  );

  String? current;
  var braceDepth = 0;
  for (final String rawLine in source.split('\n')) {
    final String line = rawLine.split('//').first;
    if (current == null) {
      final RegExpMatch? m = msgHeader.firstMatch(line);
      if (m != null) {
        current = m.group(1)!;
        result[current] = <int, String>{};
        braceDepth = _braceDelta(line);
        if (braceDepth <= 0) current = null;
      }
    } else {
      if (braceDepth == 1) {
        final RegExpMatch? f = fieldLine.firstMatch(line);
        if (f != null) {
          final String camel = _snakeToCamel(f.group(1)!);
          final int number = int.parse(f.group(2)!);
          result[current]![number] = camel;
        }
      }
      braceDepth += _braceDelta(line);
      if (braceDepth <= 0) current = null;
    }
  }
  return result;
}

Map<String, Map<int, String>> _parseKotlinProtoClasses(String source) {
  final result = <String, Map<int, String>>{};
  // Matches `@Serializable data class Name(...)` or `@Serializable class Name(...)`
  final classHeader = RegExp(r'^\s*(?:internal\s+)?(?:data\s+)?class\s+([A-Za-z0-9_]+)\s*\(');
  final emptyClassHeader = RegExp(r'^\s*(?:internal\s+)?class\s+([A-Za-z0-9_]+)\b');
  final protoField = RegExp(r'@ProtoNumber\((\d+)\)\s+(?:val|var)\s+([A-Za-z0-9_]+)\s*:');

  final List<String> lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final String line = lines[i];
    final RegExpMatch? m = classHeader.firstMatch(line);
    if (m != null) {
      final String name = m.group(1)!;
      final fields = <int, String>{};
      int parenDepth = _parenDelta(line);
      var j = i;
      while (true) {
        for (final RegExpMatch f in protoField.allMatches(lines[j])) {
          fields[int.parse(f.group(1)!)] = f.group(2)!;
        }
        if (parenDepth <= 0) break;
        j++;
        if (j >= lines.length) break;
        parenDepth += _parenDelta(lines[j]);
      }
      result[name] = fields;
      i = j;
      continue;
    }
    if (i > 0 && lines[i - 1].contains('@Serializable')) {
      final RegExpMatch? em = emptyClassHeader.firstMatch(line);
      if (em != null) {
        result[em.group(1)!] = <int, String>{};
      }
    }
  }
  return result;
}

int _braceDelta(String s) => '{'.allMatches(s).length - '}'.allMatches(s).length;

int _parenDelta(String s) => '('.allMatches(s).length - ')'.allMatches(s).length;

String _snakeToCamel(String snake) {
  final List<String> parts = snake.split('_');
  if (parts.length == 1) return snake;
  final buf = StringBuffer(parts.first);
  for (var i = 1; i < parts.length; i++) {
    final String part = parts[i];
    if (part.isEmpty) continue;
    buf
      ..write(part[0].toUpperCase())
      ..write(part.substring(1));
  }
  return buf.toString();
}
