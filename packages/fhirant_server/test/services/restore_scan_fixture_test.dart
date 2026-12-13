import 'dart:io';

import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:test/test.dart';

import '../fixtures/restore_scan_fixture.dart';

/// test_docker.sh restores test/fixtures/restore_scan_backup.json; this
/// keeps the committed file equal to what
/// tool/make_restore_scan_fixture.dart writes.
void main() {
  test('the restore-scan fixture decrypts to its Bundle', () {
    final envelope =
        File('test/fixtures/restore_scan_backup.json').readAsStringSync();
    expect(BackupCrypto.isEnvelope(envelope), isTrue);
    expect(
      BackupCrypto.decrypt(envelope, restoreScanFixturePassphrase),
      restoreScanFixtureBundle,
    );
  });
}
