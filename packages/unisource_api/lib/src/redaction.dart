import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:unisource_api/src/contracts/supervisor_limits.dart' show protocolMaxFrameBytes;

/// Placeholder written in place of every redacted value.
const String redactedPlaceholder = '[REDACTED]';

/// Strips credentials from worker/helper diagnostics before they reach any
/// user-visible log sink (KTD9).
///
/// Removes:
/// - `Cookie`, `Set-Cookie`, `Authorization` and `Proxy-Authorization` values,
///   in header (`Name: value`), assignment (`name=value`) and JSON
///   (`"name": "value"`, `"name": ["value", ...]`, `"name": {...}`) forms;
/// - credential URL components: user-info (`scheme://user:pass@host`) and the
///   values of credential-like query parameters;
/// - every registered session secret, verbatim and URL-encoded.
///
/// Redaction works on complete lines. Use [RedactingLineSink] for byte
/// streams so a secret split across chunks is still caught.
class Redactor {
  Redactor({Iterable<String> secrets = const <String>[]}) {
    secrets.forEach(addSecret);
  }

  final Set<String> _secrets = <String>{};
  List<String>? _orderedSecrets;

  static const List<String> _headerNames = <String>[
    'set-cookie',
    'cookie',
    'proxy-authorization',
    'authorization',
  ];

  static const List<String> _credentialParams = <String>[
    'access_token',
    'refresh_token',
    'id_token',
    'token',
    'auth',
    'password',
    'passwd',
    'pass',
    'secret',
    'api_key',
    'apikey',
    'key',
    'session',
    'sessionid',
    'session_id',
    'sid',
    'signature',
    'sig',
  ];

  static final RegExp _jsonHeaderKey = RegExp(
    '"(?:${_headerNames.join('|')})"\\s*:\\s*',
    caseSensitive: false,
  );

  static final RegExp _headerLinePrefix = RegExp(
    '\\b(?:${_headerNames.join('|')})\\s*[:=]\\s*',
    caseSensitive: false,
  );

  static final RegExp _userInfo = RegExp(r'([a-zA-Z][a-zA-Z0-9+.\-]*://)[^/\s@?#]+@');

  static final RegExp _queryCredential = RegExp(
    '([?&;](?:${_credentialParams.join('|')})=)[^&#\\s"\']*',
    caseSensitive: false,
  );

  /// Registers a session secret (password, token, cookie value) to redact.
  /// Empty strings are ignored.
  void addSecret(String secret) {
    if (secret.isEmpty) return;
    if (_secrets.add(secret)) _orderedSecrets = null;
  }

  List<String> get _sortedSecrets =>
      _orderedSecrets ??= (_secrets.toList()..sort((String a, String b) => b.length.compareTo(a.length)));

  /// Returns [line] with all credentials replaced by [redactedPlaceholder].
  String redact(String line) {
    var out = line;
    // Secrets first, longest first, so a secret containing another is removed whole.
    for (final String secret in _sortedSecrets) {
      out = out.replaceAll(secret, redactedPlaceholder);
      final String encoded = Uri.encodeQueryComponent(secret);
      if (encoded != secret) out = out.replaceAll(encoded, redactedPlaceholder);
      final String encodedFull = Uri.encodeComponent(secret);
      if (encodedFull != secret && encodedFull != encoded) out = out.replaceAll(encodedFull, redactedPlaceholder);
    }
    out = _redactJsonHeaders(out);
    out = _redactHeaderLines(out);
    out = out.replaceAllMapped(_userInfo, (Match m) => '${m[1]}$redactedPlaceholder@');
    out = out.replaceAllMapped(_queryCredential, (Match m) => '${m[1]}$redactedPlaceholder');
    return out;
  }

  static String _redactHeaderLines(String input) {
    final out = StringBuffer();
    var cursor = 0;
    while (cursor < input.length) {
      final Iterator<RegExpMatch> it = _headerLinePrefix.allMatches(input, cursor).iterator;
      if (!it.moveNext()) break;
      final RegExpMatch match = it.current;
      out.write(input.substring(cursor, match.end));
      out.write(redactedPlaceholder);
      if (match.start > 0 && input.codeUnitAt(match.start - 1) == 0x22 /* " */ ) {
        cursor = _scanQuotedHeaderValueEnd(input, match.end);
      } else {
        cursor = _scanLineEnd(input, match.end);
      }
    }
    if (cursor == 0) return input;
    out.write(input.substring(cursor));
    return out.toString();
  }

  /// Returns the index of the next unescaped `"` or line break (`\r`/`\n`) at
  /// or after [start], or `input.length` if unterminated.
  static int _scanQuotedHeaderValueEnd(String input, int start) {
    var i = start;
    while (i < input.length) {
      final int ch = input.codeUnitAt(i);
      if (ch == 0x0A /* \n */ || ch == 0x0D /* \r */ ) return i;
      if (ch == 0x5C /* \ */ ) {
        if (i + 1 < input.length) {
          final int next = input.codeUnitAt(i + 1);
          if (next == 0x0A || next == 0x0D) return i + 1;
          i += 2;
          continue;
        }
        return input.length;
      }
      if (ch == 0x22 /* " */ ) return i;
      i++;
    }
    return input.length;
  }

  /// Returns the index of the next `\r` or `\n` at or after [start], or
  /// `input.length` if none.
  static int _scanLineEnd(String input, int start) {
    var i = start;
    while (i < input.length) {
      final int ch = input.codeUnitAt(i);
      if (ch == 0x0A /* \n */ || ch == 0x0D /* \r */ ) return i;
      i++;
    }
    return input.length;
  }

  static String _redactJsonHeaders(String input) {
    final out = StringBuffer();
    var cursor = 0;
    while (cursor < input.length) {
      final Iterator<RegExpMatch> it = _jsonHeaderKey.allMatches(input, cursor).iterator;
      if (!it.moveNext()) break;
      final RegExpMatch match = it.current;
      out.write(input.substring(cursor, match.end));
      final int valueStart = match.end;
      if (valueStart >= input.length) {
        cursor = valueStart;
        break;
      }
      final int ch = input.codeUnitAt(valueStart);
      if (ch == 0x22 /* " */ ) {
        cursor = _scanJsonString(input, valueStart);
        out.write('"$redactedPlaceholder"');
      } else if (ch == 0x5B /* [ */ ) {
        final int end = _scanJsonComposite(input, valueStart, 0x5B, 0x5D);
        final bool isEmptyArray =
            end > valueStart + 1 &&
            input.codeUnitAt(end - 1) == 0x5D &&
            input.substring(valueStart + 1, end - 1).trim().isEmpty;
        out.write(isEmptyArray ? '[]' : '["$redactedPlaceholder"]');
        cursor = end;
      } else if (ch == 0x7B /* { */ ) {
        cursor = _scanJsonComposite(input, valueStart, 0x7B, 0x7D);
        out.write('"$redactedPlaceholder"');
      } else {
        cursor = valueStart;
      }
    }
    if (cursor == 0) return input;
    out.write(input.substring(cursor));
    return out.toString();
  }

  /// Returns the index immediately after the closing `"` of the JSON string
  /// starting at [start], or `input.length` if unterminated.
  static int _scanJsonString(String input, int start) {
    int i = start + 1;
    while (i < input.length) {
      final int ch = input.codeUnitAt(i);
      if (ch == 0x5C /* \ */ ) {
        i += 2;
        continue;
      }
      if (ch == 0x22 /* " */ ) return i + 1;
      i++;
    }
    return input.length;
  }

  /// Returns the index immediately after the matching [close] delimiter for
  /// the JSON array/object starting with [open] at [start], or `input.length`
  /// if unterminated.
  static int _scanJsonComposite(String input, int start, int open, int close) {
    var depth = 0;
    var i = start;
    while (i < input.length) {
      final int ch = input.codeUnitAt(i);
      if (ch == 0x22 /* " */ ) {
        i = _scanJsonString(input, i);
        continue;
      }
      if (ch == open) {
        depth++;
      } else if (ch == close) {
        depth--;
        if (depth == 0) return i + 1;
      }
      i++;
    }
    return input.length;
  }

  /// Redacts the kept head of a line that was cut at a size cap (the rest
  /// was dropped). A secret straddling the cut would leave its first part
  /// in the head, where no whole-value match can find it, so the head is
  /// first cut back to its last whitespace (a token, user-info or
  /// credential value never spans one) and then any tail that begins a
  /// registered secret (verbatim or URL-encoded) is dropped as well.
  String redactTruncated(String head) {
    var out = head;
    final int space = out.lastIndexOf(RegExp(r'\s'));
    if (space >= 0) out = out.substring(0, space);
    out = redact(out);
    for (final String secret in _secrets) {
      for (final form in <String>{secret, Uri.encodeQueryComponent(secret), Uri.encodeComponent(secret)}) {
        for (int k = form.length - 1; k > 0; k--) {
          if (out.endsWith(form.substring(0, k))) {
            out = out.substring(0, out.length - k);
            break;
          }
        }
      }
    }
    return out.trimRight();
  }
}

/// Marker appended to a diagnostic line cut at [RedactingLineSink.maxLineBytes].
const String truncatedLineMarker = ' [line truncated]';

/// Splits a byte stream (for example a worker's stderr) into complete UTF-8
/// lines, redacts each, and forwards it to the sink callback.
///
/// A trailing partial line is held until its newline arrives or [close] is
/// called, so a secret split across chunks is redacted as one line.
///
/// A line is held up to [maxLineBytes]. Beyond that its head is emitted
/// once, redacted with [Redactor.redactTruncated] and marked with
/// [truncatedLineMarker], and the rest of the line is dropped until its
/// newline, so a peer that never writes a newline cannot grow the buffer
/// without bound. The default is the worker protocol's frame cap
/// ([protocolMaxFrameBytes], KTD4): the same peer may send nothing larger as
/// one protocol record, so no legitimate diagnostic line exceeds it.
class RedactingLineSink {
  RedactingLineSink(this._redactor, this._sink, {this.maxLineBytes = protocolMaxFrameBytes})
    : assert(maxLineBytes > 0, 'maxLineBytes must be positive');

  final Redactor _redactor;
  final void Function(String line) _sink;
  final BytesBuilder _pending = BytesBuilder();

  /// Largest line held before it is cut.
  final int maxLineBytes;

  /// Whether the current line was cut and its rest is being dropped.
  bool _dropping = false;

  /// Adds raw bytes.
  void add(List<int> bytes) {
    var start = 0;
    for (var i = 0; i < bytes.length; i++) {
      if (bytes[i] == 0x0A) {
        _append(bytes, start, i);
        if (_dropping) {
          _dropping = false;
        } else {
          _emit();
        }
        start = i + 1;
      }
    }
    if (start < bytes.length) _append(bytes, start, bytes.length);
  }

  void _append(List<int> bytes, int start, int end) {
    if (_dropping) return;
    final int room = maxLineBytes - _pending.length;
    if (end - start <= room) {
      _pending.add(bytes.sublist(start, end));
      return;
    }
    _pending.add(bytes.sublist(start, start + room));
    String head = utf8.decode(_pending.takeBytes(), allowMalformed: true);
    _dropping = true;
    // A multi-byte character cut at the cap decodes as U+FFFD; drop it.
    if (head.endsWith('\uFFFD')) head = head.substring(0, head.length - 1);
    _sink('${_redactor.redactTruncated(head)}$truncatedLineMarker');
  }

  /// Flushes any trailing partial line.
  void close() {
    if (_pending.isNotEmpty) _emit();
    _dropping = false;
  }

  /// Consumes [stream] until done, returning when the last line is flushed.
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.forEach(add);
    close();
  }

  void _emit() {
    String line = utf8.decode(_pending.takeBytes(), allowMalformed: true);
    if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
    _sink(_redactor.redact(line));
  }
}
