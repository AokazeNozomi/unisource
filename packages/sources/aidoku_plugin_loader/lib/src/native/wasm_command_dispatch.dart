import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:aidoku_plugin_loader/src/aidoku/_aidoku_decode.dart';
import 'package:aidoku_plugin_loader/src/aidoku/libs/host_store.dart';
import 'package:aidoku_plugin_loader/src/native/wasm_isolate_messages.dart';
import 'package:aidoku_plugin_loader/src/wasm/wasm_runner.dart';

/// Shared execution context for invoking Aidoku WASM exports with automatic
/// [HostStore] RID registration/cleanup, error logging, and result buffer
/// decoding.
final class WasmCallContext {
  const WasmCallContext({
    required this.runner,
    required this.store,
    required this.logPort,
    required this.callErrors,
  });

  final WasmRunner runner;
  final HostStore store;
  final SendPort logPort;
  final List<String> callErrors;

  /// Invokes [funcName], registering [byteArgs] as [HostStore] RIDs and
  /// freeing them afterwards, and returns the decoded result buffer when the
  /// export returns a positive pointer.
  Uint8List? callForBytes(
    String funcName, {
    List<Uint8List> byteArgs = const <Uint8List>[],
    List<Object?> Function(List<int> rids)? buildArgs,
    String? logLabel,
  }) {
    final rids = <int>[for (final Uint8List b in byteArgs) store.addBytes(b)];
    try {
      final List<Object?> args = buildArgs != null ? buildArgs(rids) : List<Object?>.of(rids);
      final int ptr = (runner.call(funcName, args) as num).toInt();
      if (ptr > 0) return readResult(ptr);
      return null;
    } on Object catch (e, st) {
      logPort.send(WasmLogMsg(message: '${logLabel ?? funcName}: $e', stackTrace: st.toString()));
      return null;
    } finally {
      for (final rid in rids) {
        store.remove(rid);
      }
    }
  }

  /// Invokes [funcName] while capturing `[CB]` warnings into the returned
  /// `(bytes, error, warnings)` tuple.
  (Uint8List?, String?, List<String>) callWithWarnings(
    String funcName, {
    List<Uint8List> byteArgs = const <Uint8List>[],
    List<Object?> Function(List<int> rids)? buildArgs,
  }) {
    Uint8List? result;
    String? error;
    callErrors.clear();
    final rids = <int>[for (final Uint8List b in byteArgs) store.addBytes(b)];
    try {
      final List<Object?> args = buildArgs != null ? buildArgs(rids) : List<Object?>.of(rids);
      final int ptr = (runner.call(funcName, args) as num).toInt();
      if (ptr > 0) result = readResult(ptr);
    } on Object catch (e, st) {
      error = '$funcName: $e';
      logPort.send(WasmLogMsg(message: error, stackTrace: st.toString()));
    } finally {
      for (final rid in rids) {
        store.remove(rid);
      }
    }
    final warnings = List<String>.of(callErrors);
    callErrors.clear();
    return (result, error, warnings);
  }

  /// Invokes a boolean-status WASM export where `>= 0` indicates success.
  bool callForBool(String funcName, {required List<Uint8List> byteArgs}) {
    final rids = <int>[for (final Uint8List b in byteArgs) store.addBytes(b)];
    try {
      final int result = (runner.call(funcName, List<Object?>.of(rids)) as num).toInt();
      return result >= 0;
    } on Object catch (e, st) {
      logPort.send(WasmLogMsg(message: '$funcName: $e', stackTrace: st.toString()));
      return false;
    } finally {
      for (final rid in rids) {
        store.remove(rid);
      }
    }
  }

  /// Invokes a void WASM export.
  void callVoid(String funcName, {required List<Uint8List> byteArgs}) {
    final rids = <int>[for (final Uint8List b in byteArgs) store.addBytes(b)];
    try {
      runner.call(funcName, List<Object?>.of(rids));
    } on Object catch (e, st) {
      logPort.send(WasmLogMsg(message: '$funcName: $e', stackTrace: st.toString()));
    } finally {
      for (final rid in rids) {
        store.remove(rid);
      }
    }
  }

  /// Reads a length-prefixed result buffer written by Rust `__handle_result`
  /// and frees it.
  ///
  /// Layout:
  ///   bytes[0..4] = (8 + payload_len) as i32 LE (total buffer size, signed)
  ///   bytes[4..8] = capacity as i32 LE
  ///   bytes[8..]  = postcard payload
  ///
  /// `AidokuError::Message` returns a positive ptr where `bytes[0..4] = -1`.
  Uint8List readResult(int ptr) {
    final Uint8List lenBytes = runner.readMemory(ptr, 4);
    final int totalLen = ByteData.sublistView(lenBytes).getInt32(0, Endian.little);
    if (totalLen < 0) {
      var message = 'AidokuError from WASM result buffer';
      try {
        final Uint8List msgLenBytes = runner.readMemory(ptr + 8, 4);
        final int msgBufLen = ByteData.sublistView(msgLenBytes).getInt32(0, Endian.little);
        if (msgBufLen > 12) {
          final Uint8List msgBytes = runner.readMemory(ptr + 12, msgBufLen - 12);
          message = 'AidokuError: ${utf8.decode(msgBytes, allowMalformed: true)}';
        }
      } on Exception catch (e) {
        logPort.send(WasmLogMsg(message: '[aidoku] failed to extract error message: $e', stackTrace: ''));
      }
      freeResult(ptr, afterError: true);
      throw FormatException(message);
    }
    if (totalLen < 8) {
      freeResult(ptr, afterError: true);
      throw FormatException('Invalid WASM result buffer length: $totalLen');
    }
    final int payloadLen = totalLen - 8;
    final Uint8List data = runner.readMemory(ptr + 8, payloadLen);
    freeResult(ptr);
    return data;
  }

  void freeResult(int ptr, {bool afterError = false}) {
    try {
      runner.call('free_result', <Object?>[ptr]);
    } on Exception catch (e) {
      final suffix = afterError ? ' after error result' : '';
      logPort.send(WasmLogMsg(message: '[aidoku] free_result failed$suffix: $e', stackTrace: ''));
    }
  }
}

/// Dispatches a typed [WasmCommand] against [ctx] and sends the reply on the
/// command's reply port.
void processWasmCmd(WasmCommand cmd, WasmCallContext ctx) {
  switch (cmd) {
    case WasmShutdownCmd():
      return;
    case WasmSearchCmd():
      cmd.replyPort.send(
        ctx.callWithWarnings(
          'get_search_manga_list',
          byteArgs: <Uint8List>[cmd.queryBytes, cmd.filtersBytes],
          buildArgs: (List<int> rids) => <Object?>[rids[0], cmd.page, rids[1]],
        ),
      );
    case WasmMangaDetailsCmd():
      // v2 ABI: get_manga_update(manga_descriptor_rid, needs_details, needs_chapters)
      cmd.replyPort.send(
        ctx.callWithWarnings(
          'get_manga_update',
          byteArgs: <Uint8List>[encodeMangaKey(utf8.decode(cmd.keyBytes))],
          buildArgs: (List<int> rids) => <Object?>[rids[0], 1, if (cmd.includeChapters) 1 else 0],
        ),
      );
    case WasmPageListCmd():
      // ABI: get_page_list(manga_descriptor_rid, chapter_descriptor_rid)
      cmd.replyPort.send(
        ctx.callForBytes(
          'get_page_list',
          byteArgs: <Uint8List>[cmd.mangaBytes, cmd.chapterBytes],
        ),
      );
    case WasmMangaListCmd():
      Uint8List? result;
      if (cmd.listingBytes != null) {
        result = ctx.callForBytes(
          'get_manga_list',
          byteArgs: <Uint8List>[cmd.listingBytes!],
          buildArgs: (List<int> rids) => <Object?>[rids[0], cmd.page],
        );
      }
      result ??= ctx.callForBytes(
        'get_search_manga_list',
        byteArgs: <Uint8List>[
          Uint8List(0),
          Uint8List.fromList(<int>[0]),
        ],
        buildArgs: (List<int> rids) => <Object?>[rids[0], cmd.page, rids[1]],
        logLabel: 'get_search_manga_list (fallback)',
      );
      cmd.replyPort.send(result);
    case WasmRawGetCmd():
      cmd.replyPort.send(ctx.callForBytes(cmd.funcName));
    case WasmAlternateCoversCmd():
      cmd.replyPort.send(ctx.callForBytes('get_alternate_covers', byteArgs: <Uint8List>[cmd.mangaBytes]));
    case WasmImageRequestCmd():
      cmd.replyPort.send(
        ctx.callForBytes('get_image_request', byteArgs: <Uint8List>[cmd.urlBytes, cmd.contextBytes]),
      );
    case WasmBaseUrlCmd():
      cmd.replyPort.send(ctx.callForBytes('get_base_url'));
    case WasmPageDescriptionCmd():
      cmd.replyPort.send(ctx.callForBytes('get_page_description', byteArgs: <Uint8List>[cmd.pageBytes]));
    case WasmProcessPageImageCmd():
      cmd.replyPort.send(
        ctx.callForBytes('process_page_image', byteArgs: <Uint8List>[cmd.imageBytes, cmd.contextBytes]),
      );
    case WasmNotificationCmd():
      ctx.callVoid('handle_notification', byteArgs: <Uint8List>[cmd.notifBytes]);
      cmd.replyPort.send(null);
    case WasmDeepLinkCmd():
      cmd.replyPort.send(ctx.callForBytes('handle_deep_link', byteArgs: <Uint8List>[cmd.urlBytes]));
    case WasmBasicLoginCmd():
      cmd.replyPort.send(
        ctx.callForBool(
          'handle_basic_login',
          byteArgs: <Uint8List>[cmd.keyBytes, cmd.usernameBytes, cmd.passwordBytes],
        ),
      );
    case WasmWebLoginCmd():
      cmd.replyPort.send(
        ctx.callForBool(
          'handle_web_login',
          byteArgs: <Uint8List>[cmd.keyBytes, cmd.cookiesBytes],
        ),
      );
    case WasmMangaMigrationCmd():
      cmd.replyPort.send(
        ctx.callForBytes(
          'handle_key_migration',
          byteArgs: <Uint8List>[cmd.keyBytes],
          buildArgs: (List<int> rids) => <Object?>[rids[0], -1],
          logLabel: 'handle_key_migration (manga)',
        ),
      );
    case WasmChapterMigrationCmd():
      cmd.replyPort.send(
        ctx.callForBytes(
          'handle_key_migration',
          byteArgs: <Uint8List>[cmd.mangaKeyBytes, cmd.chapterKeyBytes],
          logLabel: 'handle_key_migration (chapter)',
        ),
      );
  }
}

/// Best-effort error reply so the caller's `port.first` doesn't hang forever
/// when an error escapes [processWasmCmd].
void sendWasmErrorReply(Object cmd, String error) {
  switch (cmd) {
    case WasmSearchCmd(:final replyPort):
    case WasmMangaDetailsCmd(:final replyPort):
      replyPort.send((null, error, const <String>[]));
    case WasmReplyCommand(:final replyPort):
      replyPort.send(null);
    case _:
      return;
  }
}
