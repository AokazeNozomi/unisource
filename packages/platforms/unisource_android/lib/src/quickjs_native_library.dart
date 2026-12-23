import 'dart:ffi';

import 'package:unisource_android/src/aidoku_backend.dart' show NativeLibraryLoader;
import 'package:unisource_api/unisource_api.dart';

/// The QuickJS-ng library packaged in `lib/<abi>/` by the `quickjs` build
/// hook, shared by Android Paperback and Mangayomi JS hosts.
const String quickjsNativeLibrary = 'libquickjs.so';

void _dlopen(String fileName) => DynamicLibrary.open(fileName);

/// Verifies that [quickjsNativeLibrary] loads in this Android process.
/// Returns `null` when available, otherwise a [RuntimeUnavailableFailure]
/// naming [runtimeName] and the library.
RuntimeUnavailableFailure? checkQuickJsNativeLibrary({
  NativeLibraryLoader loadLibrary = _dlopen,
  String runtimeName = 'QuickJS',
}) {
  try {
    loadLibrary(quickjsNativeLibrary);
    return null;
  } on Object catch (e) {
    return RuntimeUnavailableFailure(
      '$runtimeName runtime unavailable: $quickjsNativeLibrary did not load ($e)',
    );
  }
}
