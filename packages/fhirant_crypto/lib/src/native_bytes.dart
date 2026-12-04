import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Native buffers for one call into the Rust library, all freed together.
/// Every buffer is zeroed before it is freed: some hold a password, a key
/// or plaintext.
class NativeBytes {
  final List<(Pointer<Uint8>, int)> _held = [];

  /// A native copy of [bytes]; null for an empty list (passed with
  /// length 0).
  Pointer<Uint8> copy(List<int> bytes) {
    if (bytes.isEmpty) return nullptr;
    final p = allocate(bytes.length);
    p.asTypedList(bytes.length).setAll(0, bytes);
    return p;
  }

  /// [length] uninitialised native bytes (at least one, so never null).
  Pointer<Uint8> allocate(int length) {
    final size = length == 0 ? 1 : length;
    final p = malloc<Uint8>(size);
    _held.add((p, size));
    return p;
  }

  /// A Dart copy of [length] bytes at [p].
  static Uint8List read(Pointer<Uint8> p, int length) =>
      length == 0 ? Uint8List(0) : Uint8List.fromList(p.asTypedList(length));

  /// Zeroes and frees every buffer.
  void release() {
    for (final (p, size) in _held) {
      p.asTypedList(size).fillRange(0, size, 0);
      malloc.free(p);
    }
    _held.clear();
  }
}
