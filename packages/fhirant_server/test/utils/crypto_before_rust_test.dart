import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:fhirant_server/src/utils/export_file_crypto.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:test/test.dart';

import '../fixtures/crypto_before_rust/plaintexts.dart';

/// What pointycastle made on main 863d7f8, before Argon2id and AES-GCM
/// moved to fhirant_crypto (Rust) on 2026-12-03, read by today's code:
/// every stored password hash, every backup and every export file a server
/// wrote before the move must still be read after it.
void main() {
  const dir = 'test/fixtures/crypto_before_rust';

  group('password hashes pointycastle wrote', () {
    final cases = (jsonDecode(
      File('$dir/password_hashes.json').readAsStringSync(),
    ) as List)
        .cast<Map<String, dynamic>>();

    test('are all here', () {
      expect(cases, hasLength(passwordCases.length + otherParameters.length));
      expect(cases, hasLength(8));
    });

    for (final (i, c) in cases.indexed) {
      final password = c['password'] as String;
      final salt = c['salt'] as String;
      final stored = c['stored'] as String;
      final parameters = stored.split(r'$')[1];

      test('$i ($parameters) verifies, and a wrong password does not', () {
        expect(
          PasswordHasher.verifyPasswordSync(password, salt, stored),
          isTrue,
        );
        expect(
          PasswordHasher.verifyPasswordSync('$password!', salt, stored),
          isFalse,
        );
      });

      if (parameters == 'm=19456,t=2,p=1') {
        test('$i is what hashing it today writes, byte for byte', () {
          expect(PasswordHasher.hashPasswordSync(password, salt), stored);
        });
      }
    }
  });

  test('a backup pointycastle wrote restores', () {
    final envelope = File('$dir/backup_envelope.json').readAsStringSync();
    expect(BackupCrypto.decrypt(envelope, backupPassphrase), backupPlaintext);
    expect(
      () => BackupCrypto.decrypt(envelope, '$backupPassphrase.'),
      throwsA(isA<BackupDecryptionException>()),
    );
  });

  group('export files pointycastle wrote', () {
    for (final size in exportSizes) {
      final before = File('$dir/export_$size.fhxp').readAsBytesSync();

      test('$size bytes: decrypts to the plaintext', () async {
        final out = BytesBuilder();
        await ExportFileCrypto.decrypt(Stream.value(before), exportKey)
            .forEach(out.add);
        expect(out.takeBytes(), exportPlaintext(size));
      });

      test('$size bytes: encrypting today writes the same bytes', () async {
        final out = BytesBuilder();
        await ExportFileCrypto.encrypt(
          Stream.value(exportPlaintext(size)),
          _BuilderSink(out),
          exportKey,
          fileNumber: exportFileNumber,
        );
        expect(out.takeBytes(), before);
      });
    }
  });
}

class _BuilderSink implements Sink<List<int>> {
  _BuilderSink(this._b);
  final BytesBuilder _b;
  @override
  void add(List<int> data) => _b.add(data);
  @override
  void close() {}
}
