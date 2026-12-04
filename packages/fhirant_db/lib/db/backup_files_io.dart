import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:sqlite3/common.dart' show CommonDatabase;
import 'package:sqlite3/sqlite3.dart' show sqlite3;

// The file access FhirAntDb's encrypted backups need (copyEncrypted,
// restoreEncrypted), on a device. A web build gets backup_files_web.dart.

/// Whether a file is at [path].
bool backupFileExists(String path) => File(path).existsSync();

/// Opens the SQLite file at [path] on this isolate, passes the connection
/// to [read], and closes it, whatever [read] does.
T readBackupFile<T>(String path, T Function(CommonDatabase raw) read) {
  final raw = sqlite3.open(path);
  try {
    return read(raw);
  } finally {
    raw.close();
  }
}

/// A drift executor on the SQLite file at [path], configured by [setup].
QueryExecutor openBackupFile(
  String path,
  void Function(CommonDatabase raw) setup,
) =>
    NativeDatabase(File(path), setup: setup);
