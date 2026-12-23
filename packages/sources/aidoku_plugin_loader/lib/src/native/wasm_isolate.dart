import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/aidoku_host.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_command_dispatch.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_isolate_messages.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_semaphore_io.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_shared_state_io.dart';
import 'package:aidoku_plugin_loader/src/wasm/lazy_wasm_runner.dart';
import 'package:aidoku_plugin_loader/src/wasm/wasm_runner.dart';
import 'package:jsoup/jsoup.dart';

export 'wasm_isolate_messages.dart';

Future<void> wasmIsolateMain(WasmIsolateInit init) async {
  final cmdPort = ReceivePort();
  // Let the main isolate know where to send commands.
  init.handshakePort.send(cmdPort.sendPort);

  final store = HostStore();

  // Forward partial results from the WASM isolate to the main isolate.
  store.partialResults.listen((Uint8List bytes) => init.asyncPort.send(WasmPartialResultMsg(bytes)));

  // Seed defaults from settings.json before WASM starts.
  store.defaults.addAll(init.initialDefaults);

  // Build the synchronous async-dispatch closures.
  // These are called from within NativeCallable callbacks (synchronous from
  // WASM's perspective) and block this thread via the OS semaphore while the
  // main isolate handles the actual async work.

  ({int statusCode, Uint8List? body, Map<String, String> headers}) asyncHttp(
    String url,
    int method,
    Map<String, String> headers,
    Uint8List? body,
    double timeout,
  ) {
    // 1. Send the request to the main isolate (non-blocking).
    init.asyncPort.send(
      WasmHttpMsg(
        url: url,
        method: method,
        headers: headers,
        timeout: timeout,
        semaphoreAddress: init.semaphoreAddress,
        resultSlotAddress: init.resultSlotAddress,
        statusSlotAddress: init.statusSlotAddress,
        bufferPtrSlotAddress: init.bufferPtrSlotAddress,
        bufferLenSlotAddress: init.bufferLenSlotAddress,
        headersPtrSlotAddress: init.headersPtrSlotAddress,
        headersLenSlotAddress: init.headersLenSlotAddress,
        body: body != null ? List<int>.from(body) : null,
      ),
    );
    // 2. Block this thread until the main isolate signals.
    WasmSemaphore.fromAddress(init.semaphoreAddress).wait();
    // 3. Read result from shared native memory.
    final int result = WasmSharedState.readResult(init.resultSlotAddress);
    if (result != 0) {
      return (statusCode: -1, body: null, headers: const <String, String>{});
    }
    final int statusCode = WasmSharedState.readStatus(init.statusSlotAddress);
    final Uint8List respBody = WasmSharedState.readResponse(init.bufferPtrSlotAddress, init.bufferLenSlotAddress);
    final Map<String, String> respHeaders = WasmSharedState.readHeaders(
      init.headersPtrSlotAddress,
      init.headersLenSlotAddress,
    );
    return (statusCode: statusCode, body: respBody, headers: respHeaders);
  }

  void asyncSleep(int seconds) {
    init.asyncPort.send(
      WasmSleepMsg(
        seconds: seconds,
        semaphoreAddress: init.semaphoreAddress,
      ),
    );
    WasmSemaphore.fromAddress(init.semaphoreAddress).wait();
  }

  // Lazy runner proxy (breaks circular dep between imports and runner).
  final lazyRunner = LazyWasmRunner();
  final List<String> callErrors = [];
  void sendLog(String message) {
    init.asyncPort.send(WasmLogMsg(message: message, stackTrace: ''));
    if (message.startsWith('[CB]')) callErrors.add(message);
  }

  // Create jsoup HTML parser for this isolate.
  // JNI requires Jni.setDylibDir / Jni.spawnIfNotExists in each new isolate.
  // JsoupParser() handles this via JreManager.ensureInitialized().
  Jsoup? jsoup;
  try {
    jsoup = Jsoup();
  } on Object catch (e) {
    sendLog('[aidoku] HTML parser unavailable (falling back to stubs): $e');
  }

  final Map<String, Map<String, Function>> imports = buildAidokuHostImports(
    lazyRunner,
    store,
    sourceId: init.sourceId,
    asyncHttp: asyncHttp,
    asyncSleep: asyncSleep,
    onRateLimitSet: (int permits, int periodMs) {
      init.asyncPort.send(WasmRateLimitMsg(permits: permits, periodMs: periodMs));
    },
    onLog: sendLog,
    jsoup: jsoup,
  );

  late final WasmRunner runner;
  try {
    runner = await Wasm3Runner.fromBytes(init.wasmBytes, imports: imports, onLog: sendLog);
  } on Object catch (e) {
    // Handshake already sent cmdPort — can't send error on handshakePort.
    // Stay alive and reply with errors so callers' port.first doesn't hang.
    init.asyncPort.send(
      WasmLogMsg(
        message: '[wasm] failed to create WASM runner: $e',
        stackTrace: '',
      ),
    );
    await for (final Object? cmd in cmdPort) {
      if (cmd is WasmShutdownCmd) break;
      sendWasmErrorReply(cmd!, 'WASM runner failed to initialize: $e');
    }
    jsoup?.dispose();
    store.dispose();
    cmdPort.close();
    return;
  }
  lazyRunner.delegate = runner;

  // Initialize the source.
  runner.call('start', <Object?>[]);

  // Process commands until shutdown.
  final callContext = WasmCallContext(
    runner: runner,
    store: store,
    logPort: init.asyncPort,
    callErrors: callErrors,
  );
  await for (final Object? cmd in cmdPort) {
    if (cmd is WasmShutdownCmd) break;
    if (cmd is! WasmCommand) continue;
    try {
      processWasmCmd(cmd, callContext);
    } on Object catch (e, st) {
      init.asyncPort.send(
        WasmLogMsg(
          message: '[wasm] unhandled error in processWasmCmd: $e',
          stackTrace: st.toString(),
        ),
      );
      // Send an error reply so the caller's port.first doesn't hang forever.
      sendWasmErrorReply(cmd, 'unhandled error in processWasmCmd: $e');
    }
  }

  runner.dispose();
  jsoup?.dispose();
  store.dispose();
  cmdPort.close();
}

// ---------------------------------------------------------------------------
