// Times the three jobs that moved from pointycastle to fhirant_crypto, by
// their public API only, so the same file runs on main 863d7f8 (before)
// and on the branch (after):
//
//   dart run tool/rust_crypto_2026-12-03/bench.dart <label> <out.tsv>
//
// Appends one line per run to <out.tsv> (label, job, run, milliseconds)
// and flushes it. Jobs: a password hash at the production parameters (20
// runs); a backup of 8 MiB encrypted and decrypted (5 runs; each includes
// PBKDF2 at 210,000 iterations, unchanged, so the GCM part is the
// difference); an export file of 64 MiB encrypted and decrypted in 64 KiB
// frames (5 runs).
// A command-line tool reports on stdout.
// ignore_for_file: avoid_print
import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:fhirant_server/src/utils/export_file_crypto.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';

Future<void> main(List<String> args) async {
  final label = args[0];
  final out = File(args[1]).openSync(mode: FileMode.append);
  void record(String job, int run, Stopwatch sw) {
    final ms = (sw.elapsedMicroseconds / 1000).toStringAsFixed(1);
    out
      ..writeStringSync('$label\t$job\t$run\t$ms\n')
      ..flushSync();
    print('$label $job $run $ms ms');
  }

  final salt = PasswordHasher.generateSalt();
  for (var i = 0; i < 20; i++) {
    final sw = Stopwatch()..start();
    PasswordHasher.hashPasswordSync('correct horse battery staple', salt);
    record('password_hash', i, sw..stop());
  }

  final backup = String.fromCharCodes(
    List<int>.generate(8 << 20, (i) => 0x20 + i % 90),
  );
  for (var i = 0; i < 5; i++) {
    final sw = Stopwatch()..start();
    final envelope = BackupCrypto.encrypt(backup, 'passphrase');
    final back = BackupCrypto.decrypt(envelope, 'passphrase');
    sw.stop();
    if (back.length != backup.length) throw StateError('backup round trip');
    record('backup_8MiB_roundtrip', i, sw);
  }

  final key = ExportFileCrypto.newKey();
  final chunk = Uint8List.fromList(List<int>.generate(1 << 20, (i) => i));
  for (var i = 0; i < 5; i++) {
    final sw = Stopwatch()..start();
    final file = BytesBuilder(copy: false);
    await ExportFileCrypto.encrypt(
      Stream.fromIterable(List.filled(64, chunk)),
      _Sink(file),
      key,
      fileNumber: i,
    );
    var plainBytes = 0;
    await ExportFileCrypto.decrypt(Stream.value(file.takeBytes()), key)
        .forEach((b) => plainBytes += b.length);
    sw.stop();
    if (plainBytes != 64 << 20) throw StateError('export round trip');
    record('export_64MiB_roundtrip', i, sw);
  }
  out.closeSync();
}

class _Sink implements Sink<List<int>> {
  _Sink(this._b);
  final BytesBuilder _b;
  @override
  void add(List<int> data) => _b.add(data);
  @override
  void close() {}
}
