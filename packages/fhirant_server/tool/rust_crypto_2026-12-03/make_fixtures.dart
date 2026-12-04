// Writes what the pointycastle code made, so the Rust code can be held to it.
//
// Run ONCE, on main 863d7f8, before password_hasher.dart, backup_crypto.dart
// and export_file_crypto.dart moved to fhirant_crypto (2026-12-03):
//
//   cd packages/fhirant_server
//   dart run tool/rust_crypto_2026-12-03/make_fixtures.dart
//
// Output: test/fixtures/crypto_before_rust/. Each file is written and
// flushed as soon as it is made. Re-running it after the move would
// defeat its purpose (the fixtures would be the new code's own output), so
// it refuses to overwrite.
// A command-line tool reports on stdout.
// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:fhirant_server/src/utils/export_file_crypto.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:pointycastle/export.dart';

import '../../test/fixtures/crypto_before_rust/plaintexts.dart';

const _out = 'test/fixtures/crypto_before_rust';

Future<void> main() async {
  final dir = Directory(_out);
  if (File('$_out/password_hashes.json').existsSync()) {
    stderr.writeln('$_out already holds fixtures; refusing to overwrite');
    exit(1);
  }
  dir.createSync(recursive: true);

  // Password hashes: the production path, then other parameter sets a
  // stored hash may name (verify reads m, t, p from the hash).
  final hashes = <Map<String, Object>>[];
  for (final c in passwordCases) {
    hashes.add({
      'password': c.password,
      'salt': c.salt,
      'stored': PasswordHasher.hashPasswordSync(c.password, c.salt),
    });
    print('hash ${hashes.length}: production parameters');
  }
  for (final p in otherParameters) {
    final dk = (Argon2BytesGenerator()
          ..init(
            Argon2Parameters(
              Argon2Parameters.ARGON2_id,
              Uint8List.fromList(utf8.encode(p.salt)),
              desiredKeyLength: 32,
              iterations: p.t,
              memory: p.m,
              lanes: p.p,
            ),
          ))
        .process(Uint8List.fromList(utf8.encode(p.password)));
    final hex = dk.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    hashes.add({
      'password': p.password,
      'salt': p.salt,
      'stored': 'argon2id\$m=${p.m},t=${p.t},p=${p.p}\$$hex',
    });
    print('hash ${hashes.length}: m=${p.m} t=${p.t} p=${p.p}');
  }
  File('$_out/password_hashes.json').writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert(hashes),
    flush: true,
  );
  print('wrote password_hashes.json (${hashes.length})');

  // A backup envelope: random salt and nonce, so only a decrypt can be
  // compared.
  File('$_out/backup_envelope.json').writeAsStringSync(
    BackupCrypto.encrypt(backupPlaintext, backupPassphrase),
    flush: true,
  );
  print('wrote backup_envelope.json');

  // Export files: the key and file number are inputs, so the bytes are
  // fixed and the new code must write the same ones.
  for (final size in exportSizes) {
    final out = BytesBuilder();
    final sink = _BuilderSink(out);
    await ExportFileCrypto.encrypt(
      Stream.value(exportPlaintext(size)),
      sink,
      exportKey,
      fileNumber: exportFileNumber,
    );
    File('$_out/export_$size.fhxp')
        .writeAsBytesSync(out.takeBytes(), flush: true);
    print('wrote export_$size.fhxp');
  }
}

class _BuilderSink implements Sink<List<int>> {
  _BuilderSink(this._b);
  final BytesBuilder _b;
  @override
  void add(List<int> data) => _b.add(data);
  @override
  void close() {}
}
