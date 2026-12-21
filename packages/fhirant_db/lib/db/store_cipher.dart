import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:fhir_db/fhir_db.dart' show waitForWriters;
import 'package:sqlite3/sqlite3.dart' show Database;

/// The cipher scheme every FHIRant store and backup is written with.
const storeCipherScheme = 'sqlcipher';

/// The `legacy` parameter of that scheme: 4, the SQLCipher 4 file format.
/// The stores have been opened with it since they moved from
/// sqlcipher_flutter_libs to sqlite3mc, so that the databases those builds
/// created keep opening; a backup is written in the same format, which any
/// SQLCipher 4 tool opens with the passphrase alone.
const storeCipherLegacy = 4;

/// The store's journal mode: write-ahead logging.
///
/// Measured 2026-09-17 on the review's desktop, 200 single-resource commits
/// (`fhirant_server/tool/review_2026-09-17/store_probe2.tsv`): rollback
/// journal with `synchronous=FULL` 23.8 ms per commit; WAL with FULL
/// 8.5 ms; WAL with NORMAL 0.5 ms. FULL is kept (below): the same
/// durability as before at about a third of the cost. NORMAL would be
/// faster still and "WAL mode does lose durability. A transaction
/// committed in WAL mode with synchronous=NORMAL might roll back following
/// a power loss" (sqlite.org/pragma.html, `synchronous` section, read whole
/// 2026-09-18); losing a clinician's last writes is a clinical call, not
/// made here.
const storeJournalMode = 'WAL';

/// The store's `synchronous` setting. "FULL is atomic, consistent,
/// isolated, and durable (ACID) in WAL mode" (sqlite.org/pragma.html,
/// `synchronous` section, verbatim, read whole 2026-09-18).
const storeSynchronous = 'FULL';

/// Configures [raw], a connection just opened on a store file: the cipher
/// it is read and written under [key], then its journal mode and sync
/// level. The ONE place the configuration of a store is written down: the
/// CLI and the app reach it through [openStoreFile]; the tests of what they
/// do call it directly.
///
/// sqlite3mc SQL Pragmas page (read whole 2026-09-17): "If the encryption
/// scheme is configured via PRAGMA statements, the order of the PRAGMA
/// statements matters": the scheme, then its parameters, then the key. The
/// journal mode comes after the key: setting it writes the file header,
/// which only a keyed connection can.
///
/// Both journal PRAGMAs name `main`. sqlite.org/pragma.html, `journal_mode`
/// section, verbatim (read whole 2026-09-18): "The second form changes the
/// journaling mode for "database" or for all attached databases if
/// "database" is omitted." A backup is ATTACHed to this connection and
/// must stay one plain file, so the mode is the store's alone. WAL "is
/// persistent; after being set it stays in effect across multiple database
/// connections and after closing and reopening the database" (same
/// section, verbatim); `synchronous` is per connection, so both are set on
/// every open.
///
/// The key is a passphrase inside a SQL string literal: a quote in it is
/// doubled, as SQL requires, rather than ending the literal.
///
/// The phone's foreground service and the app's screens each open the
/// store, so two connections can write at once; the second waits up to
/// 10 s for the first (fhir_db `waitForWriters`), set before any statement
/// so opening waits too. There was no wait before: a write that met
/// another connection's failed at once with "database is locked", and an
/// open on its own isolate during another's write failed 20 times in 20
/// (fhir_r4_db `tool/probe_open_while_writing.dart`). Not `PRAGMA
/// busy_timeout`: with Dart's profiler on (debug and profile builds) a
/// 10 s one gave up after 115 ms (fhir_r4_db
/// `tool/probe_busy_timeout_wait.dart`).
void applyStoreCipher(Database raw, String key) {
  // `PRAGMA key = ''` is no cipher: sqlite3mc opens and writes the file in
  // the clear (measured 2026-10-06, fhirant REVIEW-2026-10-06 finding 2).
  // Every store, CLI or app, comes through here, so the refusal is here.
  if (key.isEmpty) {
    throw ArgumentError.value(key, 'key', 'must not be empty');
  }
  _applyStoreKeyLiteral(raw, "'${key.replaceAll("'", "''")}'");
}

/// The length of a raw store key: 32 bytes, 256 bits, the only raw form
/// SQLCipher reads as key data alone ("Example 2: Raw Key Data (Without Key
/// Derivation)", zetetic.net/sqlcipher/sqlcipher-api: 64 hex characters
/// "will be converted directly to 32 bytes (256 bits) of key data").
const storeRawKeyLength = 32;

/// [applyStoreCipher] for a key that is already [storeRawKeyLength] random
/// bytes, such as a phone's store key from `Random.secure`: the key goes
/// in as SQLCipher raw key data, `PRAGMA key = "x'<64 hex>'"`, and skips
/// the key derivation (PBKDF2, 256,000 rounds under SQLCipher 4) that a
/// passphrase gets. The derivation is there to slow the guessing of a
/// passphrase a person chose; 256 random bits leave nothing to guess.
/// Scarab measured 2026-12-20 on an emulator (Pixel 3a, API 36, debug
/// build), ten reopens each, alternating: a median 145 ms under the
/// passphrase, 9 ms raw (scarab integration_test/store_open_time_test.dart,
/// tool/timing/store_open_emulator_2026-12-20.tsv, scarab #60 77d89bd).
///
/// A key of any other length is refused: sqlite3mc's pragma page
/// (utelle.github.io/SQLite3MultipleCiphers, config_sql_pragmas): "any
/// value that does not exactly match the raw key format is treated as an
/// ordinary passphrase", so a wrong length would not fail, it would quietly
/// become a passphrase. A store written under a raw key opens only under
/// the same raw key: the same bytes given as a passphrase are another key.
///
/// A key of all zero bytes is refused too: it is what an unfilled
/// `Uint8List(32)` holds, and a store under it would look encrypted while
/// anyone could open it (review 2026-12-20, measured: it opened with 64
/// zeros). The passphrase path refuses an empty key for the same reason.
void applyStoreCipherRawKey(Database raw, Uint8List key) {
  _checkRawKey(key);
  _applyStoreKeyLiteral(raw, _rawKeyLiteral(key));
}

void _checkRawKey(Uint8List key) {
  if (key.length != storeRawKeyLength) {
    throw ArgumentError.value(
      key.length,
      'key.length',
      'must be $storeRawKeyLength bytes',
    );
  }
  if (key.every((b) => b == 0)) {
    throw ArgumentError.value(key, 'key', 'must not be all zero bytes');
  }
}

String _rawKeyLiteral(Uint8List key) =>
    '"x\'${key.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}\'"';

void _applyStoreKeyLiteral(Database raw, String keyLiteral) {
  waitForWriters(raw);
  raw
    ..execute("PRAGMA cipher = '$storeCipherScheme';")
    ..execute('PRAGMA legacy = $storeCipherLegacy;')
    ..execute('PRAGMA key = $keyLiteral;')
    ..execute('PRAGMA main.journal_mode = $storeJournalMode;')
    ..execute('PRAGMA main.synchronous = $storeSynchronous;');
  raw.config.doubleQuotedStringLiterals = false;
}

/// Opens the store at [file] under [key], with SQLite on its own isolate.
/// The one way the CLI (`bin/server.dart`) and the app
/// (`database_service.dart`) open their store.
///
/// The store runs on its own isolate so that a long statement does not
/// hold the isolate serving requests: drift's documentation of
/// `createInBackground` (drift 2.35.2 `lib/native.dart`), "the database is
/// implicitly created on a background isolate, freeing up your main thread
/// accessing the database from I/O work needed to run statements". With
/// SQLite on the server's isolate, no other request was answered during a
/// 2,000-entry transaction Bundle (1.09-1.21 s, OWASP ASVS 5.0.0 V15.4.4,
/// fhirant REVIEW-2026-10-17); the app moved first (REVIEW-2026-09-06
/// §6.1).
///
/// "The functions [setup], [isolateSetup] and [sqlite3], are sent to other
/// isolates" (same documentation), and a closure is sent with its whole
/// enclosing scope. Built here, the setup closure captures [key] alone,
/// never a caller's scope. A store error then reaches the caller wrapped in
/// a `DriftRemoteException` (its `remoteCause` is the `SqliteException`).
QueryExecutor openStoreFile(File file, String key) =>
    NativeDatabase.createInBackground(
      file,
      setup: (raw) => applyStoreCipher(raw, key),
    );

/// [openStoreFile] under a raw [key] of [storeRawKeyLength] bytes
/// ([applyStoreCipherRawKey]). The length is checked here, before the
/// isolate starts, and the setup closure captures a copy of the bytes, never
/// the caller's list or scope.
QueryExecutor openStoreFileRawKey(File file, Uint8List key) {
  _checkRawKey(key);
  final bytes = Uint8List.fromList(key);
  return NativeDatabase.createInBackground(
    file,
    setup: (raw) => applyStoreCipherRawKey(raw, bytes),
  );
}
