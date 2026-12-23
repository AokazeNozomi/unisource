import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:d4rt/d4rt.dart';
import 'package:js_source_runtime/js_source_runtime.dart';
import 'package:mangayomi_plugin_loader/src/catalog/admission.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridge_registry.dart';
import 'package:mangayomi_plugin_loader/src/dart_eval/bridges/bridge_helpers.dart';
import 'package:mangayomi_plugin_loader/src/host/mangayomi_isolate_host_base.dart';
import 'package:mangayomi_plugin_loader/src/host/preferences_store.dart';
import 'package:mangayomi_plugin_loader/src/models/item_type.dart';
import 'package:mangayomi_plugin_loader/src/models/m_filter.dart';
import 'package:mangayomi_plugin_loader/src/models/m_manga.dart';
import 'package:mangayomi_plugin_loader/src/models/m_source.dart';
import 'package:mangayomi_plugin_loader/src/models/source_preference.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// Worker isolate entrypoint for the Mangayomi Dart `d4rt` isolate host.
void mangayomiDartWorkerMain(List<Object?> init) {
  final toHost = init[0]! as SendPort;
  final limits = JsRuntimeLimits(
    memoryLimitBytes: init[1]! as int,
    maxStackBytes: init[2]! as int,
    operationDeadline: Duration(microseconds: init[3]! as int),
    jobSlice: Duration(microseconds: init[4]! as int),
  );

  final inbox = ReceivePort();
  toHost.send(inbox.sendPort);

  final hostReplies = <int, Completer<Object?>>{};
  final hostReplyOpIds = <int, int>{};
  final cancels = <int, CancellationSource>{};
  final queuedOps = <int>{};
  var nextHostCall = 1;
  var currentOpId = 0;
  var closing = false;

  D4rt? interpreter;
  MSource? loadedSource;
  MangayomiPreferencesStore? preferences;
  SourceJsRuntime? evalJsRuntime;
  var chain = Future<void>.value();

  SourceJsRuntime ensureEvalJs() => evalJsRuntime ??= SourceJsRuntime(
    limits: limits,
    name: 'mangayomi-dart-evaljs',
    log: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
  );

  Future<Object?> callHost(String kind, Map<String, Object?> args) async {
    if (closing) throw const BrowserStepException(CancelledFailure('Mangayomi Dart package closed'));
    final CancellationSource? activeCancel = cancels[currentOpId];
    if (activeCancel != null && activeCancel.token.isCancelled) {
      throw BrowserStepException(CancelledFailure(activeCancel.token.reason ?? 'cancelled'));
    }
    final int callId = nextHostCall++;
    final completer = Completer<Object?>();
    hostReplies[callId] = completer;
    hostReplyOpIds[callId] = currentOpId;
    toHost.send(<String, Object?>{'t': 'host', 'callId': callId, 'opId': currentOpId, 'kind': kind, ...args});
    return completer.future;
  }

  Future<void> runOp(int id, Future<Map<String, Object?>> Function() body) async {
    queuedOps.remove(id);
    final CancellationSource cancel = cancels[id] ??= CancellationSource();
    if (closing || cancel.token.isCancelled) {
      cancels.remove(id);
      if (!closing) {
        toHost.send(<String, Object?>{
          't': 'reply',
          'id': id,
          'failure': CancelledFailure(cancel.token.reason ?? 'cancelled'),
        });
      }
      return;
    }
    currentOpId = id;
    try {
      final Map<String, Object?> ok = await body();
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'ok': ok});
    } on BrowserStepException catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': e.failure});
    } on MangayomiAdmissionException catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': e.failure});
    } on Object catch (e) {
      if (!closing) toHost.send(<String, Object?>{'t': 'reply', 'id': id, 'failure': failureFromMangayomiError(e)});
    } finally {
      cancels.remove(id);
      if (currentOpId == id) currentOpId = 0;
    }
  }

  Object? invokeSafe(String method, List<Object?> args) => unwrapBridged(interpreter!.invoke(method, args));

  Future<Object?> invokeAsyncSafe(String method, List<Object?> args) async {
    final Object? raw = interpreter!.invoke(method, args);
    final Object? awaited = raw is Future<Object?> ? await raw : raw;
    return unwrapBridged(awaited);
  }

  Map<String, String> readHeaders(Object? url) {
    try {
      return stringMapFrom(invokeSafe('headers', const <Object?>[]));
    } on Object {
      try {
        return stringMapFrom(invokeSafe('getHeader', <Object?>[url]));
      } on Object {
        return const <String, String>{};
      }
    }
  }

  List<SourcePreference> readPreferences() {
    final prefs = <SourcePreference>[];
    try {
      final Object? rawPrefs = invokeSafe('getSourcePreferences', const <Object?>[]);
      if (rawPrefs is List<Object?>) {
        for (final Object? p in rawPrefs) {
          if (p is SourcePreference) prefs.add(p);
        }
      }
    } on Object {
      // Source defines no preferences.
    }
    return prefs;
  }

  inbox.listen((Object? raw) {
    if (raw is! Map<Object?, Object?>) return;
    final op = raw['op']! as String;
    if (op == 'close') {
      if (closing) return;
      closing = true;
      for (final CancellationSource c in cancels.values) {
        c.cancel('Mangayomi Dart package closed');
      }
      cancels.clear();
      queuedOps.clear();
      for (final Completer<Object?> c in hostReplies.values.toList()) {
        if (!c.isCompleted) {
          c.completeError(const BrowserStepException(CancelledFailure('Mangayomi Dart package closed')));
        }
      }
      hostReplies.clear();
      hostReplyOpIds.clear();
      evalJsRuntime?.requestInterrupt();
      unawaited(
        chain.catchError((Object _) {}).whenComplete(() {
          evalJsRuntime?.dispose();
          evalJsRuntime = null;
          inbox.close();
        }),
      );
      return;
    }
    if (op == 'cancel') {
      final id = raw['id']! as int;
      final String reason = raw['reason'] as String? ?? 'cancelled';
      if (currentOpId == id || queuedOps.contains(id)) {
        (cancels[id] ??= CancellationSource()).cancel(reason);
      }
      if (currentOpId == id) {
        for (final MapEntry<int, int> entry in hostReplyOpIds.entries.toList()) {
          if (entry.value == id) {
            hostReplyOpIds.remove(entry.key);
            final Completer<Object?>? c = hostReplies.remove(entry.key);
            if (c != null && !c.isCompleted) {
              c.completeError(BrowserStepException(CancelledFailure(reason)));
            }
          }
        }
        evalJsRuntime?.requestInterrupt();
      }
      return;
    }
    if (op == 'hostReply') {
      final callId = raw['callId']! as int;
      hostReplyOpIds.remove(callId);
      final Completer<Object?>? c = hostReplies.remove(callId);
      if (c == null || c.isCompleted) return;
      final Object? failure = raw['failure'];
      if (failure is SourceFailure) {
        c.completeError(BrowserStepException(failure));
      } else if (raw['error'] != null) {
        c.completeError(HostCallError('${raw['error']}'));
      } else {
        c.complete(raw['ok']);
      }
      return;
    }
    if (closing) return;
    final id = raw['id']! as int;
    queuedOps.add(id);
    chain = chain.then((_) async {
      switch (op) {
        case 'load':
          await runOp(id, () async {
            final Uint8List bytes = (raw['bytes']! as TransferableTypedData).materialize().asUint8List();
            final binding = ArtifactBinding.fromJson(
              Map<String, Object?>.from(raw['binding']! as Map<Object?, Object?>),
            );
            admitMangayomiSource(bytes, binding, expectedLanguage: MangayomiSourceLanguage.dart);
            final source = MSource.fromJson(Map<String, Object?>.from(raw['source']! as Map<Object?, Object?>));
            final settings = raw['settings']! as SettingsSnapshot;
            loadedSource = source;
            final MangayomiPreferencesStore prefs = preferences = MangayomiPreferencesStore(
              sourceId: raw['sourceId']! as String,
              initialSettings: settings,
              onSecret: (String secret) => toHost.send(<String, Object?>{'t': 'secret', 'value': secret}),
            );
            final D4rt d4rt = interpreter = D4rt();
            MangayomiDartBridgeRegistry.register(
              d4rt,
              preferences: prefs,
              callbacks: MangayomiDartBridgeCallbacks(
                http:
                    (
                      String method,
                      String url,
                      Map<String, String>? headers,
                      Object? body,
                      Map<String, Object?>? reqCopyWith,
                    ) async {
                      final Object? res = await callHost('http', <String, Object?>{
                        'method': method,
                        'url': url,
                        'headers': headers,
                        'body': body,
                        'reqCopyWith': reqCopyWith,
                      });
                      return Map<String, Object?>.from(res! as Map<Object?, Object?>);
                    },
                webview: (String url, Map<String, String> headers, List<String> scripts, int timeoutSeconds) async {
                  final Object? res = await callHost('webview', <String, Object?>{
                    'url': url,
                    'headers': headers,
                    'scripts': scripts,
                    'timeoutSeconds': timeoutSeconds,
                  });
                  return res?.toString() ?? '';
                },
                extract: (String name, List<Object?> args) async {
                  final Object? res = await callHost('extract', <String, Object?>{'name': name, 'args': args});
                  if (name.endsWith('FilesExtractor')) {
                    return res is List<Object?> ? <String>[for (final Object? s in res) '$s'] : const <String>[];
                  }
                  if (res is List<Object?>) {
                    return <MVideo>[
                      for (final Object? item in res)
                        if (item is Map<Object?, Object?>) MVideo.fromJson(Map<String, Object?>.from(item)),
                    ];
                  }
                  return const <MVideo>[];
                },
                evalJs: (String code) async {
                  final Object? out = await ensureEvalJs().evaluate(code, filename: 'mangayomi/dart_evaljs.js');
                  return out?.toString() ?? '';
                },
                evalJsSync: (String code) {
                  final Object? out = ensureEvalJs().evaluateSync(code, filename: 'mangayomi/dart_evaljs_sync.js');
                  return out?.toString() ?? '';
                },
                createHlsProxyUrl: (String url, Map<String, String> headers) async {
                  final Object? res = await callHost('hlsProxy', <String, Object?>{'url': url, 'headers': headers});
                  return res?.toString() ?? url;
                },
                parseEpub: (String bookName, String url, Map<String, String> headers) async {
                  final Object? res = await callHost('parseEpub', <String, Object?>{
                    'bookName': bookName,
                    'url': url,
                    'headers': headers,
                  });
                  return Map<String, Object?>.from(res! as Map<Object?, Object?>);
                },
                parseEpubChapter:
                    (String bookName, String url, Map<String, String> headers, String chapterTitle) async {
                      final Object? res = await callHost('parseEpubChapter', <String, Object?>{
                        'bookName': bookName,
                        'url': url,
                        'headers': headers,
                        'chapterTitle': chapterTitle,
                      });
                      return res?.toString() ?? '';
                    },
                onLog: (String line) => toHost.send(<String, Object?>{'t': 'log', 'line': line}),
              ),
            );
            final String code = utf8.decode(bytes, allowMalformed: true).replaceAll('Client(source)', 'Client()');
            _executeWithLegacyCompat(d4rt, code, source);

            var supportsLatest = true;
            try {
              supportsLatest = (invokeSafe('supportsLatest', const <Object?>[]) as bool?) ?? true;
            } on Object {
              supportsLatest = true;
            }
            String baseUrl = source.baseUrl ?? '';
            try {
              final custom = invokeSafe('baseUrl', const <Object?>[])?.toString();
              if (custom != null && custom.isNotEmpty) baseUrl = custom;
            } on Object {
              // Keep catalog baseUrl.
            }
            final Map<String, String> headers = readHeaders(baseUrl);
            final List<SourcePreference> prefList = readPreferences();
            prefs.seedDefaults(prefList);
            return <String, Object?>{
              'supportsLatest': supportsLatest,
              'baseUrl': baseUrl,
              'headers': headers,
              'preferences': <Map<String, Object?>>[for (final SourcePreference p in prefList) p.toJson()],
            };
          });
        case 'updateSettings':
          await runOp(id, () async {
            preferences!.applySettings(raw['settings']! as SettingsSnapshot);
            return const <String, Object?>{};
          });
        case 'getHeaders':
          await runOp(id, () async {
            return <String, Object?>{'headers': readHeaders(raw['url'] ?? loadedSource?.baseUrl ?? '')};
          });
        case 'getPopular':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getPopular', <Object?>[raw['page']! as int]);
            return (result as MPages?)?.toJson() ?? MPages(<MManga>[]).toJson();
          });
        case 'getLatestUpdates':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getLatestUpdates', <Object?>[raw['page']! as int]);
            return (result as MPages?)?.toJson() ?? MPages(<MManga>[]).toJson();
          });
        case 'search':
          await runOp(id, () async {
            final List<Object?> filters = fromJsonFilterValuesToList(raw['filters']! as List<Object?>);
            final Object? result = await invokeAsyncSafe('search', <Object?>[
              raw['query']! as String,
              raw['page']! as int,
              MFilterList(filters),
            ]);
            return (result as MPages?)?.toJson() ?? MPages(<MManga>[]).toJson();
          });
        case 'getDetail':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getDetail', <Object?>[raw['url']! as String]);
            return (result as MManga?)?.toJson() ?? MManga().toJson();
          });
        case 'getPageList':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getPageList', <Object?>[raw['url']! as String]);
            final pages = <Map<String, Object?>>[
              if (result is List<Object?>)
                for (final Object? item in result) MPageUrl.fromRaw(item).toJson(),
            ];
            return <String, Object?>{'pages': pages};
          });
        case 'getVideoList':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('getVideoList', <Object?>[raw['url']! as String]);
            final videos = <Map<String, Object?>>[
              if (result is List<Object?>)
                for (final Object? item in result)
                  if (item is MVideo)
                    item.toJson()
                  else if (item is Map<Object?, Object?>)
                    MVideo.fromJson(Map<String, Object?>.from(item)).toJson(),
            ];
            return <String, Object?>{'videos': videos};
          });
        case 'getHtmlContent':
          await runOp(id, () async {
            Object? result;
            try {
              result = await invokeAsyncSafe('getHtmlContent', <Object?>[
                raw['name']! as String,
                raw['url']! as String,
              ]);
            } on Object {
              result = await invokeAsyncSafe('getHtmlContent', <Object?>[raw['url']! as String]);
            }
            return <String, Object?>{'html': result?.toString() ?? ''};
          });
        case 'cleanHtmlContent':
          await runOp(id, () async {
            final Object? result = await invokeAsyncSafe('cleanHtmlContent', <Object?>[raw['html']! as String]);
            return <String, Object?>{'html': result?.toString() ?? ''};
          });
        case 'getFilterList':
          await runOp(id, () async {
            var list = const <Object?>[];
            try {
              final Object? result = invokeSafe('getFilterList', const <Object?>[]);
              if (result is List<Object?>) list = _unwrapFilterList(result);
            } on Object {
              list = const <Object?>[];
            }
            return <String, Object?>{'filters': filterValuesListToJson(list)};
          });
        case 'getSourcePreferences':
          await runOp(id, () async {
            return <String, Object?>{
              'preferences': <Map<String, Object?>>[for (final SourcePreference p in readPreferences()) p.toJson()],
            };
          });
      }
    });
  });
}

List<Object?> _unwrapFilterList(List<Object?> filters) => <Object?>[
  for (final Object? item in filters)
    switch (unwrapBridged(item)) {
      final SelectFilter f => SelectFilter(f.type, f.name, f.state, _unwrapFilterList(f.values), f.typeName),
      final SortFilter f => SortFilter(f.type, f.name, f.state, _unwrapFilterList(f.values), f.typeName),
      final GroupFilter f => GroupFilter(f.type, f.name, _unwrapFilterList(f.state), f.typeName),
      final Object? other => other,
    },
];

/// Executes [code] in [d4rt], stripping legacy pre-Dart-3.11 `final` formal
/// parameter modifiers if `analyzer` rejects them (`Can't have modifier
/// 'final' here.`).
void _executeWithLegacyCompat(D4rt d4rt, String code, MSource source) {
  try {
    d4rt.execute(source: code, positionalArgs: <Object?>[source]);
  } on Object catch (e) {
    final msg = '$e';
    if (!msg.contains("Can't have modifier 'final' here")) rethrow;
    final String? patched = _stripDisallowedFinalModifiers(code, msg);
    if (patched == null || patched == code) rethrow;
    d4rt.execute(source: patched, positionalArgs: <Object?>[source]);
  }
}

String? _stripDisallowedFinalModifiers(String code, String errorMessage) {
  final Iterable<RegExpMatch> matches = RegExp(
    r"Line (\d+), Column (\d+): Can't have modifier 'final' here",
  ).allMatches(errorMessage);
  if (matches.isEmpty) return null;
  final List<String> lines = code.split('\n');
  final targets = <(int, int)>[
    for (final RegExpMatch m in matches) (int.parse(m.group(1)!) - 1, int.parse(m.group(2)!) - 1),
  ]..sort((a, b) => a.$1 != b.$1 ? b.$1.compareTo(a.$1) : b.$2.compareTo(a.$2));
  var changed = false;
  for (final (int lineIdx, int colIdx) in targets) {
    if (lineIdx < 0 || lineIdx >= lines.length) continue;
    final String line = lines[lineIdx];
    if (colIdx < 0 || colIdx + 5 > line.length) continue;
    if (line.substring(colIdx, colIdx + 5) != 'final') continue;
    final int end = colIdx + 5 < line.length && line[colIdx + 5] == ' ' ? colIdx + 6 : colIdx + 5;
    lines[lineIdx] = line.substring(0, colIdx) + line.substring(end);
    changed = true;
  }
  return changed ? lines.join('\n') : null;
}
