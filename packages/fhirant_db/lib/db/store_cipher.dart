// How a store is opened: on a device `applyStoreCipher` and
// `openStoreFile` (store_files_io.dart), an encrypted file; in a browser
// `openUnencryptedWebStore` (store_files_web.dart), drift's web database,
// which has no cipher. The native file is the default, so analysis sees
// the device API; web code imports `package:fhirant_db/web.dart`.
export 'package:fhirant_db/db/store_files_io.dart'
    if (dart.library.js_interop) 'package:fhirant_db/db/store_files_web.dart';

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
