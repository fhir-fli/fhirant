import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/wasm.dart';

/// How a web store is kept, for the caller to show or refuse: drift's
/// chosen storage implementation and the browser features it found
/// missing. `inMemory` keeps nothing past the page; `unsafeIndexedDb` can
/// lose writes when two tabs share it (drift `WasmStorageImplementation`).
typedef WebStoreStorage = ({
  String implementation,
  Set<String> missingFeatures,
});

/// Opens the store in a browser, UNENCRYPTED: drift's web database
/// (`WasmDatabase.open`, drift.simonbinder.eu/platforms/web, read
/// 2026-12-04) over the `sqlite3.wasm` at [sqlite3Uri], hosted by the
/// drift worker at [driftWorkerUri]. Both files come from the drift
/// release matching the resolved drift version ("You should download
/// compatible versions of `sqlite3.wasm` and `drift_worker.js` from the
/// same drift release", same page).
///
/// The schema, DAO and search are the FhirAntDb ones, unchanged. Only how
/// the bytes are kept differs from [openStoreFile] on a device:
///
/// - No cipher. `sqlite3.wasm` is plain SQLite; a `PRAGMA key` would parse
///   and do nothing. An encrypted wasm build exists (`sqlite3mc.wasm`,
///   "experimental" in package:sqlite3 2.6.0's changelog), but the key has
///   to be set inside drift's worker, which the released worker has no
///   hook for, and a browser has no hardware key store to keep it in. The
///   name says so: this is for fake data only.
/// - No journal or sync settings: drift's web file systems (OPFS,
///   IndexedDB) are not the files `storeJournalMode` and
///   `storeSynchronous` describe.
/// - One connection, in the worker: no second writer to wait for.
///
/// Returns the executor for `FhirAntDb(...)` and how the data is kept.
Future<({QueryExecutor executor, WebStoreStorage storage})>
    openUnencryptedWebStore(
  String databaseName, {
  required Uri sqlite3Uri,
  required Uri driftWorkerUri,
}) async {
  final result = await WasmDatabase.open(
    databaseName: databaseName,
    sqlite3Uri: sqlite3Uri,
    driftWorkerUri: driftWorkerUri,
  );
  return (
    executor: result.resolvedExecutor,
    storage: (
      implementation: result.chosenImplementation.name,
      missingFeatures: {for (final f in result.missingFeatures) f.name},
    ),
  );
}

/// Deletes the web store [databaseName] from every browser storage drift
/// finds it in (`WasmDatabase.probe`, then `deleteDatabase` for each
/// match). The store must be closed first.
Future<void> deleteWebStore(
  String databaseName, {
  required Uri sqlite3Uri,
  required Uri driftWorkerUri,
}) async {
  final probe = await WasmDatabase.probe(
    sqlite3Uri: sqlite3Uri,
    driftWorkerUri: driftWorkerUri,
    databaseName: databaseName,
  );
  for (final existing in probe.existingDatabases) {
    if (existing.$2 == databaseName) await probe.deleteDatabase(existing);
  }
}
