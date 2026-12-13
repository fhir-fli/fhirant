// Writes test/fixtures/restore_scan_backup.json: an encrypted Bundle
// envelope (BackupService.create's format) holding one Binary that is the
// EICAR test file and one clean Binary, under the passphrase
// [restoreScanFixturePassphrase]. test_docker.sh restores it into the
// container to show $restore scans a backup's files; a plain Bundle is
// refused there since HIPAA risk R10.
//
//   cd packages/fhirant_server && dart run tool/make_restore_scan_fixture.dart
//
// test/services/restore_scan_fixture_test.dart checks the committed file
// still decrypts to exactly this Bundle.
import 'dart:io';

import 'package:fhirant_server/src/utils/backup_crypto.dart';

import '../test/fixtures/restore_scan_fixture.dart';

void main() {
  final out = File('test/fixtures/restore_scan_backup.json')
    ..writeAsStringSync(
      BackupCrypto.encrypt(
        restoreScanFixtureBundle,
        restoreScanFixturePassphrase,
      ),
      flush: true,
    );
  stdout.writeln('wrote ${out.path} (${out.lengthSync()} bytes)');
}
