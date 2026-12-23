import 'dart:async';

/// Ref-counted package closer shared by every session opened from one
/// `SourcePackage`.
///
/// Closing a single session in a multi-source package (such as a Tachi factory
/// APK) only closes the underlying package and releases its artifact lease once
/// every sibling session has closed. Each session's close callback is
/// idempotent.
final class PackageSessionCloser {
  PackageSessionCloser(int sessionCount, this._closePackage) : _remaining = sessionCount;

  final Future<void> Function() _closePackage;
  int _remaining;
  Future<void>? _closing;

  /// Returns an idempotent close callback for one session owned by this package.
  Future<void> Function() sessionClose() {
    var closed = false;
    return () async {
      if (closed) return;
      closed = true;
      _remaining -= 1;
      if (_remaining <= 0) {
        await (_closing ??= _closePackage());
      }
    };
  }
}
