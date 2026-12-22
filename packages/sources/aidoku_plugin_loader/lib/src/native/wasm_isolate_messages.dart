import 'dart:isolate';
import 'dart:typed_data';

// ---------------------------------------------------------------------------
// Init data (sent to the isolate at spawn time)
// ---------------------------------------------------------------------------

/// Initialization data for the background WASM isolate.
/// All fields are primitive-only — safe to send across isolate boundaries.
class WasmIsolateInit {
  const WasmIsolateInit({
    required this.handshakePort,
    required this.asyncPort,
    required this.wasmBytes,
    required this.semaphoreAddress,
    required this.resultSlotAddress,
    required this.statusSlotAddress,
    required this.bufferPtrSlotAddress,
    required this.bufferLenSlotAddress,
    required this.headersPtrSlotAddress,
    required this.headersLenSlotAddress,
    required this.sourceId,
    this.initialDefaults = const <String, Object>{},
  });

  /// The isolate sends its own command [SendPort] back on this port.
  final SendPort handshakePort;

  /// Main isolate's port for receiving async HTTP / sleep requests.
  final SendPort asyncPort;

  final Uint8List wasmBytes;

  // Native memory addresses for semaphore and shared response slots.
  final int semaphoreAddress;
  final int resultSlotAddress;
  final int statusSlotAddress;
  final int bufferPtrSlotAddress;
  final int bufferLenSlotAddress;
  final int headersPtrSlotAddress;
  final int headersLenSlotAddress;

  /// Source ID — prepended to all defaults keys in the host imports.
  final String sourceId;

  /// Pre-seeded defaults from settings.json (Uint8List values only).
  final Map<String, Object> initialDefaults;
}

// ---------------------------------------------------------------------------
// Commands from main isolate --> WASM isolate
// ---------------------------------------------------------------------------

sealed class WasmCommand {
  const WasmCommand();
}

sealed class WasmReplyCommand extends WasmCommand {
  const WasmReplyCommand({required this.replyPort});

  final SendPort replyPort;
}

final class WasmSearchCmd extends WasmReplyCommand {
  const WasmSearchCmd({
    required this.queryBytes,
    required this.page,
    required this.filtersBytes,
    required super.replyPort,
  });
  final Uint8List queryBytes;
  final int page;
  final Uint8List filtersBytes; // replies with (Uint8List? (postcard), String? (error), List<String> (warnings))
}

final class WasmMangaDetailsCmd extends WasmReplyCommand {
  const WasmMangaDetailsCmd({
    required this.keyBytes,
    required super.replyPort,
    this.includeChapters = false,
  });
  final Uint8List keyBytes;
  final bool includeChapters;
}

final class WasmPageListCmd extends WasmReplyCommand {
  const WasmPageListCmd({
    required this.mangaBytes,
    required this.chapterBytes,
    required super.replyPort,
  });
  final Uint8List mangaBytes; // pre-encoded postcard Manga bytes
  final Uint8List chapterBytes; // pre-encoded postcard Chapter bytes
}

final class WasmMangaListCmd extends WasmReplyCommand {
  const WasmMangaListCmd({
    required this.listingBytes,
    required this.page,
    required super.replyPort,
  });
  final Uint8List? listingBytes; // pre-encoded postcard Listing bytes, or null for fallback search
  final int page;
}

final class WasmRawGetCmd extends WasmReplyCommand {
  const WasmRawGetCmd({required this.funcName, required super.replyPort});
  final String funcName; // e.g. 'get_filters'
}

final class WasmShutdownCmd extends WasmCommand {
  const WasmShutdownCmd();
}

// New optional-export commands --------------------------------------------

final class WasmAlternateCoversCmd extends WasmReplyCommand {
  const WasmAlternateCoversCmd({required this.mangaBytes, required super.replyPort});
  final Uint8List mangaBytes;
}

final class WasmImageRequestCmd extends WasmReplyCommand {
  const WasmImageRequestCmd({
    required this.urlBytes,
    required this.contextBytes,
    required super.replyPort,
  });
  final Uint8List urlBytes; // raw UTF-8 URL
  final Uint8List contextBytes; // postcard Option<HashMap<String,String>>
}

final class WasmBaseUrlCmd extends WasmReplyCommand {
  const WasmBaseUrlCmd({required super.replyPort});
}

final class WasmPageDescriptionCmd extends WasmReplyCommand {
  const WasmPageDescriptionCmd({required this.pageBytes, required super.replyPort});
  final Uint8List pageBytes; // postcard Page
}

final class WasmProcessPageImageCmd extends WasmReplyCommand {
  const WasmProcessPageImageCmd({
    required this.imageBytes,
    required this.contextBytes,
    required super.replyPort,
  });
  final Uint8List imageBytes; // postcard Vec<u8>
  final Uint8List contextBytes; // postcard Option<HashMap<String,String>>
}

final class WasmNotificationCmd extends WasmReplyCommand {
  const WasmNotificationCmd({required this.notifBytes, required super.replyPort});
  final Uint8List notifBytes; // raw UTF-8
}

final class WasmDeepLinkCmd extends WasmReplyCommand {
  const WasmDeepLinkCmd({required this.urlBytes, required super.replyPort});
  final Uint8List urlBytes; // raw UTF-8
}

final class WasmBasicLoginCmd extends WasmReplyCommand {
  const WasmBasicLoginCmd({
    required this.keyBytes,
    required this.usernameBytes,
    required this.passwordBytes,
    required super.replyPort,
  });
  final Uint8List keyBytes; // raw UTF-8
  final Uint8List usernameBytes; // raw UTF-8
  final Uint8List passwordBytes; // raw UTF-8
}

final class WasmWebLoginCmd extends WasmReplyCommand {
  const WasmWebLoginCmd({
    required this.keyBytes,
    required this.cookiesBytes,
    required super.replyPort,
  });
  final Uint8List keyBytes; // raw UTF-8
  final Uint8List cookiesBytes; // postcard HashMap<String,String>
}

final class WasmMangaMigrationCmd extends WasmReplyCommand {
  const WasmMangaMigrationCmd({required this.keyBytes, required super.replyPort});
  final Uint8List keyBytes; // raw UTF-8 manga key
}

final class WasmChapterMigrationCmd extends WasmReplyCommand {
  const WasmChapterMigrationCmd({
    required this.mangaKeyBytes,
    required this.chapterKeyBytes,
    required super.replyPort,
  });
  final Uint8List mangaKeyBytes; // raw UTF-8
  final Uint8List chapterKeyBytes; // raw UTF-8
}

// ---------------------------------------------------------------------------
// Async messages from WASM isolate --> main isolate
// ---------------------------------------------------------------------------

class WasmHttpMsg {
  const WasmHttpMsg({
    required this.url,
    required this.method,
    required this.headers,
    required this.timeout,
    required this.semaphoreAddress,
    required this.resultSlotAddress,
    required this.statusSlotAddress,
    required this.bufferPtrSlotAddress,
    required this.bufferLenSlotAddress,
    required this.headersPtrSlotAddress,
    required this.headersLenSlotAddress,
    this.body,
  });

  final String url;
  final int method;
  final Map<String, String> headers;
  final List<int>? body;
  final double timeout;
  final int semaphoreAddress;
  final int resultSlotAddress;
  final int statusSlotAddress;
  final int bufferPtrSlotAddress;
  final int bufferLenSlotAddress;
  final int headersPtrSlotAddress;
  final int headersLenSlotAddress;
}

class WasmSleepMsg {
  const WasmSleepMsg({
    required this.seconds,
    required this.semaphoreAddress,
  });
  final int seconds;
  final int semaphoreAddress;
}

/// An error or warning logged by the WASM isolate, sent to the main isolate
/// for printing. Using the existing asyncPort avoids an extra port.
class WasmLogMsg {
  const WasmLogMsg({required this.message, required this.stackTrace});
  final String message;
  final String stackTrace;
}

/// Rate limit configuration from `net::set_rate_limit`, forwarded to the main
/// isolate for enforcement before HTTP requests.
class WasmRateLimitMsg {
  const WasmRateLimitMsg({required this.permits, required this.periodMs});
  final int permits;
  final int periodMs;
}

/// A partial result pushed by `env::_send_partial_result` inside the WASM
/// isolate — forwarded to the main isolate for streaming to callers.
class WasmPartialResultMsg {
  const WasmPartialResultMsg(this.data);
  final Uint8List data;
}

// ---------------------------------------------------------------------------
// Isolate entry point
// ---------------------------------------------------------------------------

/// Long-running background isolate that executes WASM.
///
/// The isolate owns the [WasmRunner] + [HostStore]. It processes commands
/// sent from the main isolate. When a WASM host import needs async work
/// (HTTP, sleep), it sends a [WasmHttpMsg] / [WasmSleepMsg] to the main
/// isolate's async port and then blocks the current thread via the
/// POSIX/Win32 semaphore. The main isolate handles the async work, writes
/// results to shared native memory, and signals the semaphore to wake this
/// isolate's thread.
