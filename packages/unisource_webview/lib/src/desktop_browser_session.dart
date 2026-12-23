import 'dart:async';

import 'package:meta/meta.dart';
import 'package:unisource_api/unisource_api.dart';
import 'package:unisource_webview/src/helper_process.dart';

/// Host interface exposed by `DesktopBrowserPort` to its sessions.
abstract interface class DesktopBrowserPortHost {
  int get validFrom;
  bool get allowVisibleWindows;
  bool get testHooks;
  void Function(String line)? get onLog;
  void removeSession(String id);
}

/// Maps `desktop_webview_helper` JSON replies and payloads to/from
/// `source_runtime` browser contract types.
abstract final class DesktopHelperWireCodec {
  static BrowserOutcome<T> mapReply<T>(
    HelperReply reply,
    BrowserOutcome<T> Function(Map<String, Object?> ok) onOk,
    String contractOp,
  ) => switch (reply) {
    HelperOk(:final Map<String, Object?> value) => onOk(value),
    // Report the contract operation, never the helper's own wire name.
    HelperError(code: 'capability-unavailable', :final String message) => BrowserCapabilityUnavailable<T>(
      contractOp,
      message,
    ),
    HelperError(code: 'navigation-failed', :final String message, :final String? url) => BrowserNavigationFailed<T>(
      Uri.tryParse(url ?? '') ?? Uri(),
      message,
    ),
    HelperError(code: 'interaction-required', :final String message) => BrowserInteractionRequired<T>(message),
    HelperError(code: 'cancelled' || 'session-closed', :final String message) => BrowserCancelled<T>(message),
    HelperError(:final String code, :final String message) => BrowserCapabilityUnavailable<T>(
      contractOp,
      '$code: $message',
    ),
    HelperGone(:final String reason) => BrowserCancelled<T>(reason),
  };

  static BrowserOutcome<BrowserPage> decodePage(Map<String, Object?> ok) => BrowserCompleted<BrowserPage>(
    BrowserPage(finalUrl: Uri.parse(ok['finalUrl']! as String), statusCode: ok['status'] as int?),
  );

  static BrowserOutcome<void> decodeDone(Map<String, Object?> _) => const BrowserCompleted<void>(null);

  static BrowserCookie decodeCookie(Map<String, Object?> c) => BrowserCookie(
    name: c['name']! as String,
    value: c['value']! as String,
    domain: c['domain'] as String?,
    path: c['path'] as String?,
    expires: c['expiresUnix'] == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch((c['expiresUnix']! as int) * 1000, isUtc: true),
    secure: c['secure'] as bool? ?? false,
    httpOnly: c['httpOnly'] as bool? ?? false,
  );

  static Map<String, Object?> encodeCookie(BrowserCookie cookie) => <String, Object?>{
    'name': cookie.name,
    'value': cookie.value,
    'domain': ?cookie.domain,
    'path': ?cookie.path,
    if (cookie.expires != null) 'expiresUnix': cookie.expires!.toUtc().millisecondsSinceEpoch ~/ 1000,
    'secure': cookie.secure,
    'httpOnly': cookie.httpOnly,
  };

  static BrowserCapabilityUnavailable<void> crashCloseError(String reason) => BrowserCapabilityUnavailable<void>(
    'close',
    'Browser helper exited before confirming storage deletion ($reason); the next helper start-up wipes its data',
  );
}

/// One source-scoped WebView session in the desktop helper process.
class DesktopBrowserSession implements BrowserSession {
  DesktopBrowserSession({
    required this.host,
    required this.helper,
    required this.id,
    required this.source,
    required this.generation,
  });

  final DesktopBrowserPortHost host;

  /// The helper process backing this session.
  final HelperProcess helper;

  @override
  final String id;

  @override
  final SourceIdentity source;

  @override
  final int generation;

  final BrowserOpTracker _ops = BrowserOpTracker();
  final Map<String, void Function(String message)> _handlers = <String, void Function(String message)>{};
  BrowserPendingOp<void>? _interaction;
  String? _closedReason;
  BrowserOutcome<void>? _closeAfterCrash;

  bool get isClosed => _closedReason != null;

  /// Whether a [showForInteraction] call is in progress.
  bool get isShowing => !isClosed && _interaction != null && !_interaction!.isSettled;

  BrowserCancelled<T>? checkAlive<T>(CancellationToken? cancel) => BrowserOpTracker.checkAlive<T>(
    closedReason: _closedReason,
    generation: generation,
    validFrom: host.validFrom,
    cancel: cancel,
  );

  Future<BrowserOutcome<T>> invokeHelper<T>(
    String op,
    Map<String, Object?> params,
    CancellationToken? cancel,
    BrowserOutcome<T> Function(Map<String, Object?> ok) onOk, {
    String? operation,
    BrowserCapabilityUnavailable<T>? refused,
    BrowserOutcome<T>? Function(HelperError error)? onError,
    void Function()? onCancelled,
  }) async {
    final BrowserCancelled<T>? dead = checkAlive<T>(cancel);
    if (dead != null) return dead;
    if (refused != null) return refused;
    final String contractOp = operation ?? op;
    final BrowserPendingOp<T> pending = _ops.track<T>(contractOp, cancel, onCancel: onCancelled);
    unawaited(
      helper.request(op, <String, Object?>{...params, 'session': id}).then((HelperReply reply) {
        if (reply is HelperError) {
          final BrowserOutcome<T>? custom = onError?.call(reply);
          if (custom != null) {
            pending.settle(custom);
            return;
          }
        }
        pending.settle(DesktopHelperWireCodec.mapReply<T>(reply, onOk, contractOp));
      }),
    );
    return pending.future;
  }

  @override
  Future<BrowserOutcome<BrowserPage>> loadUrl(
    Uri url, {
    Map<String, String> headers = const <String, String>{},
    CancellationToken? cancel,
  }) => invokeHelper<BrowserPage>(
    'load',
    <String, Object?>{'url': url.toString(), if (headers.isNotEmpty) 'headers': headers},
    cancel,
    DesktopHelperWireCodec.decodePage,
    operation: 'loadUrl',
    refused: BrowserUrlPolicy.checkNavigation<BrowserPage>(url, 'loadUrl'),
    onCancelled: stopLoading,
  );

  @override
  Future<BrowserOutcome<BrowserPage>> loadData(String html, {required Uri baseUrl, CancellationToken? cancel}) =>
      invokeHelper<BrowserPage>(
        'loadData',
        <String, Object?>{'html': html, 'baseUrl': baseUrl.toString()},
        cancel,
        DesktopHelperWireCodec.decodePage,
        refused: BrowserUrlPolicy.checkBaseUrl<BrowserPage>(baseUrl, 'loadData'),
        onCancelled: stopLoading,
      );

  void stopLoading() => unawaited(helper.request('stop', <String, Object?>{'session': id}));

  /// Evaluates [script]; a promise result is awaited.
  ///
  /// A script that throws (or a rejected promise) is [BrowserScriptError];
  /// `no-script-bridge` and `navigated` are logged and complete with `'null'`.
  @override
  Future<BrowserOutcome<String>> evaluate(String script, {CancellationToken? cancel}) => invokeHelper<String>(
    'eval',
    <String, Object?>{'script': script},
    cancel,
    (Map<String, Object?> ok) => BrowserCompleted<String>(ok['result']! as String),
    operation: 'evaluate',
    onError: (HelperError err) {
      if (err.code != 'script-error' && err.code != 'no-script-bridge' && err.code != 'navigated') return null;
      host.onLog?.call('[desktop_webview] ${err.code} in session $id: ${err.message}');
      return err.code == 'script-error'
          ? BrowserScriptError<String>(err.message)
          : const BrowserCompleted<String>('null');
    },
  );

  @override
  Future<BrowserOutcome<void>> setMessageHandler(String name, void Function(String message)? handler) async {
    final BrowserCancelled<void>? dead = checkAlive<void>(null);
    if (dead != null) return dead;
    // Any identifier, `ipc` included (protocol 1.2 reserves none).
    final BrowserCapabilityUnavailable<void>? invalid = BrowserMessageChannel.checkName<void>(name);
    if (invalid != null) return invalid;
    // Register/remove before sending the command so messages posted as soon as
    // the helper injects the channel are never dropped while awaiting the reply.
    final void Function(String message)? previous = _handlers[name];
    if (handler == null) {
      _handlers.remove(name);
    } else {
      _handlers[name] = handler;
    }
    final BrowserOutcome<void> outcome = await invokeHelper<void>(
      'channel',
      <String, Object?>{'name': name, 'enabled': handler != null},
      null,
      DesktopHelperWireCodec.decodeDone,
      operation: 'setMessageHandler',
    );
    if (outcome is! BrowserCompleted<void> && !isClosed && identical(_handlers[name], handler)) {
      if (previous == null) {
        _handlers.remove(name);
      } else {
        _handlers[name] = previous;
      }
    }
    return outcome;
  }

  @override
  Future<BrowserOutcome<List<BrowserCookie>>> getCookies(Uri url, {CancellationToken? cancel}) =>
      invokeHelper<List<BrowserCookie>>(
        'cookies',
        <String, Object?>{'url': url.toString()},
        cancel,
        (Map<String, Object?> ok) => BrowserCompleted<List<BrowserCookie>>(<BrowserCookie>[
          for (final Object? c in ok['cookies']! as List<Object?>)
            DesktopHelperWireCodec.decodeCookie(c! as Map<String, Object?>),
        ]),
        operation: 'getCookies',
        refused: BrowserUrlPolicy.checkBaseUrl<List<BrowserCookie>>(url, 'getCookies'),
      );

  @override
  Future<BrowserOutcome<void>> setCookie(Uri url, BrowserCookie cookie, {CancellationToken? cancel}) =>
      invokeHelper<void>(
        'setCookie',
        <String, Object?>{'url': url.toString(), 'cookie': DesktopHelperWireCodec.encodeCookie(cookie)},
        cancel,
        DesktopHelperWireCodec.decodeDone,
        refused: BrowserUrlPolicy.checkBaseUrl<void>(url, 'setCookie'),
      );

  @override
  Future<BrowserOutcome<void>> setUserAgent(String userAgent, {CancellationToken? cancel}) => invokeHelper<void>(
    'userAgent',
    <String, Object?>{'userAgent': userAgent},
    cancel,
    DesktopHelperWireCodec.decodeDone,
    operation: 'setUserAgent',
  );

  /// Shows the session's window until the user closes it (completed), the
  /// [timeout] expires (interaction-required; the window is hidden), the
  /// caller cancels, or the session closes (cancelled).
  @override
  Future<BrowserOutcome<void>> showForInteraction({required Duration timeout, CancellationToken? cancel}) async {
    final BrowserCancelled<void>? dead = checkAlive<void>(cancel);
    if (dead != null) return dead;
    if (!host.allowVisibleWindows) {
      return const BrowserInteractionRequired<void>('Visible browser windows are disabled for this run');
    }
    if (helper.usingVirtualDisplay && !host.testHooks) {
      return const BrowserInteractionRequired<void>('No graphical display available (running under xvfb-run)');
    }
    if (_interaction != null && !_interaction!.isSettled) {
      return const BrowserCapabilityUnavailable<void>('showForInteraction', 'An interaction is already showing');
    }
    final BrowserPendingOp<void> interaction = _interaction = BrowserPendingOp<void>(
      'showForInteraction',
      onCancel: hideIfOpen,
    )..bindCancellation(cancel);
    final HelperReply shown = await helper.request('show', <String, Object?>{'session': id});
    if (shown is! HelperOk) {
      interaction.settle(
        DesktopHelperWireCodec.mapReply<void>(shown, DesktopHelperWireCodec.decodeDone, 'showForInteraction'),
      );
      if (identical(_interaction, interaction)) _interaction = null;
      return interaction.future;
    }
    if (interaction.isSettled) {
      // Cancelled or closed while `show` was in flight: ensure the window does
      // not stay visible after the earlier cancel fired before `show` completed.
      hideIfOpen();
      if (identical(_interaction, interaction)) _interaction = null;
      return interaction.future;
    }
    final timer = Timer(timeout, () {
      if (interaction.needInteraction('Interaction timed out after $timeout')) hideIfOpen();
    });
    try {
      return await interaction.future;
    } finally {
      timer.cancel();
      if (identical(_interaction, interaction)) _interaction = null;
    }
  }

  void hideIfOpen() {
    if (!isClosed) unawaited(helper.request('hide', <String, Object?>{'session': id}));
  }

  // --- Desktop extensions beyond the BrowserPort contract -----------------

  /// Hides a shown window without ending the session.
  Future<BrowserOutcome<void>> hide() =>
      invokeHelper<void>('hide', const <String, Object?>{}, null, DesktopHelperWireCodec.decodeDone);

  /// Asks the helper to act as if the user closed the window (needs
  /// `DesktopWebViewConfig.testHooks`).
  @visibleForTesting
  Future<BrowserOutcome<void>> debugRequestClose() =>
      invokeHelper<void>('debugRequestClose', const <String, Object?>{}, null, DesktopHelperWireCodec.decodeDone);

  // --- events and lifetime -------------------------------------------------

  void handleEvent(Map<String, Object?> event) {
    if (isClosed || generation < host.validFrom) return;
    switch (event['ev']) {
      case 'message':
        _handlers[event['name']]?.call(event['message']! as String);
      case 'interactionEnded':
        final String reason = event['reason'] as String? ?? 'closed';
        _interaction?.settle(
          reason == 'closed'
              ? const BrowserCompleted<void>(null)
              : BrowserCancelled<void>('Interaction ended: $reason'),
        );
    }
  }

  /// Settles every pending operation as cancelled and stops accepting new ones.
  void terminate(String reason, {bool helperDied = false}) {
    _closedReason ??= reason;
    if (helperDied) _closeAfterCrash = DesktopHelperWireCodec.crashCloseError(reason);
    _ops.cancelAll(reason);
    _interaction?.cancel(reason);
    _handlers.clear();
  }

  Future<void> fenceClose(String reason) async {
    if (isClosed) return;
    terminate(reason);
    host.removeSession(id);
    final BrowserOutcome<void> closed = await closeInHelper();
    if (closed is! BrowserCompleted<void>) {
      host.onLog?.call('[desktop_webview] closing fenced session $id of $source did not complete: $closed');
    }
  }

  Future<BrowserOutcome<void>> closeInHelper() async => switch (await helper.request(
    'close',
    <String, Object?>{'session': id},
  )) {
    HelperOk() => const BrowserCompleted<void>(null),
    HelperError(code: 'session-closed') => const BrowserCompleted<void>(null),
    HelperError(:final String message) => BrowserCapabilityUnavailable<void>('close', message),
    HelperGone(:final String reason) => DesktopHelperWireCodec.crashCloseError(reason),
  };

  @override
  Future<BrowserOutcome<void>> close() async {
    if (isClosed) return _closeAfterCrash ?? const BrowserCompleted<void>(null);
    terminate('Session closed');
    host.removeSession(id);
    return closeInHelper();
  }
}
