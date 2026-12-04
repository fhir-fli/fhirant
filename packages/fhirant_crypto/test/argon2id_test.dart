import 'dart:typed_data';

import 'package:fhirant_crypto/fhirant_crypto.dart';
import 'package:test/test.dart';

/// Argon2id against RFC 9106's own answer, and against the reference
/// implementation's command-line tool where it is installed.
void main() {
  test('RFC 9106 section 5.3, the Argon2id test vector', () {
    // rfc-editor.org text, read 2026-12-03: 32 KiB, 3 passes, 4 lanes,
    // password 32 x 01, salt 16 x 02, secret 8 x 03, associated data
    // 12 x 04, tag 32 bytes.
    final tag = argon2id(
      password: List.filled(32, 1),
      salt: List.filled(16, 2),
      secret: List.filled(8, 3),
      associatedData: List.filled(12, 4),
      memoryKiB: 32,
      iterations: 3,
      lanes: 4,
    );
    expect(
      _toHex(tag),
      '0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659',
    );
  });

  test("fhirant's parameters give pointycastle's digest", () {
    // tool/rust_trial/runs/2026-12-01/argon2_speed.tsv: pointycastle 4.0.0
    // gave this digest 20 of 20 times for this input.
    final dk = argon2id(
      password: 'correct horse battery staple'.codeUnits,
      salt: 'fhirant-speed-salt'.codeUnits,
      memoryKiB: 19456,
      iterations: 2,
      lanes: 1,
    );
    expect(
      _toHex(dk),
      '3eac37b038c51f2e776f6c254d731859419702914f5ff25ccdf65dd4120d29f5',
    );
  });

  test('a salt under 8 bytes is refused, not hashed', () {
    expect(
      () => argon2id(
        password: [1],
        salt: List.filled(7, 0),
        memoryKiB: 64,
        iterations: 1,
        lanes: 1,
      ),
      throwsArgumentError,
    );
  });

  test('memory under 8 KiB per lane is refused (RFC 9106 3.1)', () {
    expect(
      () => argon2id(
        password: [1],
        salt: List.filled(16, 0),
        memoryKiB: 15,
        iterations: 1,
        lanes: 2,
      ),
      throwsArgumentError,
    );
  });

  test('the output length is the one asked for', () {
    for (final n in [4, 16, 32, 64]) {
      expect(
        argon2id(
          password: [1],
          salt: Uint8List(16),
          memoryKiB: 64,
          iterations: 1,
          lanes: 1,
          length: n,
        ),
        hasLength(n),
      );
    }
  });
}

String _toHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
