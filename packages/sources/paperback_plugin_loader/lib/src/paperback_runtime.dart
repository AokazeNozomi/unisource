import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:paperback_plugin_loader/src/admission.dart';
import 'package:paperback_plugin_loader/src/host/browser.dart';
import 'package:paperback_plugin_loader/src/host/js_assets.g.dart';
import 'package:paperback_plugin_loader/src/host/network.dart';
import 'package:paperback_plugin_loader/src/runtime/promise_bridge.dart';
import 'package:paperback_plugin_loader/src/runtime/quickjs_runtime.dart';
import 'package:quickjs/quickjs.dart';
import 'package:unisource_runner/unisource_runner.dart';

/// The user agent `getDefaultUserAgent` reports. Fixed so captures replay
/// byte-for-byte; a mobile Safari string, as the Paperback app is an iOS app.
const String paperbackDefaultUserAgent =
    'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 '
    '(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1';

/// A source enumerated by a loaded bundle.
final class PaperbackLoadedSource {
  const PaperbackLoadedSource({required this.sourceId, required this.name, this.language, this.version});

  final String sourceId;
  final String name;
  final String? language;
  final String? version;
}

/// How long a Cloudflare bypass waits for a challenge to clear on its own
/// before showing the page to the user.
const Duration paperbackCloudflareAutoSolveWait = Duration(seconds: 8);

/// Host-provided browser hooks for one [PaperbackSourceHost].
final class PaperbackHostBrowser {
  const PaperbackHostBrowser({required this.executeInWebView, required this.bypassCloudflare});

  /// Convenience adapter over an in-process [BrowserPort] (used by unit tests
  /// and host-isolate callbacks).
  factory PaperbackHostBrowser.overPort(
    BrowserPort port, {
    required SourceIdentity Function(String sourceId) identityFor,
    required Duration resultTimeout,
    Duration? interactionTimeout,
    Duration cloudflareAutoSolveWait = paperbackCloudflareAutoSolveWait,
    void Function()? pauseDeadline,
    void Function()? resumeDeadline,
  }) => PaperbackHostBrowser(
    executeInWebView: (String sourceId, Map<String, Object?> spec, CancellationToken cancel) => PaperbackBrowser(
      port,
      source: identityFor(sourceId),
      resultTimeout: resultTimeout,
      interactionTimeout: interactionTimeout,
      pauseDeadline: pauseDeadline,
      resumeDeadline: resumeDeadline,
    ).execute(WebViewExecution.fromJs(spec), cancel),
    bypassCloudflare: (String sourceId, Map<String, Object?> spec, CancellationToken cancel) => PaperbackBrowser(
      port,
      source: identityFor(sourceId),
      resultTimeout: resultTimeout,
      interactionTimeout: interactionTimeout,
      pauseDeadline: pauseDeadline,
      resumeDeadline: resumeDeadline,
    ).bypassCloudflare(CloudflareBypass.fromJs(spec), cancel, autoSolveWait: cloudflareAutoSolveWait),
  );

  final Future<Map<String, Object?>> Function(String sourceId, Map<String, Object?> spec, CancellationToken cancel)
  executeInWebView;
  final Future<Map<String, Object?>> Function(String sourceId, Map<String, Object?> spec, CancellationToken cancel)
  bypassCloudflare;
}

/// One Paperback bundle running in its own [SourceJsRuntime]: the host
/// primitives, the shared prelude, the pinned host library, the family's API
/// adapter, the bundle, and the operation glue are evaluated in that order.
final class PaperbackSourceHost {
  PaperbackSourceHost({
    required this.runtime,
    this.http,
    Future<Map<String, Object?>> Function(Map<String, Object?> wire, int maxBodyBytes)? fetch,
    this.browser,
    this.userAgent = paperbackDefaultUserAgent,
    void Function(String line)? log,
  }) : _customFetch = fetch,
       _log = log ?? ((String _) {});

  final SourceJsRuntime runtime;
  final PaperbackHttp? http;
  final Future<Map<String, Object?>> Function(Map<String, Object?> wire, int maxBodyBytes)? _customFetch;
  final PaperbackHostBrowser? browser;
  final String userAgent;
  final void Function(String line) _log;

  static const int _maxWakeDelayMs = 60000;

  PaperbackApiFamily? _family;
  final Map<String, PaperbackLoadedSource> _sources = <String, PaperbackLoadedSource>{};
  final Set<void Function()> _cancelWakeTimers = <void Function()>{};
  CancellationToken? _currentCancel;

  /// Cancels any active `__pbHost.wake` timers (e.g. on dispose or op end).
  void cancelPendingWakes() {
    for (final void Function() cancel in _cancelWakeTimers.toList()) {
      cancel();
    }
    _cancelWakeTimers.clear();
  }

  /// Disposes host-managed timers held outside QuickJS.
  void dispose() {
    cancelPendingWakes();
  }

  /// The family admitted at [load].
  PaperbackApiFamily get family => _family ?? (throw StateError('No bundle loaded'));

  Map<String, PaperbackLoadedSource> get sources => Map<String, PaperbackLoadedSource>.unmodifiable(_sources);

  /// Admits [bytes] against [binding] (digest, family, shape) and only then
  /// evaluates anything. Seeds state from [settings] per source.
  Future<List<PaperbackLoadedSource>> load(
    Uint8List bytes,
    ArtifactBinding binding,
    SettingsSnapshot settings, {
    String? apiFamily,
    CancellationToken? cancel,
  }) async {
    final PaperbackApiFamily family;
    try {
      family = admitBundle(bytes, binding, apiFamily: apiFamily);
    } on BundleAdmissionException catch (e) {
      throw PaperbackRuntimeException(e.failure, reason: PaperbackFailureReason.sourceError);
    }
    _family = family;
    _installHost();
    await runtime.evaluate(preludeJs, filename: 'paperback/prelude.js', cancel: cancel);
    await runtime.evaluate(hostLibJs, filename: 'paperback/host_lib.js', cancel: cancel);
    await runtime.evaluate(
      family == PaperbackApiFamily.v08 ? api08Js : api09Js,
      filename: 'paperback/${family.wire}.js',
      cancel: cancel,
    );
    await runtime.evaluate(
      '${utf8.decode(bytes, allowMalformed: true)}\n;void 0;',
      filename: 'bundle/${binding.sha256.substring(0, 12)}.js',
      cancel: cancel,
    );
    await runtime.evaluate(opsJs, filename: 'paperback/ops.js', cancel: cancel);
    await _seed(settings, cancel);
    final Object? loaded = await _op('__pbOpsLoad', const <Object?>[], cancel);
    _sources.clear();
    for (final s in loaded! as List<Object?>) {
      final m = s! as Map<String, Object?>;
      final source = PaperbackLoadedSource(
        sourceId: m['sourceId']! as String,
        name: m['name'] as String? ?? m['sourceId']! as String,
        language: m['language'] as String?,
        version: m['version'] as String?,
      );
      _sources[source.sourceId] = source;
    }
    if (_sources.isEmpty) {
      throw const PaperbackRuntimeException(
        ArtifactIncompatibleFailure('The bundle exports no Paperback source'),
        reason: PaperbackFailureReason.sourceError,
      );
    }
    return _sources.values.toList();
  }

  /// Replaces the seeded state with [settings].
  Future<void> updateSettings(SettingsSnapshot settings, {CancellationToken? cancel}) => _seed(settings, cancel);

  Future<void> _seed(SettingsSnapshot settings, CancellationToken? cancel) async {
    final String? only = _sources.length == 1
        ? _sources.keys.single
        : (settings.sources.length == 1 ? settings.sources.keys.single : null);
    final Map<String, Object> values = only == null ? settings.values : settings.valuesFor(only);
    final Map<String, String> secrets = only == null ? settings.secrets : settings.secretsFor(only);
    final seed = '__pbApi.seed(${jsonEncode(values)}, ${jsonEncode(secrets)})';
    await runtime.evaluate(seed, filename: 'paperback/seed.js', cancel: cancel);
  }

  /// Searches [sourceId]. [cursor] is the source's own pagination metadata
  /// JSON, or `null` for the first page.
  Future<PaperbackSearchPage> search(
    String sourceId,
    String query,
    String? cursor, {
    List<FilterValue> filters = const <FilterValue>[],
    CancellationToken? cancel,
  }) async {
    final String? filtersJson = filters.isEmpty
        ? null
        : jsonEncode(<Map<String, Object?>>[for (final FilterValue f in filters) f.toJson()]);
    final ok =
        (await _op('__pbOpsSearch', <Object?>[sourceId, query, cursor, filtersJson], cancel))! as Map<String, Object?>;
    return PaperbackSearchPage.fromRawJs(ok);
  }

  /// Fetches details and the complete chapter list for [mangaId].
  Future<PaperbackDetailsResult> details(String sourceId, String mangaId, {CancellationToken? cancel}) async {
    final raw = (await _op('__pbOpsDetails', <Object?>[sourceId, mangaId], cancel))! as Map<String, Object?>;
    return PaperbackDetailsResult(
      metadata: metadataOf(raw),
      chapters: chaptersOf(raw, family),
    );
  }

  /// Fetches the ordered page list for [chapterId] of [mangaId].
  Future<ChapterPageList> chapterPages(
    String sourceId,
    String mangaId,
    String chapterId, {
    Map<String, Object?>? chapterContext,
    CancellationToken? cancel,
  }) async {
    final ok =
        (await _op(
              '__pbOpsChapterPages',
              <Object?>[sourceId, mangaId, chapterId, if (chapterContext != null) jsonEncode(chapterContext)],
              cancel,
            ))!
            as Map<String, Object?>;
    return ChapterPageList(
      pages: <ChapterPage>[
        for (final Object? raw in ok['pages'] as List<Object?>? ?? const <Object?>[])
          if (raw is Map<Object?, Object?>) ChapterPage.fromJson(Map<String, Object?>.from(raw)),
      ],
    );
  }

  /// Fetches named home/discover sections exposed by [sourceId].
  Future<List<CatalogListing>> listings(String sourceId, {CancellationToken? cancel}) async {
    final ok = (await _op('__pbOpsListings', <Object?>[sourceId], cancel))! as Map<String, Object?>;
    return <CatalogListing>[
      for (final Object? raw in ok['listings'] as List<Object?>? ?? const <Object?>[])
        if (raw is Map<Object?, Object?> && raw['id'] is String && raw['name'] is String)
          CatalogListing.fromJson(Map<String, Object?>.from(raw)),
    ];
  }

  /// Browses popular, latest, or a named [listingId] section of [sourceId].
  Future<PaperbackSearchPage> browse(
    String sourceId,
    String mode,
    String? listingId,
    String? cursor, {
    List<FilterValue> filters = const <FilterValue>[],
    CancellationToken? cancel,
  }) async {
    final String? filtersJson = filters.isEmpty
        ? null
        : jsonEncode(<Map<String, Object?>>[for (final FilterValue f in filters) f.toJson()]);
    final ok =
        (await _op('__pbOpsBrowse', <Object?>[sourceId, mode, listingId, cursor, filtersJson], cancel))!
            as Map<String, Object?>;
    return PaperbackSearchPage.fromRawJs(ok);
  }

  /// Fetches the search filter/tag descriptors exposed by [sourceId].
  Future<List<SourceFilterDescriptor>> filters(String sourceId, {CancellationToken? cancel}) async {
    final ok = (await _op('__pbOpsFilters', <Object?>[sourceId], cancel))! as Map<String, Object?>;
    return <SourceFilterDescriptor>[
      for (final Object? raw in ok['filters'] as List<Object?>? ?? const <Object?>[])
        if (raw is Map<Object?, Object?> && raw['id'] is String && raw['title'] is String)
          SourceFilterDescriptor.fromJson(Map<String, Object?>.from(raw)),
    ];
  }

  Future<Object?> _op(String function, List<Object?> args, CancellationToken? cancel) async {
    final int misses = http?.captureMisses.length ?? 0;
    final Object? reply;
    try {
      reply = await withCancel(cancel, () => runtime.call(function, args, cancel: cancel));
    } finally {
      cancelPendingWakes();
    }
    if (http != null && http!.captureMisses.length > misses) {
      throw PaperbackRuntimeException(
        SourceErrorFailure('No committed capture for: ${http!.captureMisses.sublist(misses).join(', ')}'),
        reason: PaperbackFailureReason.sourceError,
      );
    }
    final map = reply! as Map<String, Object?>;
    final failure = map['failure'] as Map<String, Object?>?;
    if (failure != null) {
      final String message = failure['message'] as String? ?? 'unknown failure';
      throw PaperbackRuntimeException(
        SourceFailure.fromJson(<String, Object?>{
          'code': 'source-error',
          ...failure,
          'message': message,
          if (failure['code'] == CapabilityUnavailableFailure.wireCode && failure['operation'] is! String)
            'operation': _capabilityName(message),
        }),
        reason: PaperbackFailureReason.sourceError,
        stack: failure['stack'] as String?,
      );
    }
    return map['ok'];
  }

  static String _capabilityName(String message) =>
      RegExp(
        r'(Application\.\w+|executeInWebView|host\.browser\.\w+|TextDecoder|'
        'getChapterDetails|getHomePageSections|getDiscoverSections|getViewMoreItems|getSearchTags|getSearchFilters)',
      ).firstMatch(message)?.group(1) ??
      'paperback-host';

  void _installHost() {
    final JsContext c = runtime.context;
    runtime.installGlobal('__pbHost.defaultUserAgent', c.string(userAgent));
    runtime.bridge.registerAsync('__pbHost.fetch', (List<Object?> args) {
      final Object? wire = args.isEmpty ? null : args.first;
      if (wire is! Map<String, Object?>) throw const HostCallError('fetch expects an object');
      final int maxBytes = runtime.limits.memoryLimitBytes;
      final Future<Map<String, Object?>> Function(Map<String, Object?>, int)? custom = _customFetch;
      if (custom != null) return custom(wire, maxBytes);
      return http!.exchange(wire, maxBodyBytes: maxBytes, cancel: _currentCancel);
    });
    runtime.bridge.registerAsync('__pbHost.wake', (List<Object?> args) {
      final Object? raw = args.isEmpty ? null : args.first;
      final int delayUs;
      if (raw is! num || !raw.isFinite || raw <= 0) {
        delayUs = 0;
      } else if (raw >= _maxWakeDelayMs) {
        delayUs = _maxWakeDelayMs * 1000;
      } else {
        delayUs = (raw * 1000).round();
      }
      final CancellationToken? cancel = _currentCancel;
      if (cancel != null && cancel.isCancelled) {
        return Future<Object?>.error(HostCallError('[cancelled] ${cancel.reason ?? 'wake cancelled'}'));
      }
      final completer = Completer<Object?>();
      late final Timer timer;
      void cancelTimer() {
        _cancelWakeTimers.remove(cancelTimer);
        if (timer.isActive) timer.cancel();
        if (!completer.isCompleted) {
          completer.completeError(HostCallError('[cancelled] ${cancel?.reason ?? 'wake cancelled'}'));
        }
      }

      timer = Timer(Duration(microseconds: delayUs), () {
        _cancelWakeTimers.remove(cancelTimer);
        if (!completer.isCompleted) completer.complete(null);
      });
      _cancelWakeTimers.add(cancelTimer);
      if (cancel != null) {
        unawaited(cancel.whenCancelled.then((_) => cancelTimer()));
      }
      return completer.future;
    });
    runtime.bridge.registerAsync('__pbHost.webview', (List<Object?> args) async {
      final PaperbackHostBrowser? b = browser;
      if (b == null) {
        throw const HostCallError('[capability-unavailable] executeInWebView: no browser port on this host');
      }
      final Object? spec = args.isEmpty ? null : args.first;
      if (spec is! Map<String, Object?>) throw const HostCallError('executeInWebView expects an object');
      final String sourceId = _sources.length == 1 ? _sources.keys.single : '';
      try {
        return await b.executeInWebView(sourceId, spec, _currentCancel ?? CancellationToken.none);
      } on PaperbackBrowserException catch (e) {
        final SourceFailure f = e.failure;
        final String tag = f is CapabilityUnavailableFailure ? 'capability-unavailable' : f.code;
        throw HostCallError('[$tag] executeInWebView: ${f.message}');
      }
    });
    runtime.installGlobal('__pbHost.hasBrowser', c.boolean(browser != null));
    runtime.bridge.registerAsync('__pbHost.cloudflareBypass', (List<Object?> args) async {
      final PaperbackHostBrowser? b = browser;
      if (b == null) {
        throw const HostCallError(
          '[interaction-required] The source needs a Cloudflare bypass and this host has no browser',
        );
      }
      final Object? spec = args.isEmpty ? null : args.first;
      if (spec is! Map<String, Object?>) throw const HostCallError('cloudflareBypass expects an object');
      final String sourceId = _sources.length == 1 ? _sources.keys.single : '';
      try {
        return await b.bypassCloudflare(sourceId, spec, _currentCancel ?? CancellationToken.none);
      } on PaperbackBrowserException catch (e) {
        final SourceFailure f = e.failure;
        final String tag = f is CapabilityUnavailableFailure ? 'interaction-required' : f.code;
        throw HostCallError('[$tag] Cloudflare bypass: ${f.message}');
      }
    });
    _sync(
      '__pbHost.utf8Decode',
      (JsContext c, List<JsValue> a) => c.string(utf8.decode(_bytes(a), allowMalformed: true)),
    );
    _sync('__pbHost.utf8DecodeStrict', (JsContext c, List<JsValue> a) => c.string(utf8.decode(_bytes(a))));
    _sync('__pbHost.utf8Encode', (JsContext c, List<JsValue> a) => c.uint8Array(utf8.encode(_string(a))));
    _sync('__pbHost.latin1Decode', (JsContext c, List<JsValue> a) => c.string(latin1.decode(_bytes(a))));
    _sync('__pbHost.utf16Decode', (JsContext c, List<JsValue> a) {
      final Uint8List b = _bytes(a);
      final units = Uint16List(b.length ~/ 2);
      for (var i = 0; i < units.length; i++) {
        units[i] = b[2 * i] | (b[2 * i + 1] << 8);
      }
      return c.string(String.fromCharCodes(units));
    });
    _sync('__pbHost.base64Encode', (JsContext c, List<JsValue> a) => c.string(base64.encode(_bytes(a))));
    _sync('__pbHost.base64Decode', (JsContext c, List<JsValue> a) {
      String s = _string(a).replaceAll(RegExp(r'\s'), '').replaceAll('-', '+').replaceAll('_', '/');
      s = s.padRight((s.length + 3) ~/ 4 * 4, '=');
      return c.uint8Array(base64.decode(s));
    });
    _sync('__pbHost.md5', (JsContext c, List<JsValue> a) => c.string(crypto.md5.convert(_bytes(a)).toString()));
    _sync('__pbHost.hostOf', (JsContext c, List<JsValue> a) => c.string(Uri.tryParse(_string(a))?.host ?? ''));
  }

  void _sync(String name, JsValue Function(JsContext c, List<JsValue> args) fn) {
    runtime.installGlobal(
      name,
      runtime.context.newHostFunction(
        name.split('.').last,
        (JsContext c, JsValue self, List<JsValue> args) => fn(c, args),
      ),
    );
  }

  static Uint8List _bytes(List<JsValue> args) {
    if (args.isEmpty) throw ArgumentError('expected bytes');
    final Uint8List? b = args.first.bytes();
    if (b == null) throw ArgumentError('expected an ArrayBuffer or typed array');
    return b;
  }

  static String _string(List<JsValue> args) => args.isEmpty ? '' : args.first.toDartString();

  /// Runs [body] with [cancel] visible to host calls (`executeInWebView`).
  Future<T> withCancel<T>(CancellationToken? cancel, Future<T> Function() body) async {
    final CancellationToken? previous = _currentCancel;
    _currentCancel = cancel;
    try {
      return await body();
    } finally {
      _currentCancel = previous;
    }
  }

  void log(String line) => _log(line);
}

/// Typed manga metadata and chapter list returned by [PaperbackSourceHost.details].
final class PaperbackDetailsResult {
  const PaperbackDetailsResult({required this.metadata, required this.chapters});

  factory PaperbackDetailsResult.fromJson(Map<String, Object?> json) => PaperbackDetailsResult(
    metadata: MangaMetadata.fromJson(Map<String, Object?>.from(json['metadata']! as Map<Object?, Object?>)),
    chapters: <NativeChapter>[
      for (final Object? raw in json['chapters'] as List<Object?>? ?? const <Object?>[])
        if (raw is Map<Object?, Object?>) NativeChapter.fromJson(Map<String, Object?>.from(raw)),
    ],
  );

  final MangaMetadata metadata;
  final List<NativeChapter> chapters;

  Map<String, Object?> toJson() => <String, Object?>{
    'metadata': metadata.toJson(),
    'chapters': <Map<String, Object?>>[for (final NativeChapter c in chapters) c.toJson()],
  };
}

/// One typed manga entry returned by Paperback search or browse operations.
final class PaperbackSearchItem {
  const PaperbackSearchItem({
    required this.mangaId,
    this.title,
    this.imageUrl,
    this.subtitle,
  });

  factory PaperbackSearchItem.fromJson(Map<String, Object?> json) => PaperbackSearchItem(
    mangaId: json['mangaId']! as String,
    title: json['title'] as String?,
    imageUrl: json['imageUrl'] as String?,
    subtitle: json['subtitle'] as String?,
  );

  final String mangaId;
  final String? title;
  final String? imageUrl;
  final String? subtitle;

  Map<String, Object?> toJson() => <String, Object?>{
    'mangaId': mangaId,
    if (title != null) 'title': title,
    if (imageUrl != null) 'imageUrl': imageUrl,
    if (subtitle != null) 'subtitle': subtitle,
  };
}

/// A page of typed Paperback search or browse results.
final class PaperbackSearchPage {
  const PaperbackSearchPage({required this.items, this.nextCursor});

  factory PaperbackSearchPage.fromRawJs(Map<String, Object?> ok) => PaperbackSearchPage(
    items: <PaperbackSearchItem>[
      for (final Object? i in ok['items'] as List<Object?>? ?? const <Object?>[])
        if (i is Map<Object?, Object?> && i['mangaId'] is String)
          PaperbackSearchItem.fromJson(Map<String, Object?>.from(i)),
    ],
    nextCursor: ok['metadataJson'] as String?,
  );

  factory PaperbackSearchPage.fromJson(Map<String, Object?> json) => PaperbackSearchPage(
    items: <PaperbackSearchItem>[
      for (final Object? i in json['items'] as List<Object?>? ?? const <Object?>[])
        if (i is Map<Object?, Object?> && i['mangaId'] is String)
          PaperbackSearchItem.fromJson(Map<String, Object?>.from(i)),
    ],
    nextCursor: json['nextCursor'] as String?,
  );

  final List<PaperbackSearchItem> items;
  final String? nextCursor;

  Map<String, Object?> toJson() => <String, Object?>{
    'items': <Map<String, Object?>>[for (final PaperbackSearchItem i in items) i.toJson()],
    'nextCursor': nextCursor,
  };

  /// Converts this Paperback page into a contract [SearchPage].
  SearchPage toSearchPage({
    required SourceIdentity identity,
    required String settingsRevision,
    required PaperbackApiFamily family,
  }) => SearchPage(
    hits: <SearchHit>[
      for (final PaperbackSearchItem item in items)
        SearchHit(
          ref: NativeMangaRef(
            source: identity,
            mangaId: item.mangaId,
            settingsRevision: settingsRevision,
            context: <String, Object?>{
              'apiFamily': family.wire,
              if (item.subtitle != null) 'subtitle': item.subtitle,
            },
          ),
          title: item.title ?? item.mangaId,
          coverUrl: item.imageUrl,
        ),
    ],
    nextCursor: items.isEmpty ? null : nextCursor,
  );
}

/// Maps adapter details output to [MangaMetadata].
MangaMetadata metadataOf(Map<String, Object?> details) {
  final m = details['metadata']! as Map<String, Object?>;
  return MangaMetadata.fromJson(<String, Object?>{
    ...m,
    'status': publishingStatusOf(m['status'] as String?).name,
    for (final String key in const <String>['altTitles', 'authors', 'artists', 'tags']) key: _strings(m[key]),
  });
}

/// Maps adapter details output to [NativeChapter]s, keeping the source's
/// chapter IDs and order exactly.
List<NativeChapter> chaptersOf(Map<String, Object?> details, PaperbackApiFamily family) => <NativeChapter>[
  for (final Object? c in details['chapters'] as List<Object?>? ?? const <Object?>[])
    if (c is Map<String, Object?> && c['chapterId'] is String)
      NativeChapter(
        chapterId: c['chapterId']! as String,
        sourceOrder: c['sourceOrder']! as int,
        context: <String, Object?>{
          'apiFamily': family.wire,
          for (final MapEntry<String, Object?> e
              in (c['context'] as Map<String, Object?>? ?? const <String, Object?>{}).entries)
            if (e.value != null) e.key: e.value,
        },
        title: c['title'] as String?,
        chapterNumber: (c['chapterNumber'] as num?)?.toDouble(),
        volumeNumber: (c['volumeNumber'] as num?)?.toDouble(),
        scanlators: _strings(c['scanlators']),
        language: c['language'] as String?,
        dateUploaded: c['dateUploaded'] is String ? DateTime.tryParse(c['dateUploaded']! as String)?.toUtc() : null,
      ),
];

/// Paperback status strings are free text; map the common spellings.
PublishingStatus publishingStatusOf(String? status) {
  final String s = (status ?? '').toLowerCase();
  if (s.contains('ongoing') || s.contains('releasing') || s.contains('publishing')) return PublishingStatus.ongoing;
  if (s.contains('complete') || s.contains('finished') || s.contains('ended')) return PublishingStatus.completed;
  if (s.contains('hiatus')) return PublishingStatus.hiatus;
  if (s.contains('cancel') || s.contains('dropped') || s.contains('abandon')) return PublishingStatus.cancelled;
  return PublishingStatus.unknown;
}

List<String> _strings(Object? v) => v is List<Object?>
    ? <String>[
        for (final Object? s in v)
          if (s is String) s,
      ]
    : const <String>[];
