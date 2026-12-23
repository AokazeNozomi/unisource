import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:test/scaffolding.dart';
import 'package:unisource_api/unisource_api.dart';

void main() {
  group('Redactor', () {
    final redactor = Redactor(secrets: <String>['s3cr3t value', 'p@ss/word']);

    test('strips cookie and authorization headers in every form', () {
      for (final (String input, String leaked) in <(String, String)>[
        ('Cookie: sid=abc; theme=dark', 'abc'),
        ('set-cookie: id=xyz; Path=/; HttpOnly', 'xyz'),
        ('Authorization: Basic dXNlcjpwYXNz', 'dXNlcjpwYXNz'),
        ('proxy-authorization=Bearer qqq', 'qqq'),
        ('headers={"Cookie":"cf=123","Accept":"*/*"}', 'cf=123'),
        (r'{"authorization": "Bearer tkn\"x"}', 'tkn'),
      ]) {
        final String out = redactor.redact(input);
        check(because: input, out).not((Subject<String> it) => it.contains(leaked));
        check(out).contains(redactedPlaceholder);
      }
      check(redactor.redact('{"Cookie":"cf=123","Accept":"*/*"}')).contains('"Accept":"*/*"');
    });

    test('strips credential URL components but keeps the rest of the URL', () {
      final String out = redactor.redact('GET https://bob:hunter2@api.example.org/v1?page=2&access_token=t0k&q=x');
      check(out).not((Subject<String> it) => it.contains('bob'));
      check(out).not((Subject<String> it) => it.contains('hunter2'));
      check(out).not((Subject<String> it) => it.contains('t0k'));
      check(out).contains('api.example.org/v1?page=2');
      check(out).contains('q=x');
    });

    test('strips registered secrets verbatim and URL-encoded', () {
      final String out = redactor.redact('login s3cr3t value / s3cr3t+value / p%40ss%2Fword / p@ss/word');
      check(out).not((Subject<String> it) => it.contains('s3cr3t'));
      check(out).not((Subject<String> it) => it.contains('p@ss'));
      check(out).not((Subject<String> it) => it.contains('p%40ss'));
    });

    test('leaves ordinary log lines untouched', () {
      const line = 'Loaded 3 sources from eu.kanade.tachiyomi.extension.en.example in 412 ms';
      check(redactor.redact(line)).equals(line);
    });

    test('strips JSON array-valued credential headers while preserving non-sensitive keys', () {
      for (final (String input, List<String> leaked, List<String> kept) in <(String, List<String>, List<String>)>[
        (
          '{"set-cookie": ["session=SECRET"]}',
          <String>['session=SECRET', 'SECRET'],
          <String>['"set-cookie": ["$redactedPlaceholder"]'],
        ),
        (
          '{"Set-Cookie": ["session=SECRET", "token=ABC"], "content-type": "application/json"}',
          <String>['session=SECRET', 'token=ABC'],
          <String>['"content-type": "application/json"', '["$redactedPlaceholder"]'],
        ),
        (
          '{"cookie": ["a=1", "b=2"], "accept": "*/*"}',
          <String>['a=1', 'b=2'],
          <String>['"accept": "*/*"'],
        ),
        (
          r'{"authorization": ["Bearer \"tok]en\"", "Basic abc\\"], "x-request-id": "req-42"}',
          <String>['Bearer', 'tok]en', 'abc'],
          <String>['"x-request-id": "req-42"'],
        ),
        (
          '{\n  "proxy-authorization": [\n    "Basic secret1",\n    "Bearer secret2"\n  ],\n  "host": "example.org"\n}',
          <String>['secret1', 'secret2'],
          <String>['"host": "example.org"'],
        ),
        (
          '{"accept": "*/*", "set-cookie": ["sid=S1"], "authorization": "Bearer T1", "cookie": ["c=C1"], "ok": true}',
          <String>['S1', 'T1', 'C1'],
          <String>['"accept": "*/*"', '"ok": true'],
        ),
        (
          '{"set-cookie": ["session=TRUNCATED_SECRET',
          <String>['TRUNCATED_SECRET'],
          <String>['["$redactedPlaceholder"]'],
        ),
      ]) {
        final String out = redactor.redact(input);
        for (final secret in leaked) {
          check(because: '$input -> $out must not leak $secret', out).not((Subject<String> s) => s.contains(secret));
        }
        for (final fragment in kept) {
          check(because: '$input -> $out must keep $fragment', out).contains(fragment);
        }
      }
      check(redactor.redact('{"set-cookie": [], "accept": "*/*"}')).equals('{"set-cookie": [], "accept": "*/*"}');
    });

    test('strips quoted raw credential headers while preserving surrounding framing', () {
      final plain = Redactor();
      check(plain.redact('{"error": "Authorization: Bearer SECRET"}'))
          .equals('{"error": "Authorization: $redactedPlaceholder"}');
      check(plain.redact('headers=["Cookie: sid=SECRET", "ok"]'))
          .equals('headers=["Cookie: $redactedPlaceholder", "ok"]');
      check(plain.redact('headers=["Cookie: sid=SECRET1", "Authorization: Bearer SECRET2", "ok"]'))
          .equals('headers=["Cookie: $redactedPlaceholder", "Authorization: $redactedPlaceholder", "ok"]');
      check(plain.redact('msg="Set-Cookie: a=SECRET"')).equals('msg="Set-Cookie: $redactedPlaceholder"');
      check(plain.redact('"cookie=SECRET"')).equals('"cookie=$redactedPlaceholder"');
      check(plain.redact(r'{"error": "Authorization: Bearer \"SECRET\" tail", "ok": true}'))
          .equals('{"error": "Authorization: $redactedPlaceholder", "ok": true}');
      check(plain.redact('{"error": "Authorization: Bearer SECRET'))
          .equals('{"error": "Authorization: $redactedPlaceholder');
      check(plain.redact('{"Cookie": "$redactedPlaceholder", "Accept": "*/*"}'))
          .equals('{"Cookie": "$redactedPlaceholder", "Accept": "*/*"}');
      check(plain.redact('{"Cookie": "sid=S1", "error": "Authorization: Bearer S2"}'))
          .equals('{"Cookie": "$redactedPlaceholder", "error": "Authorization: $redactedPlaceholder"}');
    });
  });

  group('RedactingLineSink', () {
    test('redacts a secret split across chunks', () {
      final lines = <String>[];
      final sink = RedactingLineSink(Redactor(secrets: <String>['topsecret']), lines.add);
      final List<int> bytes = utf8.encode('pass=topsecret done\nnext line\r\ntail');
      for (var i = 0; i < bytes.length; i += 4) {
        sink.add(bytes.sublist(i, i + 4 > bytes.length ? bytes.length : i + 4));
      }
      sink.close();
      check(lines).deepEquals(<String>['pass=$redactedPlaceholder done', 'next line', 'tail']);
    });

    test('caps a line without a newline and never emits part of a straddling secret (L2)', () {
      final lines = <String>[];
      final sink = RedactingLineSink(
        Redactor(secrets: <String>['correct horse battery', 'tok_ABCDEFGH']),
        lines.add,
        maxLineBytes: 32,
      );
      // The cap (32 bytes) falls inside the first secret, and inside the
      // second on the next line: neither half may be emitted.
      sink.add(utf8.encode('${'a' * 20} correct horse battery and more and more'));
      sink.add(utf8.encode(' still the same line\n'));
      sink.add(utf8.encode('${'b' * 26}tok_ABCDEFGH tail\nshort\n'));
      sink.close();
      check(lines).deepEquals(<String>[
        '${'a' * 20}$truncatedLineMarker',
        '${'b' * 26}$truncatedLineMarker',
        'short',
      ]);
      for (final line in lines) {
        for (final part in <String>['correct', 'horse', 'tok_']) {
          check(line).not((Subject<String> it) => it.contains(part));
        }
      }
    });

    test('a line of exactly the cap is kept whole', () {
      final lines = <String>[];
      RedactingLineSink(Redactor(), lines.add, maxLineBytes: 4)
        ..add(utf8.encode('abcd\nabcde\n'))
        ..close();
      check(lines).deepEquals(<String>['abcd', 'abcd$truncatedLineMarker']);
    });

    test('redacts raw header even when a later JSON header is redacted on the same line', () {
      final redactor = Redactor();
      final String out = redactor.redact('set-cookie: session=SUPERSECRET; {"authorization": "tok123"}');
      check(out).not((Subject<String> s) => s.contains('SUPERSECRET'));
      check(out).not((Subject<String> s) => s.contains('tok123'));
      check(out).contains(redactedPlaceholder);
    });
  });
}
