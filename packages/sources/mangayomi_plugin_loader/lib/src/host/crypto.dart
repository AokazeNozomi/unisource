import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:convert/convert.dart' show hex;
import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

/// Mangayomi cryptographic host functions shared by JS and Dart extensions:
/// `cryptoHandler`, `encryptAESCryptoJS`, `decryptAESCryptoJS`,
/// `decryptAESGCM`, and `deobfuscateJsPassword`.
abstract final class MangayomiCrypto {
  static final Random _random = Random.secure();

  /// AES-CBC with PKCS7 padding using UTF-8 [secretKeyString] and UTF-8 [iv].
  static String cryptoHandler(String text, String iv, String secretKeyString, bool encrypt) {
    try {
      final keyBytes = Uint8List.fromList(utf8.encode(secretKeyString));
      final ivBytes = Uint8List.fromList(utf8.encode(iv));
      if (encrypt) {
        final Uint8List encrypted = _aesCbc(Uint8List.fromList(utf8.encode(text)), keyBytes, ivBytes, forEncrypt: true);
        return base64.encode(encrypted);
      }
      final Uint8List decrypted = _aesCbc(base64.decode(text), keyBytes, ivBytes, forEncrypt: false);
      return utf8.decode(decrypted);
    } on Object {
      return text;
    }
  }

  /// CryptoJS-compatible OpenSSL `Salted__` AES-256-CBC encryption using MD5
  /// `EVP_BytesToKey`.
  static String encryptAESCryptoJS(String plainText, String passphrase) {
    try {
      final salt = Uint8List(8);
      for (var i = 0; i < 8; i++) {
        salt[i] = _random.nextInt(256);
      }
      final (Uint8List key, Uint8List iv) = _deriveKeyAndIv(passphrase, salt);
      final Uint8List encrypted = _aesCbc(Uint8List.fromList(utf8.encode(plainText)), key, iv, forEncrypt: true);
      final out = Uint8List(16 + encrypted.length)
        ..setRange(0, 8, utf8.encode('Salted__'))
        ..setRange(8, 16, salt)
        ..setRange(16, 16 + encrypted.length, encrypted);
      return base64.encode(out);
    } on Object {
      return plainText;
    }
  }

  /// CryptoJS-compatible OpenSSL `Salted__` AES-256-CBC decryption using MD5
  /// `EVP_BytesToKey`.
  static String decryptAESCryptoJS(String encrypted, String passphrase) {
    try {
      final Uint8List raw = base64.decode(encrypted);
      if (raw.length < 16 || utf8.decode(raw.sublist(0, 8), allowMalformed: true) != 'Salted__') {
        return encrypted;
      }
      final Uint8List salt = raw.sublist(8, 16);
      final Uint8List ciphertext = raw.sublist(16);
      final (Uint8List key, Uint8List iv) = _deriveKeyAndIv(passphrase, salt);
      final Uint8List decrypted = _aesCbc(ciphertext, key, iv, forEncrypt: false);
      return utf8.decode(decrypted);
    } on Object {
      return encrypted;
    }
  }

  /// AES-GCM decryption matching Mangayomi's `MBridge.decryptAESGCM`.
  ///
  /// [encrypted] is base64-encoded ciphertext (with or without appended tag);
  /// [keyHex], [ivHex], and optional [tagHex] are hex strings.
  static String decryptAESGCM(String encrypted, String keyHex, String ivHex, [String tagHex = '']) {
    try {
      final key = Uint8List.fromList(hex.decode(keyHex));
      final iv = Uint8List.fromList(hex.decode(ivHex));
      final Uint8List cipher = base64.decode(encrypted);
      final tag = tagHex.isEmpty ? Uint8List(0) : Uint8List.fromList(hex.decode(tagHex));
      final input = Uint8List(cipher.length + tag.length)
        ..setRange(0, cipher.length, cipher)
        ..setRange(cipher.length, cipher.length + tag.length, tag);
      final gcm = GCMBlockCipher(AESEngine())
        ..init(false, AEADParameters<KeyParameter>(KeyParameter(key), 128, iv, Uint8List(0)));
      final Uint8List plain = gcm.process(input);
      return utf8.decode(plain);
    } on Object {
      return encrypted;
    }
  }

  /// Mangayomi's `deobfuscateJsPassword` helper (decodes JS hex/octal/unicode
  /// escape sequences and simple `String.fromCharCode` payloads used by anime
  /// and manga embed scripts).
  static String deobfuscateJsPassword(String input) {
    if (input.isEmpty) return '';
    try {
      var out = input;
      // Decode \xHH escapes.
      out = out.replaceAllMapped(
        RegExp(r'\\x([0-9a-fA-F]{2})'),
        (Match m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)),
      );
      // Decode \uHHHH escapes.
      out = out.replaceAllMapped(
        RegExp(r'\\u([0-9a-fA-F]{4})'),
        (Match m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)),
      );
      // Decode octal \NNN escapes.
      out = out.replaceAllMapped(
        RegExp(r'\\([0-7]{1,3})'),
        (Match m) => String.fromCharCode(int.parse(m.group(1)!, radix: 8)),
      );
      return out;
    } on Object {
      return input;
    }
  }

  static (Uint8List, Uint8List) _deriveKeyAndIv(String passphrase, Uint8List salt) {
    final List<int> password = utf8.encode(passphrase);
    final derived = <int>[];
    var block = const <int>[];
    while (derived.length < 48) {
      final input = <int>[...block, ...password, ...salt];
      block = crypto.md5.convert(input).bytes;
      derived.addAll(block);
    }
    return (Uint8List.fromList(derived.sublist(0, 32)), Uint8List.fromList(derived.sublist(32, 48)));
  }

  static Uint8List _aesCbc(Uint8List data, Uint8List key, Uint8List iv, {required bool forEncrypt}) {
    final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
      ..init(
        forEncrypt,
        PaddedBlockCipherParameters<ParametersWithIV<KeyParameter>, CipherParameters?>(
          ParametersWithIV<KeyParameter>(KeyParameter(key), iv),
          null,
        ),
      );
    return cipher.process(data);
  }
}
