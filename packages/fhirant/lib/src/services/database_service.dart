import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_secure_storage/fhirant_secure_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

/// Where the store key is kept in the clear (to the app): the phone's
/// secure storage. Experimentation mode keeps it there; Secure mode keeps
/// it only locked (`store_locks.dart`) and deletes this copy.
abstract interface class PlainKeyStash {
  Future<String?> read();
  Future<void> write(String key);
  Future<void> delete();
}

class SecurePlainKeyStash implements PlainKeyStash {
  const SecurePlainKeyStash();

  static const _name = 'fhirant_db_encryption_key';
  static const _storage = FlutterSecureStorage();

  @override
  Future<String?> read() => _storage.read(key: _name);

  @override
  Future<void> write(String key) => _storage.write(key: _name, value: key);

  @override
  Future<void> delete() => _storage.delete(key: _name);
}

class DatabaseService {
  DatabaseService({
    PlainKeyStash stash = const SecurePlainKeyStash(),
    Future<Directory> Function()? documents,
    QueryExecutor Function(File file, String key)? opener,
  })  : _stash = stash,
        _documents = documents ?? getApplicationDocumentsDirectory,
        _opener = opener ?? openStoreFile;

  final PlainKeyStash _stash;
  final Future<Directory> Function() _documents;
  final QueryExecutor Function(File file, String key) _opener;

  FhirAntDb? _db;
  String? _storeKey;

  FhirAntDb get db {
    if (_db == null) throw StateError('DatabaseService not initialized');
    return _db!;
  }

  bool get isInitialized => _db != null;

  /// The key the open store was opened with; null while closed. The store
  /// lock needs it to lock the key again under a new password.
  String? get storeKey => _storeKey;

  /// The key kept in the clear, or null: Secure mode deletes it.
  Future<String?> plainKey() => _stash.read();

  /// The key kept in the clear, made the first time.
  Future<String> plainKeyOrNew() async {
    var key = await _stash.read();
    if (key == null) {
      // Cryptographic randomness, for the same reason the JWT secret uses
      // it: this key encrypts the patient database, and the previous
      // microsecondsSinceEpoch + Object().hashCode construction was
      // guessable — the timestamp narrows to whenever the app was first
      // run, and an identity hash code is not random and carries very
      // little entropy.
      key = SecureStorageService.generateEncryptionKey();
      await _stash.write(key);
    }
    return key;
  }

  /// Deletes the key kept in the clear: from now on the store opens only
  /// through a lock. Call only once a lock is known to open it.
  Future<void> forgetPlainKey() => _stash.delete();

  /// Keeps the open store's key in the clear again (back to Experimentation
  /// mode).
  Future<void> keepPlainKey() async {
    final key = _storeKey;
    if (key == null) throw StateError('The store is not open');
    await _stash.write(key);
  }

  /// Whether a store file exists: with no key for it, it cannot be opened.
  Future<bool> storeFileExists() async => (await _storeFile()).existsSync();

  /// Opens the store kept in the clear (Experimentation mode, and the
  /// service's restart, which has no one to unlock it).
  Future<void> initialize() async => open(await plainKeyOrNew());

  /// Opens the store with [key].
  Future<void> open(String key) async {
    if (_db != null) return;
    // SQLite is built from the sqlite3mc source (SQLite3 Multiple Ciphers)
    // via the build hook declared in pubspec.yaml. `openStoreFile`
    // (fhirant_db) is the one way the store is opened, by the app and the
    // CLI alike; `applyStoreCipher` writes its configuration.
    //
    // The store runs on its own isolate (REVIEW-2026-09-06 §6.1): every SQL
    // statement used to execute on the UI isolate, so a search, a count, an
    // export or the specification load held the interface for its duration
    // (0.5–1.1 s at a stretch measured for the load, row 43). Measured
    // 2026-09-08 on the 929k MIMIC copy, same isolate against background:
    // a round trip costs 0.07 ms (`SELECT 1` ×200: 1–5 ms → 14–20 ms) and a
    // real query nothing visible (100 single reads 22 → 26 ms, a token page
    // 12 → 6 ms, a count 70 → 73 ms, RSS unchanged). The JSON decode of
    // each row still happens on the caller.
    // The main server: who saved each version is kept in it
    // (`FhirAntDb.savesSaverInVersion`).
    final db = FhirAntDb(_opener(await _storeFile(), key))
      ..savesSaverInVersion = true;
    try {
      await db.initialize();
    } catch (_) {
      await db.close();
      rethrow;
    }
    _db = db;
    _storeKey = key;
  }

  Future<File> _storeFile() async {
    final docsDir = await _documents();
    final dbDir = Directory('${docsDir.path}/fhirant_data');
    if (!dbDir.existsSync()) {
      dbDir.createSync(recursive: true);
    }
    return File('${dbDir.path}/fhirant.db');
  }

  /// Get the export directory path (for bulk data export files).
  Future<String> getExportDir() async {
    final docsDir = await _documents();
    final exportDir = Directory('${docsDir.path}/fhirant_export');
    if (!exportDir.existsSync()) {
      exportDir.createSync(recursive: true);
    }
    return exportDir.path;
  }

  Future<void> close() async {
    await _db?.close();
    _db = null;
    _storeKey = null;
  }
}
