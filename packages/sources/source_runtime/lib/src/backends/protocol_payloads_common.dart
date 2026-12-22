/// Shared Protobuf payload base types and domain↔proto converters.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart' show Int64;
import 'package:source_runtime/src/backends/proto/worker_rpc.pb.dart' as pb;
import 'package:source_runtime/src/contracts/browser_port.dart';
import 'package:source_runtime/src/contracts/identity.dart';
import 'package:source_runtime/src/contracts/source.dart';

/// A Protobuf-encodable payload.
abstract interface class ProtocolPayload {
  Uint8List toProtoBytes();
}

/// An operation with no data.
final class EmptyPayload implements ProtocolPayload {
  const EmptyPayload();

  @override
  Uint8List toProtoBytes() => Uint8List(0);
}

/// Operations the supervisor sends in `req` frames.
enum WorkerOperation {
  handshake('handshake', perPackage: false, requiresLoadedPackage: false),
  artifactPrepare('artifact.prepare', requiresLoadedPackage: false),
  packageLoad('package.load', requiresLoadedPackage: false),
  packageUnload('package.unload'),
  settingsUpdate('settings.update'),
  search('search'),
  details('details'),
  browse('browse'),
  pageList('page_list'),
  filters('filters'),
  dispose('dispose'),
  shutdown('shutdown', perPackage: false, requiresLoadedPackage: false);

  const WorkerOperation(this.wire, {this.perPackage = true, this.requiresLoadedPackage = true});

  final String wire;
  final bool perPackage;
  final bool requiresLoadedPackage;
}

/// A typed `req` payload whose `ok` reply decodes to [R].
abstract base class WorkerRequest<R extends ProtocolPayload> implements ProtocolPayload {
  const WorkerRequest();

  WorkerOperation get operation;

  R decodeResponse(Uint8List ok);
}

// --- Shared proto conversions ------------------------------------------------

pb.ArtifactBinding artifactToProto(ArtifactBinding a) =>
    pb.ArtifactBinding(sha256: a.sha256, kind: a.kind, version: a.version);

ArtifactBinding artifactFromProto(pb.ArtifactBinding a) {
  if (a.sha256.isEmpty || a.kind.isEmpty || a.version.isEmpty) {
    throw const FormatException('ArtifactBinding is missing sha256, kind, or version');
  }
  return ArtifactBinding(sha256: a.sha256, kind: a.kind, version: a.version);
}

pb.SourceIdentity sourceIdentityToProto(SourceIdentity s) => pb.SourceIdentity(
  ecosystem: s.ecosystem,
  packageId: s.packageId,
  sourceId: s.sourceId,
  artifact: artifactToProto(s.artifact),
);

SourceIdentity sourceIdentityFromProto(pb.SourceIdentity s) {
  if (s.ecosystem.isEmpty || s.packageId.isEmpty || s.sourceId.isEmpty || !s.hasArtifact()) {
    throw const FormatException('SourceIdentity is missing required fields');
  }
  return SourceIdentity(
    ecosystem: s.ecosystem,
    packageId: s.packageId,
    sourceId: s.sourceId,
    artifact: artifactFromProto(s.artifact),
  );
}

pb.NativeMangaRef mangaRefToProto(NativeMangaRef r) => pb.NativeMangaRef(
  source: sourceIdentityToProto(r.source),
  mangaId: r.mangaId,
  settingsRevision: r.settingsRevision,
  contextJson: jsonEncode(r.context),
);

NativeMangaRef mangaRefFromProto(pb.NativeMangaRef r) {
  if (!r.hasSource() || r.mangaId.isEmpty) {
    throw const FormatException('NativeMangaRef is missing source or mangaId');
  }
  final Map<String, Object?> context = r.contextJson.isEmpty
      ? const <String, Object?>{}
      : (jsonDecode(r.contextJson) as Map<Object?, Object?>).cast<String, Object?>();
  return NativeMangaRef(
    source: sourceIdentityFromProto(r.source),
    mangaId: r.mangaId,
    settingsRevision: r.settingsRevision,
    context: context,
  );
}

pb.SettingValue _settingValueToProto(Object value) => switch (value) {
  final String s => pb.SettingValue(stringVal: s),
  final bool b => pb.SettingValue(boolVal: b),
  final int i => pb.SettingValue(intVal: Int64(i)),
  final Set<String> ss => pb.SettingValue(stringList: pb.StringList(values: ss.toList()..sort())),
  final List<String> ss => pb.SettingValue(stringList: pb.StringList(values: ss)),
  _ => throw ArgumentError('Unsupported setting value: ${value.runtimeType}'),
};

pb.SettingsPayload settingsToProto(SettingsSnapshot s) => pb.SettingsPayload(
  values: <String, pb.SettingValue>{
    for (final MapEntry<String, Object> e in s.values.entries) e.key: _settingValueToProto(e.value),
  },
  secrets: s.secrets,
  revision: s.revision,
  sources: <String, pb.SourceSettingsScope>{
    for (final MapEntry<String, SourceScopedSettings> e in s.sources.entries)
      e.key: pb.SourceSettingsScope(
        values: <String, pb.SettingValue>{
          for (final MapEntry<String, Object> v in e.value.values.entries) v.key: _settingValueToProto(v.value),
        },
        secrets: e.value.secrets,
      ),
  },
);

SourceCapabilities capabilitiesFromProto(pb.SourceCapabilities c) => SourceCapabilities(
  operations: <SourceOperation>{for (final String op in c.operations) SourceOperation.values.byName(op)},
  apiFamilies: c.apiFamilies.toSet(),
  requiresBrowser: c.requiresBrowser,
);

pb.BrowserCookie browserCookieToProto(BrowserCookie c) => pb.BrowserCookie(
  name: c.name,
  value: c.value,
  domain: c.domain,
  path: c.path,
  expires: c.expires?.toUtc().toIso8601String(),
  secure: c.secure,
  httpOnly: c.httpOnly,
);

List<pb.FilterValue> filterValuesToProto(List<FilterValue> filters) => <pb.FilterValue>[
  for (final FilterValue f in filters) pb.FilterValue(id: f.id, valueJson: jsonEncode(f.value)),
];

List<FilterValue> filterValuesFromProto(List<pb.FilterValue> filters) => <FilterValue>[
  for (final pb.FilterValue f in filters)
    FilterValue(id: f.id, value: f.valueJson.isEmpty ? null : jsonDecode(f.valueJson)),
];

BrowserCookie browserCookieFromProto(pb.BrowserCookie c) => BrowserCookie(
  name: c.name,
  value: c.value,
  domain: c.hasDomain() ? c.domain : null,
  path: c.hasPath() ? c.path : null,
  expires: c.hasExpires() ? DateTime.parse(c.expires) : null,
  secure: c.secure,
  httpOnly: c.httpOnly,
);

final class WorkerSearchHit {
  const WorkerSearchHit({required this.hit, this.handle});

  final SearchHit hit;
  final String? handle;
}

final class WorkerSearchResponse implements ProtocolPayload {
  WorkerSearchResponse({
    required List<WorkerSearchHit> hits,
    this.nextCursor,
    List<String> warnings = const <String>[],
  }) : hits = List<WorkerSearchHit>.unmodifiable(hits),
       warnings = List<String>.unmodifiable(warnings);

  final List<WorkerSearchHit> hits;
  final String? nextCursor;
  final List<String> warnings;

  @override
  Uint8List toProtoBytes() => pb.SearchResponse(
    hits: <pb.SearchHit>[
      for (final WorkerSearchHit h in hits)
        pb.SearchHit(
          ref: mangaRefToProto(h.hit.ref),
          title: h.hit.title,
          coverUrl: h.hit.coverUrl,
          authors: h.hit.authors,
          handle: h.handle,
        ),
    ],
    nextCursor: nextCursor,
    warnings: warnings,
  ).writeToBuffer();
}
