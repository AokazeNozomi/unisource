/// Pure-Dart `dart:io` source runtime execution and supervision plumbing.
///
/// Re-exports `unisource_api` and adds the worker protocol, supervisor with
/// injected process launch, conversion-scoped owner, artifact cache, and
/// browser reverse bridge.
library;

export 'package:unisource_api/unisource_api.dart';

export 'src/browser/browser_reverse_bridge.dart';
export 'src/cache/artifact_cache.dart';
export 'src/cache/file_artifact_byte_cache.dart';
export 'src/protocol/protocol.dart';
export 'src/worker/conversion_runtime_scope.dart';
export 'src/worker/worker_process.dart';
export 'src/worker/worker_source_session.dart';
export 'src/worker/worker_supervisor.dart';
export 'src/worker/worker_types.dart';
