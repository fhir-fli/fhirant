import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_crypto/fhirant_crypto.dart';
import 'package:test/test.dart';

/// AES-256-GCM against NIST CAVP's own answers: every AES-256 case with a
/// 96-bit IV and a 128-bit tag in gcmEncryptExtIV256.rsp and
/// gcmDecrypt256.rsp (375 each, 191 of the decrypt cases must fail),
/// extracted by tool/nist_gcm_vectors.py.
void main() {
  final vectors =
      (jsonDecode(
                File('test/fixtures/nist_gcm_256.json').readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>();

  test('the fixture holds the cases the extractor counted', () {
    expect(vectors, hasLength(750));
    expect(vectors.where((v) => v['pt'] == null), hasLength(191));
  });

  test('every NIST case that must pass seals to its ciphertext and tag', () {
    var checked = 0;
    for (final v in vectors.where((v) => v['pt'] != null)) {
      final sealed = aes256GcmSeal(
        key: _hex(v['key'] as String),
        nonce: _hex(v['iv'] as String),
        plaintext: _hex(v['pt'] as String),
        aad: _hex(v['aad'] as String),
      );
      expect(
        _toHex(sealed),
        '${v['ct']}${v['tag']}',
        reason: '${v['file']} key ${v['key']}',
      );
      checked++;
    }
    expect(checked, 559);
  });

  test('every NIST case opens to its plaintext, or is refused when marked '
      'FAIL', () {
    for (final v in vectors) {
      final opened = aes256GcmOpen(
        key: _hex(v['key'] as String),
        nonce: _hex(v['iv'] as String),
        ciphertext: _hex('${v['ct']}${v['tag']}'),
        aad: _hex(v['aad'] as String),
      );
      final pt = v['pt'] as String?;
      expect(
        opened == null ? null : _toHex(opened),
        pt,
        reason: '${v['file']} key ${v['key']}',
      );
    }
  });

  group('a changed input fails the tag', () {
    final key = Uint8List.fromList(List.generate(32, (i) => i));
    final nonce = Uint8List.fromList(List.generate(12, (i) => 100 + i));
    final aad = utf8.encode('header');
    final sealed = aes256GcmSeal(
      key: key,
      nonce: nonce,
      plaintext: utf8.encode('a resource'),
      aad: aad,
    );

    test('unchanged, it opens', () {
      expect(
        utf8.decode(
          aes256GcmOpen(key: key, nonce: nonce, ciphertext: sealed, aad: aad)!,
        ),
        'a resource',
      );
    });

    for (var i = 0; i < sealed.length; i++) {
      test('byte $i of the ciphertext and tag', () {
        final changed = Uint8List.fromList(sealed)..[i] ^= 1;
        expect(
          aes256GcmOpen(key: key, nonce: nonce, ciphertext: changed, aad: aad),
          isNull,
        );
      });
    }

    test('the key, the nonce, the associated data', () {
      final otherKey = Uint8List.fromList(key)..[0] ^= 1;
      final otherNonce = Uint8List.fromList(nonce)..[11] ^= 1;
      expect(
        aes256GcmOpen(
          key: otherKey,
          nonce: nonce,
          ciphertext: sealed,
          aad: aad,
        ),
        isNull,
      );
      expect(
        aes256GcmOpen(
          key: key,
          nonce: otherNonce,
          ciphertext: sealed,
          aad: aad,
        ),
        isNull,
      );
      expect(
        aes256GcmOpen(key: key, nonce: nonce, ciphertext: sealed),
        isNull,
      );
    });
  });

  test('an empty plaintext seals to a tag alone and opens to nothing', () {
    final key = Uint8List(32);
    final nonce = Uint8List(12);
    final sealed = aes256GcmSeal(key: key, nonce: nonce, plaintext: []);
    expect(sealed, hasLength(16));
    expect(
      aes256GcmOpen(key: key, nonce: nonce, ciphertext: sealed),
      isEmpty,
    );
  });

  test(
    'a malformed key, nonce or ciphertext is an error, not a failed tag',
    () {
      expect(
        () => aes256GcmSeal(
          key: Uint8List(31),
          nonce: Uint8List(12),
          plaintext: [1],
        ),
        throwsArgumentError,
      );
      expect(
        () => aes256GcmSeal(
          key: Uint8List(32),
          nonce: Uint8List(16),
          plaintext: [1],
        ),
        throwsArgumentError,
      );
      expect(
        () => aes256GcmOpen(
          key: Uint8List(32),
          nonce: Uint8List(12),
          ciphertext: Uint8List(15),
        ),
        throwsArgumentError,
      );
    },
  );
}

Uint8List _hex(String s) => Uint8List.fromList([
  for (var i = 0; i < s.length; i += 2)
    int.parse(s.substring(i, i + 2), radix: 16),
]);

String _toHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
