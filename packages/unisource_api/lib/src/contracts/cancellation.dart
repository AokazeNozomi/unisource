import 'dart:async';

/// Handle returned by [CancellationToken.addListener] to detach the callback
/// once an operation settles, preventing listener retention on long-lived tokens
/// (including [CancellationToken.none]).
abstract interface class CancellationRegistration {
  /// Removes the listener from the owning [CancellationToken]. Idempotent.
  void cancel();
}

final class _NoopRegistration implements CancellationRegistration {
  const _NoopRegistration();

  @override
  void cancel() {}
}

final class _CallbackRegistration implements CancellationRegistration {
  _CallbackRegistration(this._source, this._callback);

  final CancellationSource _source;
  void Function()? _callback;

  @override
  void cancel() {
    final void Function()? cb = _callback;
    if (cb == null) return;
    _callback = null;
    _source._listeners.remove(cb);
  }
}

/// Cooperative cancellation signal passed into runtime operations.
final class CancellationToken {
  CancellationToken._(this._source, {required this.canCancel});

  /// A token that is never cancelled.
  static final CancellationToken none = CancellationToken._(CancellationSource._never(), canCancel: false);

  final CancellationSource _source;

  /// Whether this token can ever transition to cancelled (`false` for [none]).
  final bool canCancel;

  /// Whether cancellation was requested.
  bool get isCancelled => _source._cancelled;

  /// Reason passed to [CancellationSource.cancel], if cancelled.
  String? get reason => _source._reason;

  /// Completes when cancellation is requested.
  Future<void> get whenCancelled => _source._completer.future;

  /// Registers [listener] to run when cancellation is requested, returning a
  /// detachable [CancellationRegistration].
  ///
  /// For [CancellationToken.none] this is a zero-allocation no-op. If already
  /// cancelled, [listener] is invoked immediately via microtask.
  CancellationRegistration addListener(void Function() listener) {
    if (!canCancel) return const _NoopRegistration();
    if (_source._cancelled) {
      scheduleMicrotask(listener);
      return const _NoopRegistration();
    }
    _source._listeners.add(listener);
    return _CallbackRegistration(_source, listener);
  }
}

/// Owner side of a [CancellationToken].
final class CancellationSource {
  CancellationSource() {
    token = CancellationToken._(this, canCancel: true);
  }

  CancellationSource._never();

  late final CancellationToken token;
  final Completer<void> _completer = Completer<void>();
  final List<void Function()> _listeners = <void Function()>[];
  bool _cancelled = false;
  String? _reason;

  /// Number of currently attached detachable listeners (for leak checks).
  int get listenerCount => _listeners.length;

  /// Requests cancellation. Later calls are ignored.
  void cancel([String reason = 'cancelled']) {
    if (_cancelled) return;
    _cancelled = true;
    _reason = reason;
    final snapshot = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in snapshot) {
      listener();
    }
    _completer.complete();
  }
}
