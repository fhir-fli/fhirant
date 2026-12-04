import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:fhirant_crypto/src/bindings.dart';
import 'package:fhirant_crypto/src/native_bytes.dart';

/// Argon2id, version 0x13 (RFC 9106), by the RustCrypto `argon2` crate in
/// `rust/src/password.rs`.
///
/// [memoryKiB] kibibytes, [iterations] passes, [lanes] degree of
/// parallelism, [length] output bytes. [secret] and [associatedData] are
/// RFC 9106's optional K and X (at most 32 bytes); empty means none.
///
/// Throws [ArgumentError] for inputs the crate refuses, among them a salt
/// under 8 bytes (its MIN_SALT_LEN, the reference implementation's
/// ARGON2_MIN_SALT_LENGTH; RFC 9106 section 3.1 sets no minimum and
/// recommends 16 bytes).
Uint8List argon2id({
  required List<int> password,
  required List<int> salt,
  required int memoryKiB,
  required int iterations,
  required int lanes,
  int length = 32,
  List<int> secret = const [],
  List<int> associatedData = const [],
}) {
  _u32('memoryKiB', memoryKiB);
  _u32('iterations', iterations);
  _u32('lanes', lanes);
  if (length < 1) throw RangeError.value(length, 'length', 'must be >= 1');
  final native = NativeBytes();
  try {
    final out = native.allocate(length);
    final error = fhirantArgon2id(
      native.copy(password),
      password.length,
      native.copy(salt),
      salt.length,
      native.copy(secret),
      secret.length,
      native.copy(associatedData),
      associatedData.length,
      memoryKiB,
      iterations,
      lanes,
      out,
      length,
    );
    if (error.address != 0) {
      final message = error.toDartString();
      fhirantStringFree(error);
      throw ArgumentError('Argon2id refused its inputs: $message');
    }
    return NativeBytes.read(out, length);
  } finally {
    native.release();
  }
}

void _u32(String name, int value) {
  if (value < 0 || value > 0xFFFFFFFF) {
    throw RangeError.range(value, 0, 0xFFFFFFFF, name);
  }
}
