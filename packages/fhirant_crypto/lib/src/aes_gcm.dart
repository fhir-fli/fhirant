import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:fhirant_crypto/src/bindings.dart';
import 'package:fhirant_crypto/src/native_bytes.dart';

/// The length of an AES-256-GCM tag here, in bytes (128 bits).
const int aesGcmTagLength = 16;

/// AES-256-GCM encryption (NIST SP 800-38D), by ring in
/// `rust/src/aead.rs`: a 32-byte [key], a 12-byte [nonce], [aad]
/// authenticated but not encrypted. Returns the ciphertext followed by the
/// 16-byte tag.
///
/// A nonce must never be used twice under one key; choosing it is the
/// caller's part.
Uint8List aes256GcmSeal({
  required List<int> key,
  required List<int> nonce,
  required List<int> plaintext,
  List<int> aad = const [],
}) {
  _check(key, nonce);
  final native = NativeBytes();
  try {
    final outLength = plaintext.length + aesGcmTagLength;
    final out = native.allocate(outLength);
    final error = fhirantAes256GcmSeal(
      native.copy(key),
      key.length,
      native.copy(nonce),
      nonce.length,
      native.copy(aad),
      aad.length,
      native.copy(plaintext),
      plaintext.length,
      out,
    );
    if (error.address != 0) {
      final message = error.toDartString();
      fhirantStringFree(error);
      throw ArgumentError('AES-256-GCM refused its inputs: $message');
    }
    return NativeBytes.read(out, outLength);
  } finally {
    native.release();
  }
}

/// AES-256-GCM decryption of [ciphertext] (the encrypted bytes, then the
/// 16-byte tag) under [key], [nonce] and [aad]. Returns the plaintext, or
/// null when the tag does not hold: a wrong key, a changed byte, another
/// nonce or other [aad]. Nothing of a failed decryption is returned.
///
/// Throws [ArgumentError] for a key that is not 32 bytes, a nonce that is
/// not 12, or a ciphertext shorter than a tag.
Uint8List? aes256GcmOpen({
  required List<int> key,
  required List<int> nonce,
  required List<int> ciphertext,
  List<int> aad = const [],
}) {
  _check(key, nonce);
  if (ciphertext.length < aesGcmTagLength) {
    throw ArgumentError.value(
      ciphertext.length,
      'ciphertext',
      'is shorter than the $aesGcmTagLength-byte tag',
    );
  }
  final native = NativeBytes();
  try {
    final outLength = ciphertext.length - aesGcmTagLength;
    final out = native.allocate(outLength);
    final result = fhirantAes256GcmOpen(
      native.copy(key),
      key.length,
      native.copy(nonce),
      nonce.length,
      native.copy(aad),
      aad.length,
      native.copy(ciphertext),
      ciphertext.length,
      out,
    );
    return switch (result) {
      0 => NativeBytes.read(out, outLength),
      1 => null,
      _ => throw ArgumentError('AES-256-GCM refused its inputs ($result)'),
    };
  } finally {
    native.release();
  }
}

void _check(List<int> key, List<int> nonce) {
  if (key.length != 32) {
    throw ArgumentError.value(key.length, 'key', 'must be 32 bytes');
  }
  if (nonce.length != 12) {
    throw ArgumentError.value(nonce.length, 'nonce', 'must be 12 bytes');
  }
}
