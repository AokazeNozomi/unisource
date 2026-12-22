/// Unified multi-ecosystem, multi-content extension API surface.
///
/// Import `package:unisource/unisource.dart` for the generalized media-agnostic
/// contract (`ContentKind`, `ItemRef`, `ItemMetadata`, `ContentUnit`,
/// `ItemSnapshot`, sealed `UnitContent`, `UnisourceSession`, `UnisourceLoader`,
/// `UnisourceRegistry`, and unified loaders for every supported ecosystem).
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

export 'src/loaders/aidoku_unisource_loader.dart';
export 'src/loaders/bytes_artifact.dart';
export 'src/loaders/mangayomi_unisource_loader.dart';
export 'src/loaders/paperback_unisource_loader.dart';
export 'src/loaders/tachi_unisource_loader.dart';
export 'src/loaders/trust_gate.dart';
