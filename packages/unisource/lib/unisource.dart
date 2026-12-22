/// Unified multi-ecosystem, multi-content extension API surface.
///
/// Import `package:unisource/unisource.dart` for the generalized media-agnostic
/// contract (`ContentKind`, `ItemRef`, `ItemMetadata`, `ContentUnit`,
/// `ItemSnapshot`, sealed `UnitContent`, `UnisourceSession`, `UnisourceLoader`,
/// `UnisourceRegistry`). On `dart:io` platforms, this also exports the unified
/// ecosystem loaders (`AidokuUnisourceLoader`, `PaperbackUnisourceLoader`,
/// `MangayomiUnisourceLoader`, `TachiUnisourceLoader`).
///
/// For ecosystem-specific native types or lower-level APIs, import the
/// dedicated library file:
/// - `package:unisource/aidoku.dart`
/// - `package:unisource/paperback.dart`
/// - `package:unisource/mangayomi.dart`
/// - `package:unisource/tachi.dart`
/// - `package:unisource/io.dart`
library;

export 'package:source_runtime/source_contracts.dart';

export 'src/loaders/bytes_artifact.dart';
export 'src/loaders/native_loaders_stub.dart' if (dart.library.io) 'src/loaders/native_loaders_io.dart';
export 'src/loaders/trust_gate.dart';
