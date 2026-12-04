import 'package:drift/drift.dart' show QueryExecutor;
import 'package:sqlite3/common.dart' show CommonDatabase;

// The web build's backup file access: none. FhirAntDb's encrypted backups
// (copyEncrypted, restoreEncrypted) write and read a SQLite file under a
// passphrase with SQLite3 Multiple Ciphers; a browser has neither the file
// nor the cipher (drift's sqlite3.wasm is plain SQLite). Each refuses with
// the same message. The native versions are in backup_files_io.dart.

Never _unsupported() => throw UnsupportedError(
      'fhirant_db: encrypted backup and restore (copyEncrypted, '
      'restoreEncrypted) need a file system and SQLite3 Multiple Ciphers; '
      'they are not available in a web build.',
    );

/// Not available in a browser.
bool backupFileExists(String path) => _unsupported();

/// Not available in a browser.
T readBackupFile<T>(String path, T Function(CommonDatabase raw) read) =>
    _unsupported();

/// Not available in a browser.
QueryExecutor openBackupFile(
  String path,
  void Function(CommonDatabase raw) setup,
) =>
    _unsupported();
