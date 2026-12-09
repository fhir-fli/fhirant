import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random, min;

import 'package:drift/drift.dart';
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_db/fhir_r4_db.dart';
import 'package:fhirant_db/db/field_stamps.dart';
import 'package:fhirant_db/db/server_types.dart';
import 'package:fhirant_db/db/spec_tag.dart';
import 'package:fhirant_db/db/store_cipher.dart';
import 'package:sqlite3/sqlite3.dart' show Database, sqlite3;

/// FHIR ANT server database.
///
/// Whether a backup's row may be restored: the table it is in and the
/// stored resource's JSON. See [FhirAntDb.restoreEncrypted].
typedef BackupRowCheck = Future<bool> Function(String table, String resource);

/// Extends [FhirDb] (from fhir_r4_db) to reuse all FHIR CRUD, search, history,
/// and search parameter indexing logic. Adds server-specific functionality:
/// Users, ExportJobs, and Logs tables (managed via raw SQL).
class FhirAntDb extends FhirDb {
  FhirAntDb(super.e) {
    // Server uses integer version IDs (1, 2, 3, ...).
    fhirDao.versionIdAsTime = false;
    // The specification tag is the server's to write (spec_tag.dart).
    fhirDao.serverOwnedTags = {'$specTagSystem|$specTagCode'};
  }

  @override
  int get schemaVersion => 39;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll(); // Creates FhirDb's 14 tables
          await _createUsersTable();
          await _createExportJobsTable();
          await _createAuthorizationCodesTable();
          await _createRevokedTokensTable();
          await _createOAuthClientsTable();
          await _createSpecLoadsTable();
          await _createSyncTables();
          await _createSyncLeaseTable();
          await _createBackendServiceTables();
          await _createAuditForwardingTables();
          await _createSyncClockTable();
          await _createDeviceInvitationsTable();
          await _createDefinitionGenerationTable();
          await _createDeviceLogRelayTable();
          await _createHistoryOrderIndexes();
          await createValueIndexes();
        },
        // fhir_db's beforeOpen, wired here again because overriding
        // `migration` replaces it wholesale. It runs ANALYZE when the
        // database has no planner statistics (without it the planner
        // guessed, and on a 5 GB database chose the primary key for a
        // reference lookup whose leading column matched 2.9 million rows),
        // then the store's setup, before any request: done at first use, a
        // search and a transaction Bundle sent together just after Start
        // froze the phone's server 8 of 8 times
        // (tool/server_hang_2026-12-05).
        beforeOpen: prepareStore,
        onUpgrade: (m, from, to) async {
          if (from < 2) {
            await _createUsersTable();
          }
          if (from < 3) {
            await _createExportJobsTable();
          }
          if (from < 4) {
            await customStatement(
              'ALTER TABLE export_jobs ADD COLUMN group_id TEXT',
            );
          }
          if (from < 5) {
            await customStatement(
              'ALTER TABLE export_jobs ADD COLUMN type_filters TEXT',
            );
          }
          if (from < 6) {
            await customStatement('ALTER TABLE users ADD COLUMN scopes TEXT');
          }
          if (from < 7) {
            // FhirDb tables that didn't exist in schema version ≤6
            await m.createTable(syncResources);
            await m.createTable(canonicalResources);
            await m.createTable(generalStorage);
            await createValueIndexes();
          }
          if (from < 8) {
            await _createAuthorizationCodesTable();
          }
          if (from < 9) {
            await _createRevokedTokensTable();
          }
          if (from < 10) {
            await customStatement(
              'ALTER TABLE users ADD COLUMN failed_login_count '
              'INTEGER NOT NULL DEFAULT 0',
            );
            await customStatement(
              'ALTER TABLE users ADD COLUMN locked_until INTEGER',
            );
          }
          if (from < 11) {
            // Make referenceValue nullable for identifier-only references
            await customStatement(
              'CREATE TABLE reference_search_parameters_new ( '
              'resource_type TEXT NOT NULL, '
              'id TEXT NOT NULL, '
              'last_updated INTEGER NOT NULL, '
              'search_path TEXT NOT NULL, '
              "search_name TEXT NOT NULL DEFAULT '', "
              'param_index INTEGER NOT NULL, '
              'reference_value TEXT, '
              'reference_resource_type TEXT, '
              'reference_id_part TEXT, '
              'reference_version TEXT, '
              'reference_base_url TEXT, '
              'identifier_system TEXT, '
              'identifier_value TEXT, '
              'PRIMARY KEY (resource_type, id, search_path, param_index) '
              ')',
            );
            await customStatement(
              'INSERT INTO reference_search_parameters_new '
              'SELECT * FROM reference_search_parameters',
            );
            await customStatement(
              'DROP TABLE reference_search_parameters',
            );
            await customStatement(
              'ALTER TABLE reference_search_parameters_new '
              'RENAME TO reference_search_parameters',
            );
          }
          if (from < 12) {
            // Add versionId column to resources_history with new primary key.
            await customStatement(
              'CREATE TABLE resources_history_new ( '
              'resource_type TEXT NOT NULL, '
              'id TEXT NOT NULL, '
              'version_id TEXT NOT NULL, '
              'resource TEXT NOT NULL, '
              'last_updated INTEGER NOT NULL, '
              'PRIMARY KEY (resource_type, id, version_id) '
              ')',
            );
            await customStatement(
              'INSERT OR IGNORE INTO resources_history_new '
              '(resource_type, id, version_id, resource, last_updated) '
              'SELECT resource_type, id, '
              'COALESCE('
              r"json_extract(resource, '$.meta.versionId'), "
              'CAST(last_updated AS TEXT) '
              '), '
              'resource, last_updated '
              'FROM resources_history',
            );
            await customStatement('DROP TABLE resources_history');
            await customStatement(
              'ALTER TABLE resources_history_new '
              'RENAME TO resources_history',
            );
          }
          if (from < 13) {
            // Convert lastUpdated from seconds to milliseconds.
            const tables = [
              'resources',
              'resources_history',
              'string_search_parameters',
              'token_search_parameters',
              'reference_search_parameters',
              'date_search_parameters',
              'number_search_parameters',
              'quantity_search_parameters',
              'uri_search_parameters',
              'composite_search_parameters',
              'special_search_parameters',
              'sync_resources',
            ];
            for (final table in tables) {
              await customStatement(
                'UPDATE $table SET last_updated = last_updated * 1000',
              );
            }
          }
          if (from < 14) {
            // fhir_r4_db schema 7: the search index is derived data and its
            // extraction changed under this version (dates as [low, high)
            // ranges at their own precision, Period and Timing indexed,
            // quantities with low/high, exact and normalized string values,
            // contained resources under `#Type`, composites, `near`). Every
            // row is re-extracted from the stored resources; the value
            // indexes and planner statistics are rebuilt at the end. Paged,
            // so the 5 GB MIMIC load takes 467s and bounded memory.
            // Re-extracted below, once, by the schema-18 step.
          }
          if (from < 15) {
            // fhir_r4_db schema 8: partial indexes on id for contained rows,
            // so re-saving a container deletes its contained rows through an
            // index instead of scanning every index table (measured 4× on
            // the save path, fhir_r4_db 2026-09-06). Created below by the
            // schema-18 rebuild, on the tables in their current shape.
          }
          if (from < 16) {
            // The patient an account is about, set by an administrator at
            // registration. The SERVER puts it in the token's `patient`
            // claim; until this column existed the login body did, so any
            // caller with patient/ scopes chose its own compartment
            // (REVIEW-2026-09-06 finding 6).
            // Guarded: a database created at the current schema and stamped
            // back (the upgrade tests do this) already has the column, and
            // ALTER TABLE ADD COLUMN on an existing column is an error.
            final columns =
                await customSelect('PRAGMA table_info(users)').get();
            if (!columns.any((c) => c.read<String>('name') == 'patient_id')) {
              await customStatement(
                'ALTER TABLE users ADD COLUMN patient_id TEXT',
              );
            }
            // The redirect_uri first seen for each OAuth client_id, so a
            // later authorize request naming the same client and a different
            // redirect is refused (finding 10: there was no client registry,
            // so an authorization code could be sent anywhere).
            await _createOAuthClientsTable();
          }
          if (from < 17) {
            // fhir_r4_db schema 9: Address and ContactPoint string rows
            // moved onto the whole-value param_index convention `_sort`
            // relies on, so the search index is re-extracted from the
            // stored resources (derived data, as the schema-14 step did).
            // Re-extracted below, once, by the schema-18 step.
          }
          if (from < 18) {
            // fhir_r4_db schema 10 (REVIEW-2026-09-06 §4): the index tables
            // lose search_path and their five-column key, the single-column
            // value indexes give way to covering composites, and resources
            // gains (resource_type, last_updated). The tables are dropped
            // and re-extracted in the new shape; this one rebuild also
            // serves the 14 and 17 steps.
            await dropLegacyValueIndexes();
            // Not the uploaded SearchParameters: the store is still opening
            // (fhir_db.rebuildSearchIndex); a \$reindex after the upgrade adds
            // their rows.
            await rebuildSearchIndex(includeUploaded: false);
          }
          if (from < 19) {
            // fhir_r4_db schema 11: open number and quantity bounds are
            // stored as ±infinity, so each prefix is one index range.
            await storeOpenBoundsAsInfinity();
          }
          if (from < 20) {
            // fhir_r4_db schema 12: the same for open date bounds and the
            // composite table's slots.
            await storeOpenDateBoundsAsSentinels();
          }
          if (from < 21) {
            // fhir_r4_db schema 13: the tombstone flag is a column of
            // resources_history, back-filled from the tombstone JSON
            // (REVIEW-2026-09-08 row 36).
            await addHistoryDeletedColumn();
          }
          if (from < 22) {
            // The `logs` table was created on every store and never written
            // (REVIEW-2026-09-08 row 38); the log is a file, and the audit
            // trail is AuditEvent.
            await customStatement('DROP TABLE IF EXISTS logs');
          }
          if (from < 23) {
            // fhir_r4_db schema 14: the current version is stored once, in
            // `resources`; history keeps superseded versions and tombstones
            // (REVIEW-2026-09-06 §4.5: 1.07 GB of the 6.21 GB MIMIC store
            // was the second copy).
            await moveCurrentVersionsOutOfHistory();
          }
          if (from < 24) {
            // The key an export job's files are encrypted under
            // (REVIEW-2026-09-17 A8). Jobs from before have none and their
            // files were written in the clear; they expire within a day.
            // An upgrade from before schema 3 created the table whole above,
            // column included.
            final columns =
                await customSelect('PRAGMA table_info(export_jobs)').get();
            if (!columns.any((c) => c.read<String>('name') == 'file_key')) {
              await customStatement(
                'ALTER TABLE export_jobs ADD COLUMN file_key TEXT',
              );
            }
          }
          if (from < 25) {
            // The account's token generation: every token carries the
            // generation it was issued under, and one from an earlier
            // generation is refused. Bumped on a password, role, scope or
            // activation change so that every session from before it ends
            // (OWASP Session Management Cheat Sheet, "Renew the Session ID
            // After Any Privilege Level Change"; fhirant REVIEW-2026-09-17
            // A14). A counter, not an instant: a token issued in the same
            // second as the change would be on the wrong side of a
            // timestamp. A fresh store creates the column above.
            final columns =
                await customSelect('PRAGMA table_info(users)').get();
            if (!columns
                .any((c) => c.read<String>('name') == 'token_generation')) {
              await customStatement(
                'ALTER TABLE users ADD COLUMN token_generation INTEGER NOT '
                'NULL DEFAULT 0',
              );
            }
          }
          if (from < 26) {
            // fhir_db schema 15: one `<param>:of-type` token row per
            // Identifier.type.coding (R4B search.html 3.1.1.4.10), which
            // only a re-extraction writes for resources already stored.
            // fhir_db's own step does this; this override has to repeat it.
            await rebuildSearchIndex(includeUploaded: false);
          }
          if (from < 27) {
            // Which specification files the loader has finished, so a file
            // added to a later release is loaded into a store that already
            // holds the others. The loader used to skip everything once
            // any CodeSystem was held, so stores from before 2026-09-18
            // never received fhirant-operations.ndjson (fhirant
            // REVIEW-2026-10-06 finding 12). An upgraded store starts with
            // no rows here: every file is checked once, line by line, and
            // only what is missing is written.
            await _createSpecLoadsTable();
          }
          if (from < 28) {
            // An account waiting for its owner to set a password, and the
            // password the owner sent (OWASP ASVS 5.0.0 V6.4.1, V6.4.6;
            // [awaitOwner]). Guarded, as token_generation is: a fresh store
            // creates the columns.
            final columns =
                (await customSelect('PRAGMA table_info(users)').get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            for (final column in _ownerClaimColumns.entries) {
              if (!columns.contains(column.key)) {
                await customStatement(
                  'ALTER TABLE users ADD COLUMN ${column.key} ${column.value}',
                );
              }
            }
            // The account's token generation when a code was issued: a
            // code from before a password, role, scope or activation change
            // opens no session ([createAuthorizationCode]).
            final codeColumns =
                (await customSelect('PRAGMA table_info(authorization_codes)')
                        .get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            if (!codeColumns.contains('token_generation')) {
              await customStatement(
                'ALTER TABLE authorization_codes ADD COLUMN token_generation '
                'INTEGER NOT NULL DEFAULT 0',
              );
            }
          }
          if (from < 29) {
            // What `$sync` remembers about each peer server: where its last
            // pull stopped on each side, and per resource the versions the
            // two sides last agreed on ([syncPair]).
            await _createSyncTables();
          }
          if (from < 30) {
            await _createHistoryOrderIndexes();
          }
          if (from < 31) {
            // Each account's own random name, which a token carries as
            // `sub` ([User.accountKey]). Every token from before it names
            // its account by id only, and is refused: everyone signs in
            // once more. Guarded, as token_generation is: a fresh store
            // creates the column.
            final columns =
                (await customSelect('PRAGMA table_info(users)').get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            if (!columns.contains('account_key')) {
              await customStatement(
                'ALTER TABLE users ADD COLUMN account_key TEXT',
              );
            }
            await customStatement(
              'UPDATE users SET account_key = $_newAccountKeySql '
              'WHERE account_key IS NULL',
            );
            await _createAccountKeyIndex();
          }
          if (from < 32) {
            // An app is registered by an administrator, with every address
            // it may be sent back to (OWASP ASVS 5.0.0 V10.4.1: "a
            // client-specific allowlist of pre-registered URIs"); a
            // client_id is no longer pinned on its first sign-in. The pins
            // taken so far become registrations with that one address.
            // Guarded: a store created between 16 and 32 by this code
            // already has the new shape.
            await _createOAuthClientsTable();
            final columns =
                (await customSelect('PRAGMA table_info(oauth_clients)').get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            if (columns.contains('redirect_uri')) {
              await customStatement(
                'INSERT OR IGNORE INTO oauth_client_redirects '
                '(client_id, redirect_uri) '
                'SELECT client_id, redirect_uri FROM oauth_clients',
              );
              await customStatement(
                'ALTER TABLE oauth_clients DROP COLUMN redirect_uri',
              );
            }
            if (!columns.contains('name')) {
              await customStatement(
                'ALTER TABLE oauth_clients ADD COLUMN name TEXT NOT NULL '
                "DEFAULT ''",
              );
            }
          }
          if (from < 33) {
            // One `$sync` at a time across every process and isolate on
            // the store: the phone's Administration screen and the server
            // each run their own pipeline.
            await _createSyncLeaseTable();
          }
          if (from < 34) {
            // Apps that sign in as themselves (SMART Backend Services): a
            // registered public key set and the system scopes they may
            // hold. And this device's own identity and the forwarding of
            // its access log to a site server.
            final columns =
                (await customSelect('PRAGMA table_info(oauth_clients)').get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            for (final column in _backendServiceColumns) {
              if (!columns.contains(column)) {
                await customStatement(
                  'ALTER TABLE oauth_clients ADD COLUMN $column TEXT',
                );
              }
            }
            await _createBackendServiceTables();
            await _createAuditForwardingTables();
            // The AuditEvents already held, in the order they were written
            // as near as the store can tell. Each was written by this
            // store's own audit trail before it named its device
            // (`written_here_unnamed`): the forwarder names this device in
            // the copy it sends, or the site refuses them and they are
            // never sent (review 2026-12-06).
            await customStatement(
              'INSERT INTO audit_outbox (id, written_here_unnamed) '
              'SELECT id, 1 FROM resources '
              "WHERE resource_type = 'AuditEvent' ORDER BY last_updated, id",
            );
          }
          if (from < 35) {
            // A phone registered at a site as a device ([OAuthClient.device]):
            // it may hold every record, never the server's own authority.
            final columns =
                (await customSelect('PRAGMA table_info(oauth_clients)').get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            if (!columns.contains('device')) {
              await customStatement(
                'ALTER TABLE oauth_clients ADD COLUMN device INTEGER NOT NULL '
                'DEFAULT 0',
              );
            }
          }
          if (from < 36) {
            // The clock of the field stamps (field_stamps.dart).
            await _createSyncClockTable();
          }
          if (from < 37) {
            // One-time codes that let a phone register itself
            // (device_invitations).
            await _createDeviceInvitationsTable();
          }
          if (from < 38) {
            // A count that moves whenever a StructureDefinition is
            // written (definition_generation).
            await _createDefinitionGenerationTable();
          }
          if (from < 39) {
            // An app that passes on other devices' access logs
            // ([OAuthClient.auditForwarder]).
            final columns =
                (await customSelect('PRAGMA table_info(oauth_clients)').get())
                    .map((c) => c.read<String>('name'))
                    .toSet();
            if (!columns.contains('audit_forwarder')) {
              await customStatement(
                'ALTER TABLE oauth_clients ADD COLUMN audit_forwarder INTEGER '
                'NOT NULL DEFAULT 0',
              );
            }
            // Whether this server passes its phones' logs on
            // ([relaysDeviceLogs]), from the phones registered now.
            await _createDeviceLogRelayTable();
            await customStatement(
              'INSERT OR IGNORE INTO device_log_relay (id) '
              'SELECT 1 FROM oauth_clients WHERE device != 0 LIMIT 1',
            );
          }
        },
      );

  /// This store's hybrid logical clock and its id, for the field stamps a
  /// sync compares (field_stamps.dart). Schema 36. One row, made at the
  /// first save. Not in a backup ([deviceOnlyTables]): a restored copy is
  /// another store, with an id and a clock of its own.
  Future<void> _createSyncClockTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_clock (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        node TEXT NOT NULL,
        l INTEGER NOT NULL,
        c INTEGER NOT NULL
      )
    ''');
  }

  /// One-time codes an administrator makes so one phone can register
  /// itself as a device of this site (`POST /auth/register-device`).
  /// Schema 37. Only a SHA-256 of each code is kept. Not in a backup
  /// ([deviceOnlyTables]): a code is for the minutes after it is shown.
  Future<void> _createDeviceInvitationsTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS device_invitations (
        code_hash TEXT NOT NULL PRIMARY KEY,
        name TEXT NOT NULL,
        system_scopes TEXT NOT NULL,
        expires INTEGER NOT NULL
      )
    ''');
  }

  /// A count that moves on every write of a StructureDefinition: insert,
  /// update or delete of its row in `resources`, by any path (a save, a
  /// Bundle, a purge, a restore) and through any connection to the store
  /// file. Schema 38. A server keeps every StructureDefinition decoded in
  /// memory, as the HL7 Java validator's context does (ContextUtilities
  /// `allStructures`, org.hl7.fhir.core), and reads them again only when
  /// this has moved ([structureDefinitionGeneration]): read and decoded on
  /// every ask, one AuditEvent took 18.7 minutes to validate (fhirant
  /// tool/audit_feed_speed_2026-12-08). Not in a backup
  /// ([deviceOnlyTables]): a restore's own writes move it.
  /// One row once a phone has been registered here as a device
  /// ([relaysDeviceLogs]). Kept when the phone is removed: its access-log
  /// records may still wait to go on to the cloud server. Not in a backup
  /// ([deviceOnlyTables]); a restored store with phones registered
  /// relays from its registrations.
  Future<void> _createDeviceLogRelayTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS device_log_relay (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        since INTEGER NOT NULL DEFAULT (strftime('%s', 'now'))
      )
    ''');
  }

  Future<void> _createDefinitionGenerationTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS definition_generation (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        n INTEGER NOT NULL
      )
    ''');
    await customStatement(
      'INSERT OR IGNORE INTO definition_generation (id, n) VALUES (1, 0)',
    );
    for (final (event, row) in [
      ('INSERT', 'NEW'),
      ('UPDATE', 'NEW'),
      ('DELETE', 'OLD'),
    ]) {
      final when = event == 'UPDATE'
          ? "NEW.resource_type = 'StructureDefinition' "
              "OR OLD.resource_type = 'StructureDefinition'"
          : "$row.resource_type = 'StructureDefinition'";
      await customStatement('''
        CREATE TRIGGER IF NOT EXISTS definition_generation_${event.toLowerCase()}
        AFTER $event ON resources WHEN $when
        BEGIN
          UPDATE definition_generation SET n = n + 1 WHERE id = 1;
        END
      ''');
    }
  }

  /// The count [_createDefinitionGenerationTable] keeps: a different
  /// number means a StructureDefinition was written since it was read.
  Future<int> structureDefinitionGeneration() async {
    final row = await customSelect(
      'SELECT n FROM definition_generation WHERE id = 1',
    ).getSingle();
    return row.read<int>('n');
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Schema creation helpers
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> _createUsersTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS users (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        username TEXT NOT NULL UNIQUE CHECK(length(username) >= 3 AND length(username) <= 100),
        password_hash TEXT NOT NULL,
        salt TEXT NOT NULL,
        role TEXT NOT NULL DEFAULT 'clinician',
        active INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL DEFAULT (strftime('%s', 'now')),
        last_login INTEGER,
        scopes TEXT,
        failed_login_count INTEGER NOT NULL DEFAULT 0,
        locked_until INTEGER,
        patient_id TEXT,
        token_generation INTEGER NOT NULL DEFAULT 0,
        awaiting_owner_until INTEGER,
        claim_password_hash TEXT,
        claim_salt TEXT,
        claim_code TEXT,
        account_key TEXT NOT NULL DEFAULT ($_newAccountKeySql)
      )
    ''');
    await _createAccountKeyIndex();
  }

  /// 128 bits from SQLite's `randomblob`, as 32 hex digits. SQLite seeds its
  /// generator from the operating system (sqlite.org/c3ref/randomness.html).
  /// The key needs to be unique, not secret: the token that carries it is
  /// signed.
  static const _newAccountKeySql = 'lower(hex(randomblob(16)))';

  Future<void> _createAccountKeyIndex() => customStatement(
        'CREATE UNIQUE INDEX IF NOT EXISTS idx_users_account_key '
        'ON users (account_key)',
      );

  /// One row per app an administrator registered (`oauth_clients`: its
  /// client_id, a name for people, when it was registered), and one per
  /// address it may be sent back to after sign-in
  /// (`oauth_client_redirects`). fhirant has no dynamic client
  /// registration: an app not here gets no authorization code (OWASP ASVS
  /// 5.0.0 V10.4.1, V3.7.2). Until schema 32 a client_id was pinned to the
  /// first address it signed in with, whatever that was.
  Future<void> _createOAuthClientsTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS oauth_clients (
        client_id TEXT NOT NULL PRIMARY KEY,
        first_seen INTEGER NOT NULL DEFAULT (strftime('%s', 'now')),
        name TEXT NOT NULL DEFAULT '',
        jwks TEXT,
        jwks_uri TEXT,
        system_scopes TEXT,
        device INTEGER NOT NULL DEFAULT 0,
        audit_forwarder INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS oauth_client_redirects (
        client_id TEXT NOT NULL,
        redirect_uri TEXT NOT NULL,
        PRIMARY KEY (client_id, redirect_uri)
      )
    ''');
  }

  /// The columns schema 34 added to `oauth_clients`, in the order a fresh
  /// store creates them, so a backup's `SELECT *` lines up either way.
  static const _backendServiceColumns = ['jwks', 'jwks_uri', 'system_scopes'];

  /// The `jti` of every client assertion accepted at the token endpoint,
  /// kept until its `exp` (schema 34). SMART App Launch 2.2,
  /// client-confidential-asymmetric.html, "Signature Verification"
  /// (hl7.org, read 2026-12-06): the server must check that the `jti` was
  /// not seen before for the same `iss`.
  Future<void> _createBackendServiceTables() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS client_assertion_jtis (
        client_id TEXT NOT NULL,
        jti TEXT NOT NULL,
        expires INTEGER NOT NULL,
        PRIMARY KEY (client_id, jti)
      )
    ''');
  }

  /// This device's own identity as an app of a site server
  /// (`device_identity`: its client_id and private key, made once), and
  /// where its access log goes and how far it has got there
  /// (`audit_forwarding`). Schema 34. Neither travels in a backup
  /// ([deviceOnlyTables]): a restored copy on another phone is another
  /// device, and must not sign as this one.
  Future<void> _createAuditForwardingTables() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS device_identity (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        client_id TEXT NOT NULL,
        private_jwk TEXT NOT NULL,
        created INTEGER NOT NULL DEFAULT (strftime('%s', 'now'))
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS audit_forwarding (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        site TEXT NOT NULL,
        site_certificate TEXT,
        sent_through INTEGER NOT NULL DEFAULT 0,
        last_attempt INTEGER,
        last_success INTEGER,
        last_error TEXT,
        busy_until INTEGER
      )
    ''');
    // The order AuditEvents were written in, as a count that only goes up
    // (AUTOINCREMENT: SQLite never reuses a number, sqlite.org/autoinc.html).
    // The place the forwarder keeps is a number here. A time was not a
    // place: `last_updated` is in milliseconds and the store's clock in
    // microseconds, so once a phone's clock was set back every later
    // record shared one millisecond, and a record whose random id sorted
    // before the saved one was never sent (review 2026-12-06: 12, 14 and
    // 23 of 45 reached the site). CouchDB's change feed keeps its place
    // the same way, by counting (docs.couchdb.org, `_changes`, `since`).
    // A trigger fills it, so every write path counts: the audit queue,
    // a Bundle, a restore. A new version of an AuditEvent takes a new
    // number in place of its old one.
    await customStatement('''
      CREATE TABLE IF NOT EXISTS audit_outbox (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL,
        written_here_unnamed INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await customStatement(
      'CREATE INDEX IF NOT EXISTS audit_outbox_id ON audit_outbox (id)',
    );
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS audit_outbox_insert
      AFTER INSERT ON resources WHEN NEW.resource_type = 'AuditEvent'
      BEGIN
        INSERT INTO audit_outbox (id) VALUES (NEW.id);
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS audit_outbox_update
      AFTER UPDATE OF resource ON resources
      WHEN NEW.resource_type = 'AuditEvent' AND NEW.resource IS NOT OLD.resource
      BEGIN
        DELETE FROM audit_outbox WHERE id = NEW.id;
        INSERT INTO audit_outbox (id) VALUES (NEW.id);
      END
    ''');
  }

  Future<void> _createExportJobsTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS export_jobs (
        job_id TEXT NOT NULL PRIMARY KEY,
        status TEXT NOT NULL DEFAULT 'pending',
        request_url TEXT NOT NULL,
        transaction_time INTEGER NOT NULL,
        created_at INTEGER NOT NULL DEFAULT (strftime('%s', 'now')),
        completed_at INTEGER,
        output_json TEXT,
        error_json TEXT,
        resource_types TEXT,
        since INTEGER,
        export_level TEXT NOT NULL,
        patient_id TEXT,
        group_id TEXT,
        type_filters TEXT,
        requested_by TEXT,
        file_key TEXT
      )
    ''');
  }

  Future<void> _createAuthorizationCodesTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS authorization_codes (
        code TEXT NOT NULL PRIMARY KEY,
        client_id TEXT NOT NULL,
        user_id INTEGER NOT NULL,
        redirect_uri TEXT NOT NULL,
        scope TEXT NOT NULL DEFAULT '',
        code_challenge TEXT,
        code_challenge_method TEXT,
        expires_at INTEGER NOT NULL,
        used INTEGER NOT NULL DEFAULT 0,
        token_generation INTEGER NOT NULL DEFAULT 0,
        FOREIGN KEY (user_id) REFERENCES users(id)
      )
    ''');
  }

  /// One row per specification file the loader has finished
  /// ([markSpecFileLoaded]); see the schema-27 step.
  Future<void> _createSpecLoadsTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS spec_loads (
        file TEXT NOT NULL PRIMARY KEY,
        loaded_at INTEGER NOT NULL DEFAULT (strftime('%s', 'now'))
      )
    ''');
  }

  /// The `$sync` bookkeeping (schema 29). `sync_peers`: per peer server,
  /// the `_since` to ask each side's history from next time, as that side's
  /// own clock wrote it. `sync_pairs`: per peer and resource, the version on
  /// each side that the last sync left them at; the base a later sync
  /// compares each side's changes against. The resource is one
  /// `resource_key` (`Patient/123`), not `resource_type` + `id` columns:
  /// [restoreEncrypted] treats a table with those two columns as part of
  /// the FHIR record.
  /// The order of type and system history (newest first, ties broken by
  /// version, type and id) as an index on each half of the versions, so a
  /// page is a merge of two index scans and the rows of that page alone.
  /// Without them each page sorted every version the store holds: 3.8-5.5 s
  /// a page of 500 on the 929,047 versions of MIMIC-IV, 5-191 ms with them,
  /// the same rows (measured 2026-11-20,
  /// fhirant_server/tool/sync_cost_2026-11-20/history_keyed.dart).
  Future<void> _createHistoryOrderIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_resources_history_order ON '
      'resources_history (last_updated, version_id, resource_type, id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_resources_order ON '
      'resources (last_updated, version_id, resource_type, id)',
    );
  }

  Future<void> _createSyncTables() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_peers (
        peer TEXT NOT NULL PRIMARY KEY,
        remote_since TEXT,
        local_since TEXT,
        last_run INTEGER
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_pairs (
        peer TEXT NOT NULL,
        resource_key TEXT NOT NULL,
        local_version TEXT,
        remote_version TEXT,
        PRIMARY KEY (peer, resource_key)
      )
    ''');
  }

  /// Which `$sync` runs now (schema 33): one row at most, the holder's own
  /// random name, the peer, and when it started and last showed it was
  /// alive, in seconds since 1970 by this device's clock. Every process and
  /// isolate on the store runs its own pipeline (the phone's Administration
  /// screen builds one, the server or its foreground service another), so
  /// a flag held in memory leaves each blind to the other's sync. Not
  /// carried by a backup ([restoreEncrypted] skips it): a lease names a run
  /// on the device that took it.
  Future<void> _createSyncLeaseTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_lease (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        holder TEXT NOT NULL,
        peer TEXT NOT NULL,
        started INTEGER NOT NULL,
        heartbeat INTEGER NOT NULL
      )
    ''');
  }

  /// Tables whose rows a backup does not carry and a restore leaves alone:
  /// what they hold describes the device that wrote them, not the record
  /// or the server's accounts. The search parameter indexer's lease
  /// (fhir_db 0.16) names a run on the device that wrote the backup; a
  /// copied one would read as a run here.
  static const Set<String> deviceOnlyTables = {
    'sync_lease',
    'sync_clock',
    'device_identity',
    'audit_forwarding',
    'audit_outbox',
    'client_assertion_jtis',
    'device_invitations',
    'definition_generation',
    'device_log_relay',
    SearchParameterIndexing.leaseTable,
  };

  /// Takes the `$sync` lease for [holder] syncing with [peer], unless
  /// another holder renewed it within [staleAfter]. Returns whether
  /// [holder] holds it now. One statement, so two claims cannot both win.
  Future<bool> claimSyncLease(
    String holder,
    String peer, {
    required Duration staleAfter,
  }) async {
    final n = await customUpdate(
      'INSERT INTO sync_lease (id, holder, peer, started, heartbeat) '
      "VALUES (1, ?, ?, strftime('%s', 'now'), strftime('%s', 'now')) "
      'ON CONFLICT(id) DO UPDATE SET holder = excluded.holder, '
      'peer = excluded.peer, started = excluded.started, '
      'heartbeat = excluded.heartbeat '
      "WHERE sync_lease.heartbeat < strftime('%s', 'now') - ?",
      variables: [
        Variable.withString(holder),
        Variable.withString(peer),
        Variable.withInt(staleAfter.inSeconds),
      ],
      updateKind: UpdateKind.update,
    );
    return n > 0;
  }

  /// Marks [holder]'s lease alive now. False when [holder] no longer holds
  /// it: another sync took it over as stale.
  Future<bool> renewSyncLease(String holder) async {
    final n = await customUpdate(
      "UPDATE sync_lease SET heartbeat = strftime('%s', 'now') "
      'WHERE id = 1 AND holder = ?',
      variables: [Variable.withString(holder)],
      updateKind: UpdateKind.update,
    );
    return n > 0;
  }

  /// Gives up [holder]'s lease; nothing when it holds none.
  Future<void> releaseSyncLease(String holder) async {
    await customStatement(
      'DELETE FROM sync_lease WHERE id = 1 AND holder = ?',
      [holder],
    );
  }

  /// The lease as it stands, or null when no sync holds it.
  Future<({String holder, String peer, DateTime started, DateTime heartbeat})?>
      syncLease() async {
    final row = await customSelect(
      'SELECT holder, peer, started, heartbeat FROM sync_lease WHERE id = 1',
    ).getSingleOrNull();
    if (row == null) return null;
    DateTime at(String c) =>
        DateTime.fromMillisecondsSinceEpoch(row.read<int>(c) * 1000);
    return (
      holder: row.read<String>('holder'),
      peer: row.read<String>('peer'),
      started: at('started'),
      heartbeat: at('heartbeat'),
    );
  }

  /// Every peer a `$sync` completed with, and when it last did.
  Future<List<({String peer, DateTime? lastRun})>> syncPeers() async {
    final rows = await customSelect(
      'SELECT peer, last_run FROM sync_peers ORDER BY last_run DESC, peer',
    ).get();
    return [
      for (final r in rows)
        (
          peer: r.read<String>('peer'),
          lastRun: r.read<int?>('last_run') == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  r.read<int>('last_run') * 1000,
                ),
        ),
    ];
  }

  /// Where the last completed `$sync` with [peer] left each side's history
  /// cursor, or null when none has completed.
  Future<({String? remoteSince, String? localSince})?> syncCursor(
    String peer,
  ) async {
    final row = await customSelect(
      'SELECT remote_since, local_since FROM sync_peers WHERE peer = ?',
      variables: [Variable.withString(peer)],
    ).getSingleOrNull();
    if (row == null) return null;
    return (
      remoteSince: row.read<String?>('remote_since'),
      localSince: row.read<String?>('local_since'),
    );
  }

  /// Records where a completed `$sync` with [peer] stopped on each side.
  Future<void> setSyncCursor(
    String peer, {
    required String? remoteSince,
    required String? localSince,
  }) async {
    await customStatement(
      'INSERT INTO sync_peers (peer, remote_since, local_since, last_run) '
      "VALUES (?, ?, ?, strftime('%s', 'now')) "
      'ON CONFLICT(peer) DO UPDATE SET remote_since = excluded.remote_since, '
      'local_since = excluded.local_since, last_run = excluded.last_run',
      [peer, remoteSince, localSince],
    );
  }

  /// The versions the last `$sync` with [peer] left [resourceKey]
  /// (`Type/id`) at on each side, or null when it has never been synced.
  Future<({String? local, String? remote})?> syncPair(
    String peer,
    String resourceKey,
  ) async {
    final row = await customSelect(
      'SELECT local_version, remote_version FROM sync_pairs '
      'WHERE peer = ? AND resource_key = ?',
      variables: [Variable.withString(peer), Variable.withString(resourceKey)],
    ).getSingleOrNull();
    if (row == null) return null;
    return (
      local: row.read<String?>('local_version'),
      remote: row.read<String?>('remote_version'),
    );
  }

  /// [syncPair] for each of [resourceKeys] in one query: the keys that
  /// were synced before, with their pairs; a key never synced is absent.
  /// At most 500 keys, the size of a sync's page.
  Future<Map<String, ({String? local, String? remote})>> syncPairs(
    String peer,
    List<String> resourceKeys,
  ) async {
    if (resourceKeys.isEmpty) return const {};
    if (resourceKeys.length > 500) {
      throw ArgumentError.value(
        resourceKeys.length,
        'resourceKeys',
        'at most 500',
      );
    }
    final rows = await customSelect(
      'SELECT resource_key, local_version, remote_version FROM sync_pairs '
      'WHERE peer = ? AND resource_key IN '
      '(${List.filled(resourceKeys.length, '?').join(', ')})',
      variables: [
        Variable.withString(peer),
        for (final k in resourceKeys) Variable.withString(k),
      ],
    ).get();
    return {
      for (final row in rows)
        row.read<String>('resource_key'): (
          local: row.read<String?>('local_version'),
          remote: row.read<String?>('remote_version'),
        ),
    };
  }

  /// Records the versions a `$sync` with [peer] left [resourceKey] at.
  Future<void> setSyncPair(
    String peer,
    String resourceKey, {
    required String? local,
    required String? remote,
  }) async {
    await customStatement(
      'INSERT INTO sync_pairs (peer, resource_key, local_version, '
      'remote_version) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(peer, resource_key) DO UPDATE SET '
      'local_version = excluded.local_version, '
      'remote_version = excluded.remote_version',
      [peer, resourceKey, local, remote],
    );
  }

  /// Whether the loader has finished the specification file [file] (its
  /// base name, as the loader names it).
  Future<bool> specFileLoaded(String file) async {
    final rows = await customSelect(
      'SELECT 1 FROM spec_loads WHERE file = ?',
      variables: [Variable.withString(file)],
    ).get();
    return rows.isNotEmpty;
  }

  /// Records that the loader finished [file]; a second call is ignored.
  Future<void> markSpecFileLoaded(String file) async {
    await customStatement(
      'INSERT OR IGNORE INTO spec_loads (file) VALUES (?)',
      [file],
    );
  }

  Future<void> _createRevokedTokensTable() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS revoked_tokens (
        token_hash TEXT NOT NULL PRIMARY KEY,
        revoked_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL
      )
    ''');
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Backup: the whole database as one passphrase-encrypted SQLite file
  // ──────────────────────────────────────────────────────────────────────────

  /// The cipher scheme every FHIRant database and backup is written with.
  static const String cipherScheme = storeCipherScheme;

  /// The tables this server keeps about itself rather than about patients:
  /// every table [_createUsersTable] and its neighbours create here, as
  /// opposed to the FHIR record fhir_db holds.
  static const serverStateTables = {
    'users',
    'oauth_clients',
    'oauth_client_redirects',
    'export_jobs',
    'authorization_codes',
    'spec_loads',
    'revoked_tokens',
    'sync_peers',
    'sync_pairs',
  };

  /// Writes every table of this database to [path] as a SQLite file
  /// encrypted under [passphrase], streamed by SQLite: `ATTACH … KEY` then
  /// `INSERT INTO bk.t SELECT * FROM main.t` per table, `user_version`
  /// carried across. No indexes: they are derived, [restoreEncrypted] reads
  /// the tables and never the indexes, and building them was half the time
  /// and all the memory (measured 2026-09-07 on the 6.98 GB MIMIC store:
  /// the table copies held 226 MB resident throughout, the index builds
  /// took the process to 707 MB and the file to 6.98 GB; without them the
  /// whole store is written in 41 s as a 4.08 GB file). A backup opened
  /// directly as a database gets its indexes from [createValueIndexes].
  ///
  /// This is the device-to-device path. The database is encrypted at rest
  /// under a key sealed in platform secure storage, which cannot travel; a
  /// passphrase is the only thing a replacement device can hold. The key is
  /// derived by the cipher (SQLCipher-4 scheme, PBKDF2-HMAC-SHA512 with its
  /// default iteration count) and the file opens as a database with it.
  ///
  /// The Bundle-in-JSON export this replaces was measured at 51.8 s and
  /// 548 MB of memory per 50 MB of resources (REVIEW-2026-09-06 finding
  /// 33), which does not reach a real store's size at all. `VACUUM INTO`
  /// was tried first: under sqlite3mc the copy keeps the SOURCE key, which
  /// is the point of not using it.
  ///
  /// [withoutTag] leaves every resource carrying that `meta.tag` out of the
  /// copy: its `resources` and `resources_history` rows, its rows in every
  /// index table and the rows of anything it contains (filed under `#Type`
  /// with the container's key as the id prefix), found through the `_tag`
  /// index rows. Left out at copy time rather than deleted afterwards: a
  /// delete leaves the pages in the file (measured 2026-09-08, the same
  /// 70.6 MB file either way). The server backs up without its
  /// specification load (4,212 tagged conformance resources); a restore
  /// into a fresh install reloads the specification from the bundle when it
  /// finds no CodeSystems (REVIEW-2026-09-06 §6.1).
  ///
  /// [path] must not exist. [passphrase] must not be empty.
  Future<void> copyEncrypted(
    String path,
    String passphrase, {
    fhir.Coding? withoutTag,
  }) async {
    if (passphrase.isEmpty) {
      throw ArgumentError.value(passphrase, 'passphrase', 'must not be empty');
    }
    if (File(path).existsSync()) {
      throw ArgumentError.value(path, 'path', 'already exists');
    }
    await _requireCipher();
    await _attachBackup(path, passphrase, storeCipherLegacy);
    try {
      final objects = await customSelect(
        "SELECT name, sql FROM main.sqlite_master WHERE type = 'table' "
        "AND sql IS NOT NULL AND name NOT LIKE 'sqlite_%' ORDER BY name",
      ).get();
      final keyed = withoutTag == null
          ? const <String>{}
          : await _collectTagged(withoutTag);
      for (final o in objects) {
        final name = o.read<String>('name');
        await customStatement(_schemaIn('bk', name, o.read<String>('sql')));
        // The table, not its rows: what it holds describes this device
        // (the restore leaves it alone), and `device_identity` holds this
        // device's private key, which must never leave it: a copy would
        // let whoever opens the backup sign in to a site as this phone.
        if (deviceOnlyTables.contains(name)) continue;
        await customStatement(
          'INSERT INTO bk."$name" SELECT * FROM main."$name" AS s'
          '${keyed.contains(name) ? ' WHERE $_notTaggedSql' : ''}',
        );
      }
      final version =
          await customSelect('PRAGMA main.user_version').getSingle();
      await customStatement(
        'PRAGMA bk.user_version = ${version.data.values.first}',
      );
    } finally {
      await customStatement('DROP TABLE IF EXISTS temp.$_taggedKeys');
      await customStatement('DETACH DATABASE bk');
    }
  }

  /// The temp table [_collectTagged] fills with the `Type/id` keys of the
  /// tagged resources.
  static const _taggedKeys = '_copy_without_tag';

  /// Row `s` of a keyed table is neither a tagged resource's own row nor a
  /// row of something a tagged resource contains (`#Type` rows whose id is
  /// `Type/id#contained`, the key up to the `#`).
  static const _notTaggedSql =
      "s.resource_type || '/' || s.id NOT IN (SELECT key FROM temp.$_taggedKeys) "
      "AND NOT (s.resource_type LIKE '#%' "
      "AND substr(s.id, 1, instr(s.id, '#') - 1) "
      'IN (SELECT key FROM temp.$_taggedKeys))';

  /// Fills [_taggedKeys] with the keys of every resource tagged [tag], read
  /// from `main`'s `_tag` index rows, and returns the names of the tables
  /// the filter applies to: those with `resource_type` and `id` columns.
  Future<Set<String>> _collectTagged(fhir.Coding tag) async {
    await customStatement('DROP TABLE IF EXISTS temp.$_taggedKeys');
    await customStatement(
      'CREATE TEMP TABLE $_taggedKeys (key TEXT PRIMARY KEY)',
    );
    await customStatement(
      "INSERT OR IGNORE INTO temp.$_taggedKeys SELECT resource_type || '/' || id "
      "FROM main.token_search_parameters WHERE search_name = '_tag' "
      'AND token_system = ? AND token_value = ?',
      [tag.system?.toString() ?? '', tag.code?.toString() ?? ''],
    );
    final tables = (await customSelect(
      "SELECT name FROM main.sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%'",
    ).get())
        .map((r) => r.read<String>('name'));
    final keyed = <String>{};
    for (final name in tables) {
      final columns =
          (await customSelect('PRAGMA main.table_info("$name")').get())
              .map((r) => r.read<String>('name'))
              .toSet();
      if (columns.contains('resource_type') && columns.contains('id')) {
        keyed.add(name);
      }
    }
    return keyed;
  }

  /// Merges the backup at [path], written by [copyEncrypted] under
  /// [passphrase], into this database.
  ///
  /// The backup's resources win: `resources` rows replace, history merges,
  /// the index rows of every restored resource (and of what it contained)
  /// are replaced by the backup's. Everything else (accounts, OAuth client
  /// pins, revoked tokens, export jobs, logs, sync and canonical stores) is
  /// merged with the local rows winning on a key clash, so restoring onto a
  /// device that already has accounts keeps them. On a replacement device
  /// every table is empty and the result is the backup, byte for byte.
  ///
  /// A backup written by an older schema is upgraded first, in place, by
  /// opening it as a [FhirAntDb]; one from a newer schema is refused
  /// ([BackupSchemaTooNew]). A wrong passphrase, or a file that is not a
  /// backup, is [BackupUnreadable]. Returns the number of resources
  /// restored.
  ///
  /// With [withServerState] false only the FHIR record comes in: the
  /// [serverStateTables] (accounts, OAuth client pins, authorization codes,
  /// revoked tokens, export jobs, specification loads) are left as they are.
  /// A server running with authentication off restores that way, since its
  /// caller proved nothing (fhirant REVIEW-2026-10-17, phone run: a backup
  /// restored over the network planted the administrator Secure mode then
  /// trusted).
  ///
  /// With [admit], every stored resource in the backup (each row of each
  /// table with a `resource` column: current versions, history less its
  /// tombstones, the sync and canonical stores) is passed to it, table name
  /// and JSON, before anything is merged; a row it answers false for is
  /// deleted from the file at [path] (and a current version's index rows
  /// with it), so it is not restored. The server scans the backup's files
  /// this way (fhirant REVIEW-2026-10-17, OWASP ASVS 5.0.0 V5.4.3); an
  /// exception from [admit] ends the restore with nothing written. The rows
  /// are read outside the merge's transaction: [admit] may wait on the
  /// network.
  Future<int> restoreEncrypted(
    String path,
    String passphrase, {
    bool withServerState = true,
    BackupRowCheck? admit,
  }) async {
    if (passphrase.isEmpty) {
      throw ArgumentError.value(passphrase, 'passphrase', 'must not be empty');
    }
    if (!File(path).existsSync()) {
      throw ArgumentError.value(path, 'path', 'does not exist');
    }
    await _requireCipher();
    // The passphrase and the schema version, read raw: drift stamps its own
    // version on open, so a newer backup would look current by then.
    // The file's `legacy` setting is found by opening it: [copyEncrypted]
    // writes [storeCipherLegacy], and before REVIEW-2026-09-17 R1 it wrote
    // whatever the source connection's default was, which was 0 for a store
    // opened without the setting. Measured 2026-09-17
    // (tool/review_2026-09-17/fix_r1/00d_format_matrix_mc.log): a file
    // written under one of the two does not open under the other.
    int? version;
    var legacy = storeCipherLegacy;
    Object? failure;
    for (final candidate in const [storeCipherLegacy, 0]) {
      try {
        final raw = sqlite3.open(path);
        try {
          _configureBackup(raw, passphrase, candidate);
          version =
              raw.select('PRAGMA user_version').first.values.first! as int;
          // `user_version` alone reads as 0 from a file the key does not
          // open; the schema read is what fails.
          raw.select('SELECT count(*) FROM sqlite_master');
          legacy = candidate;
          failure = null;
          break;
        } finally {
          raw.close();
        }
      } catch (e) {
        version = null;
        failure ??= e;
      }
    }
    if (version == null) {
      throw BackupUnreadable('$failure');
    }
    if (version > schemaVersion) {
      throw BackupSchemaTooNew(version, schemaVersion);
    }
    if (version < schemaVersion) {
      // Upgrade the backup to this schema, in place, before merging it.
      final backup = FhirAntDb(
        NativeDatabase(
          File(path),
          setup: (raw) => _configureBackup(raw, passphrase, legacy),
        ),
      );
      try {
        await backup.customSelect('PRAGMA user_version').getSingle();
      } finally {
        await backup.close();
      }
    }

    await _attachBackup(path, passphrase, legacy);
    try {
      if (admit != null) await _screenBackup(admit);
      final tables = (await customSelect(
        "SELECT name FROM main.sqlite_master WHERE type = 'table' "
        "AND name NOT LIKE 'sqlite_%'",
      ).get())
          .map((r) => r.read<String>('name'))
          .toSet();
      final backupTables = (await customSelect(
        "SELECT name FROM bk.sqlite_master WHERE type = 'table' "
        "AND name NOT LIKE 'sqlite_%'",
      ).get())
          .map((r) => r.read<String>('name'))
          .toSet();
      const searchTables = FhirDb.searchTableNames;
      final restored = await transaction(() async {
        // The restored resources' own index rows, and those of anything
        // they contain, go; the backup's come in their place.
        for (final table in searchTables) {
          if (!backupTables.contains(table)) continue;
          await customStatement(
            'DELETE FROM main."$table" WHERE (resource_type, id) IN '
            '(SELECT resource_type, id FROM bk.resources)',
          );
          await customStatement(
            'DELETE FROM main."$table" WHERE rowid IN ( '
            'SELECT x.rowid FROM main."$table" x JOIN bk.resources r '
            "ON x.id >= r.resource_type || '/' || r.id || '#' "
            r"AND x.id < r.resource_type || '/' || r.id || '$' "
            "WHERE x.resource_type LIKE '#%')",
          );
          await customStatement(
            'INSERT INTO main."$table" SELECT * FROM bk."$table"',
          );
        }
        // A resource this store already holds is restored THROUGH the
        // ordinary write: a new version whose content is the backup's, the
        // local current version moved to history, later saves counting on
        // from there. `INSERT OR REPLACE` used to overwrite a local v3 with
        // the backup's v1 (v3 gone, not in history), and the next saves,
        // counted v2 and v3 again, then upserted history by
        // (type, id, version) over the local rows (fhirant
        // REVIEW-2026-09-17 D1). The backup's index rows for these ids,
        // copied above, are replaced by the write's own extraction; its
        // history rows are added below where their versions are free.
        final held = await customSelect(
          'SELECT resource FROM bk.resources WHERE (resource_type, id) IN '
          '(SELECT resource_type, id FROM main.resources)',
        ).get();
        for (final row in held) {
          final restored =
              fhir.Resource.fromJsonString(row.read<String>('resource'));
          // A failed save throws with its cause and ends the restore; it
          // used to return null and be rethrown here without one.
          await saveResource(restored);
        }
        await customStatement(
          'INSERT OR IGNORE INTO main.resources SELECT * FROM bk.resources',
        );
        if (withServerState && backupTables.contains('users')) {
          await _mergeUsers();
        }
        for (final table in tables) {
          if (table == 'resources' ||
              table == 'users' ||
              searchTables.contains(table) ||
              !backupTables.contains(table) ||
              deviceOnlyTables.contains(table) ||
              (!withServerState && serverStateTables.contains(table))) {
            continue;
          }
          await customStatement(
            'INSERT OR IGNORE INTO main."$table" SELECT * FROM bk."$table"',
          );
        }
        final n = await customSelect('SELECT count(*) AS c FROM bk.resources')
            .getSingle();
        return n.read<int>('c');
      });
      // Every row: the connection's analysis_limit would make this the
      // approximate refresh, and a restore rewrote every table.
      await analyzeFully();
      return restored;
    } finally {
      await customStatement('DETACH DATABASE bk');
    }
  }

  /// Passes every row of every table in the attached backup `bk` that has a
  /// `resource` column, tombstones aside, to [admit], a page at a time, and
  /// deletes the rows it
  /// refuses. A refused current version (`resources`) takes its index rows,
  /// and those of what it contains, with it: the merge copies the backup's
  /// index rows wholesale.
  Future<void> _screenBackup(BackupRowCheck admit) async {
    const page = 500;
    final tables = (await customSelect(
      "SELECT name FROM bk.sqlite_master WHERE type = 'table' "
      "AND name NOT LIKE 'sqlite_%' ORDER BY name",
    ).get())
        .map((r) => r.read<String>('name'))
        .toList();
    for (final table in tables) {
      final columns =
          (await customSelect('PRAGMA bk.table_info("$table")').get())
              .map((r) => r.read<String>('name'))
              .toSet();
      if (!columns.contains('resource')) continue;
      final keyed = columns.contains('resource_type') && columns.contains('id');
      // A delete's tombstone (`deleted` set) is never read as a resource:
      // fhir_db's HistoryEntry.fromRow gives it no resource whatever its
      // JSON holds (fhir_dao.dart, 0.15.2), and that JSON is a skeleton that
      // need not parse (a Binary's has no contentType).
      final live = columns.contains('deleted') ? ' AND deleted = 0' : '';
      var after = 0;
      while (true) {
        final rows = await customSelect(
          'SELECT rowid AS r, resource'
          '${keyed ? ', resource_type, id' : ''} FROM bk."$table" '
          'WHERE rowid > ?$live ORDER BY rowid LIMIT $page',
          variables: [Variable.withInt(after)],
        ).get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          after = row.read<int>('r');
          if (await admit(table, row.read<String>('resource'))) continue;
          await customStatement(
            'DELETE FROM bk."$table" WHERE rowid = ?',
            [after],
          );
          if (table != 'resources') continue;
          final type = row.read<String>('resource_type');
          final id = row.read<String>('id');
          for (final index in FhirDb.searchTableNames) {
            if (!tables.contains(index)) continue;
            await customStatement(
              'DELETE FROM bk."$index" WHERE (resource_type = ? AND id = ?) '
              "OR (resource_type LIKE '#%' AND id >= ? AND id < ?)",
              [type, id, '$type/$id#', '$type/$id\$'],
            );
          }
        }
      }
    }
  }

  /// Configures [raw], a connection just opened on a backup file, to read
  /// it under [passphrase] with the cipher's `legacy` parameter at [legacy].
  static void _configureBackup(Database raw, String passphrase, int legacy) {
    raw
      ..execute("PRAGMA cipher = '$cipherScheme'")
      ..execute('PRAGMA legacy = $legacy')
      ..execute("PRAGMA key = '${_sqlLiteral(passphrase)}'");
  }

  /// Attaches the backup file at [path] as `bk`, under [passphrase], with
  /// the cipher's `legacy` parameter at [legacy] whatever this connection
  /// was opened with.
  ///
  /// sqlite3mc SQL Pragmas page (read whole 2026-09-17): a cipher PRAGMA
  /// with no schema name "affects the default values of the encryption
  /// parameters", and `ATTACH … KEY` takes those defaults. That is how the
  /// backup of a store opened with `legacy = 4` came out in one format and
  /// the backup of a store opened without it in another (REVIEW-2026-09-17
  /// R1). The default is set for the ATTACH and put back after it; the main
  /// database, already keyed, keeps its own parameters. The documented
  /// alternative, parameters in a `file:` URI, needs the main connection
  /// opened with the URI flag, which drift's `NativeDatabase` does not set
  /// (measured: fix_r1/00_uri_attach_probe.log, "unable to open database").
  Future<void> _attachBackup(String path, String passphrase, int legacy) async {
    final before =
        (await customSelect('PRAGMA legacy').getSingle()).data.values.first;
    await customStatement('PRAGMA legacy = $legacy');
    try {
      await customStatement(
        "ATTACH DATABASE '${_sqlLiteral(path)}' AS bk "
        "KEY '${_sqlLiteral(passphrase)}'",
      );
    } finally {
      await customStatement('PRAGMA legacy = $before');
    }
  }

  /// Merges the backup's accounts into `users` by USERNAME. An account the
  /// local store already has (same username) is left as it is: the local
  /// password stands. An account it does not have comes in with its backup
  /// id when that id is free, and with a fresh id when a different local
  /// account holds it. This used to be `INSERT OR IGNORE` on the
  /// AUTOINCREMENT id, so a replacement device that had provisioned its own
  /// admin (id 1) silently dropped the backup's admin, also id 1
  /// (REVIEW-2026-09-08 row 35). Rows that name a user id in other tables
  /// (authorization codes, export jobs) are transient and are not
  /// renumbered. An account comes in with its [User.accountKey], so a token
  /// this store issued before the backup still finds it. One whose key a
  /// local account of another username already holds is left out: no code
  /// changes a username or a key, so only an edited backup has one.
  Future<void> _mergeUsers() async {
    const columns = 'username, password_hash, salt, role, active, '
        'created_at, last_login, scopes, failed_login_count, locked_until, '
        'patient_id, awaiting_owner_until, claim_password_hash, claim_salt, '
        'claim_code, account_key';
    // New usernames whose id is free keep it.
    await customStatement(
      'INSERT INTO main.users (id, $columns) '
      'SELECT b.id, ${columns.split(', ').map((c) => 'b.$c').join(', ')} '
      'FROM bk.users b '
      'WHERE NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.username = b.username) '
      'AND NOT EXISTS (SELECT 1 FROM main.users m WHERE m.id = b.id) '
      'AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.account_key = b.account_key)',
    );
    // New usernames whose id is taken get the next one.
    await customStatement(
      'INSERT INTO main.users ($columns) '
      'SELECT ${columns.split(', ').map((c) => 'b.$c').join(', ')} '
      'FROM bk.users b '
      'WHERE NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.username = b.username) '
      'AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.account_key = b.account_key)',
    );
  }

  /// Refuses to go on when this SQLite build has no cipher.
  ///
  /// On plain SQLite `PRAGMA cipher`, `PRAGMA key` and `ATTACH … KEY` parse
  /// and do nothing, so a backup would be written in the clear and reported
  /// as encrypted. The server and the app are built on sqlite3mc (the build
  /// hook in their pubspecs); this package's own tests are not, which is
  /// where this was found. sqlite3mc answers `PRAGMA cipher` with the scheme;
  /// plain SQLite answers with no row.
  Future<void> _requireCipher() async {
    await customStatement("PRAGMA cipher = '$cipherScheme'");
    final rows = await customSelect('PRAGMA cipher').get();
    if (rows.isEmpty) {
      throw const NoCipherInThisBuild();
    }
  }

  /// A CREATE TABLE / CREATE INDEX statement from `sqlite_master`, rewritten
  /// to create the same object in schema [schema]. Only the object's own
  /// name moves; an index's `ON table` stays bare, which SQLite resolves in
  /// the index's schema.
  static String _schemaIn(String schema, String name, String sql) {
    final escaped = RegExp.escape(name);
    final table = RegExp('^CREATE TABLE\\s+(IF NOT EXISTS\\s+)?"?$escaped"?');
    if (table.hasMatch(sql)) {
      return sql.replaceFirst(table, 'CREATE TABLE $schema."$name"');
    }
    final index = RegExp(
      '^CREATE (UNIQUE )?INDEX\\s+(IF NOT EXISTS\\s+)?"?$escaped"?',
    );
    if (index.hasMatch(sql)) {
      return sql.replaceFirstMapped(
        index,
        (m) => 'CREATE ${m.group(1) ?? ''}INDEX $schema."$name"',
      );
    }
    throw StateError('unexpected schema object: $sql');
  }

  static String _sqlLiteral(String value) => value.replaceAll("'", "''");

  // ──────────────────────────────────────────────────────────────────────────
  // FHIR Delegation — maintain existing API surface
  // ──────────────────────────────────────────────────────────────────────────

  Future<fhir.Resource?> getResource(
    fhir.R4ResourceType resourceType,
    String id,
  ) =>
      fhirDao.getResource(resourceType, id);

  /// Saves [resource] and returns it as stored (server-assigned version and
  /// lastUpdated). Callers used to get a bool and re-read the resource to
  /// learn its version (REVIEW-2026-09-06 finding 32).
  ///
  /// A failure is thrown, with its cause. This used to catch everything,
  /// print the cause to stderr and return null, so the handler logged
  /// "Failed to save resource" with nothing behind it (REVIEW-2026-09-17
  /// ST7; measured 2026-09-22: a save on a closed store logged one record
  /// whose error was null). [VersionConflict] (HTTP `If-Match`) and
  /// [InvalidSearchParameter] are the caller's 412 and 400.
  Future<fhir.Resource> saveResource(
    fhir.Resource resource, {
    String? ifMatchVersion,
    bool mergeTags = true,
    bool asServer = false,
  }) async {
    // The server's own writes (the specification load) are no one's
    // change to sync, and carry no stamps.
    if (asServer) {
      return fhirDao.saveResource(
        resource,
        ifMatchVersion: ifMatchVersion,
        mergeTags: mergeTags,
        asServer: true,
      );
    }
    return transaction(() async {
      final stamped = (await _stamped([resource])).single;
      final saved = await fhirDao.saveResource(
        stamped,
        ifMatchVersion: ifMatchVersion,
        mergeTags: mergeTags,
      );
      await _keepClock();
      return saved;
    });
  }

  StoreClock? _clock;
  Future<StoreClock>? _clockReading;

  /// This store's clock, read once (made at the first save).
  ///
  /// The clock is kept, not the Future that read it: a completed Future
  /// runs its listeners in the zone it was made in, so a save in another
  /// zone waited on that zone (measured 2026-12-07: in the app's widget
  /// test, the sign-out's audit save, in a real-async zone, waited forever
  /// on the clock read in the test's fake-async zone). Only two first reads
  /// at once share the reading Future, so the store has one clock.
  Future<StoreClock> get storeClock async {
    final held = _clock;
    if (held != null) return held;
    final read = await (_clockReading ??= _readClock());
    return _clock ??= read;
  }

  Future<StoreClock> _readClock() async {
    final rows =
        await customSelect('SELECT node, l, c FROM sync_clock WHERE id = 1')
            .get();
    if (rows.isNotEmpty) {
      final row = rows.single;
      return StoreClock(
        row.read<String>('node'),
        l: row.read<int>('l'),
        c: row.read<int>('c'),
      );
    }
    final random = Random.secure();
    final node = List.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await customStatement(
      'INSERT INTO sync_clock (id, node, l, c) VALUES (1, ?, 0, 0)',
      [node],
    );
    return StoreClock(node);
  }

  /// The stored JSON of each of [resources] that has an id and is held, by
  /// `Type/id`.
  Future<Map<String, Map<String, dynamic>>> _storedJson(
    List<fhir.Resource> resources,
  ) async {
    final wanted = {
      for (final r in resources)
        if (r.id?.valueString != null)
          (r.resourceType.name, r.id!.valueString!),
    }.toList();
    final out = <String, Map<String, dynamic>>{};
    for (var i = 0; i < wanted.length; i += 400) {
      final chunk = wanted.sublist(i, min(i + 400, wanted.length));
      final rows = await customSelect(
        'SELECT resource_type, id, resource FROM resources '
        'WHERE (resource_type, id) IN '
        "(VALUES ${List.filled(chunk.length, '(?, ?)').join(', ')})",
        variables: [
          for (final (type, id) in chunk) ...[
            Variable.withString(type),
            Variable.withString(id),
          ],
        ],
      ).get();
      for (final row in rows) {
        out['${row.read<String>('resource_type')}/${row.read<String>('id')}'] =
            jsonDecode(row.read<String>('resource')) as Map<String, dynamic>;
      }
    }
    return out;
  }

  /// Writes the clock where it now stands, so a restart never runs it back.
  Future<void> _keepClock() async {
    final clock = await storeClock;
    await customStatement(
      'UPDATE sync_clock SET l = ?, c = ? WHERE id = 1',
      [clock.l, clock.c],
    );
  }

  /// [resources] with their field stamps ([stampSave]) over what the store
  /// holds of each now. A stamp received more than [maxClockDrift] ahead
  /// of this device's clock is kept with its time not trusted.
  Future<List<fhir.Resource>> _stamped(List<fhir.Resource> resources) async {
    final clock = await storeClock;
    final out = <fhir.Resource>[];
    // What is stored of the list, in one query per 400 (a save of a list is
    // a handful of statements, not one per resource: transaction_held_
    // creates_test). Two versions of one resource in one list: the second
    // is over the first, not over what is stored.
    final pending = await _storedJson(resources);
    for (final resource in resources) {
      final id = resource.id?.valueString;
      final key = '${resource.resourceType.name}/$id';
      Map<String, dynamic>? previous;
      if (id != null) previous = pending[key];
      final json = resource.toJson();
      final stamps =
          stampSave(previous: previous, incoming: json, clock: clock);
      final stamped = withStamps(json, stamps);
      if (id != null) pending[key] = stamped;
      out.add(fhir.Resource.fromJson(stamped));
    }
    return out;
  }

  /// See [FhirDao.saveResources]: a first version is stored once, and a
  /// stored resource's row moves into history as it is replaced.
  ///
  /// [asServer] is for the server's own writes, the specification load:
  /// only such a save writes a tag in `FhirDao.serverOwnedTags`.
  Future<bool> saveResources(
    List<fhir.Resource> resourcesList, {
    bool asServer = false,
  }) async {
    if (asServer) return fhirDao.saveResources(resourcesList, asServer: true);
    return transaction(() async {
      final ok = await fhirDao.saveResources(await _stamped(resourcesList));
      await _keepClock();
      return ok;
    });
  }

  /// Saves [resourcesList] in one transaction and returns each as stored
  /// (version, lastUpdated), in the order given; a failure is thrown and
  /// nothing is stored. See [FhirDao.saveResourceList]: a handful of
  /// statements for the whole list, where [saveResource] makes about five
  /// per resource.
  Future<List<fhir.Resource>> saveResourceList(
    List<fhir.Resource> resourcesList,
  ) =>
      transaction(() async {
        final saved =
            await fhirDao.saveResourceList(await _stamped(resourcesList));
        await _keepClock();
        return saved;
      });

  /// Which of [resourcesList] the store already holds a current version of,
  /// as `Type/id` keys. One query; a resource with no id is held by nothing.
  /// The specification load asks before each chunk, so it fills what is
  /// missing and overwrites nothing (REVIEW-2026-09-17 S3b).
  Future<Set<String>> heldKeys(List<fhir.Resource> resourcesList) async {
    final wanted = [
      for (final r in resourcesList)
        if (r.id?.valueString != null)
          (r.resourceType.name, r.id!.valueString!),
    ];
    if (wanted.isEmpty) return {};
    // Row values against the primary key (resource_type, id): a lookup per
    // pair, not a scan. `type || '/' || id IN (...)` cannot use the key.
    final rows = await customSelect(
      "SELECT resource_type || '/' || id AS key FROM resources "
      'WHERE (resource_type, id) IN '
      "(VALUES ${List.filled(wanted.length, '(?, ?)').join(', ')})",
      variables: [
        for (final (type, id) in wanted) ...[
          Variable.withString(type),
          Variable.withString(id),
        ],
      ],
    ).get();
    return {for (final row in rows) row.read<String>('key')};
  }

  /// The patient this resource is about, or null when it names none.
  ///
  /// Inherited from `FhirDao` since fhir_r4_db 0.9.0. `FhirDb` delegates
  /// nothing, so the wrapper stays, like every other method on this class.
  Future<String?> subjectOfCare(String resourceType, String id) =>
      fhirDao.subjectOfCare(resourceType, id);

  Future<bool> deleteResource(
    fhir.R4ResourceType resourceType,
    String id, {
    String? ifMatchVersion,
  }) =>
      fhirDao.deleteResource(resourceType, id, ifMatchVersion: ifMatchVersion);

  Future<List<fhir.Resource>> getResourcesWithPagination({
    required fhir.R4ResourceType resourceType,
    required int count,
    required int offset,
  }) =>
      fhirDao.getResourcesWithPagination(
        resourceType: resourceType,
        count: count,
        offset: offset,
      );

  Future<List<fhir.Resource>> getResourcesByType(
    fhir.R4ResourceType resourceType,
  ) =>
      fhirDao.getResourcesByType(resourceType);

  Future<int> getResourceCount(fhir.R4ResourceType resourceType) =>
      fhirDao.getResourceCount(resourceType);

  Future<List<fhir.R4ResourceType>> getResourceTypes() =>
      fhirDao.getResourceTypes();

  /// The versions of one resource that are resources (no tombstone).
  Future<List<fhir.Resource>> getResourceHistory(
    fhir.R4ResourceType resourceType,
    String id,
  ) =>
      fhirDao.getResourceHistory(resourceType, id);

  /// Every version of one resource, newest first, a delete as a tombstone
  /// entry; `_since`, `_at` and the page as on the DAO.
  Future<List<HistoryEntry>> getHistory(
    fhir.R4ResourceType resourceType,
    String id, {
    DateTime? since,
    DateTime? at,
    int? count,
    int? offset,
  }) =>
      fhirDao.getHistory(
        resourceType,
        id,
        since: since,
        at: at,
        count: count,
        offset: offset,
      );

  /// The total [getHistory] pages over.
  Future<int> countHistory(
    fhir.R4ResourceType resourceType,
    String id, {
    DateTime? since,
    DateTime? at,
  }) =>
      fhirDao.countHistory(resourceType, id, since: since, at: at);

  /// One version by its key, or null; see [FhirDao.getVersion].
  Future<HistoryEntry?> getVersion(
    fhir.R4ResourceType resourceType,
    String id,
    String versionId,
  ) =>
      fhirDao.getVersion(resourceType, id, versionId);

  /// Every version of every resource of one type, newest first, one page
  /// (REVIEW-2026-09-06 finding 36: the whole table was read and parsed per
  /// request and paged in Dart). `_at` is the version current at that
  /// instant per resource; `_since` the versions written after it.
  ///
  /// With [compartment], only the versions of resources that are CURRENTLY
  /// members of it (fhirant REVIEW-2026-09-08 row 4): membership is read
  /// from the reference index of the current version, so the history of a
  /// resource that has since been deleted, or moved out of the compartment,
  /// is not in a compartment-confined view.
  Future<List<HistoryEntry>> getTypeHistory(
    fhir.R4ResourceType resourceType, {
    DateTime? since,
    DateTime? at,
    int? count,
    int? offset,
    HistoryPosition? after,
    CompartmentScope? compartment,
  }) =>
      _historyPage(
        resourceType: resourceType.toString(),
        since: since,
        at: at,
        count: count,
        offset: offset,
        after: after,
        compartment: compartment,
      );

  /// The total [getTypeHistory] pages over.
  Future<int> countTypeHistory(
    fhir.R4ResourceType resourceType, {
    DateTime? since,
    DateTime? at,
    CompartmentScope? compartment,
  }) =>
      _historyCount(
        resourceType: resourceType.toString(),
        since: since,
        at: at,
        compartment: compartment,
      );

  /// Every version of every resource, newest first, one page; with
  /// [compartment] as for [getTypeHistory].
  Future<List<HistoryEntry>> getSystemHistory({
    DateTime? since,
    DateTime? at,
    int? count,
    int? offset,
    HistoryPosition? after,
    CompartmentScope? compartment,
  }) =>
      _historyPage(
        since: since,
        at: at,
        count: count,
        offset: offset,
        after: after,
        compartment: compartment,
      );

  /// The total [getSystemHistory] pages over.
  Future<int> countSystemHistory({
    DateTime? since,
    DateTime? at,
    CompartmentScope? compartment,
  }) =>
      _historyCount(since: since, at: at, compartment: compartment);

  /// The SQL that keeps a history row whose resource is a current member of
  /// [scope]: the focal resource itself, or a resource one of whose
  /// compartment parameters (the published CompartmentDefinition, as
  /// generated into `compartmentDefinitions`) points at it in the
  /// reference index. The same membership rule the store's search applies
  /// as one condition; here over `resources_history rh`. Two variables:
  /// the focal id twice.
  static String _historyCompartmentSql(CompartmentScope scope) {
    final byType = compartmentDefinitions[scope.type] ?? const {};
    String typeClause(MapEntry<String, List<String>> e) {
      final names = e.value.map((p) => "'$p'").join(', ');
      return "(r.resource_type = '${e.key}' AND r.search_name IN ($names))";
    }

    final perType = byType.entries.map(typeClause).toList();
    final member = perType.isEmpty
        ? '0'
        : 'EXISTS (SELECT 1 FROM reference_search_parameters r '
            'WHERE r.resource_type = rh.resource_type AND r.id = rh.id '
            "AND r.reference_resource_type = '${scope.type}' "
            'AND r.reference_id_part = ? AND (${perType.join(' OR ')}))';
    return "((rh.resource_type = '${scope.type}' AND rh.id = ?) OR $member)";
  }

  /// Every version the store holds, as one row set with the history
  /// table's columns: superseded versions and tombstones from
  /// `resources_history`, the current versions from `resources` (fhir_r4_db
  /// schema 14 stores each current version there only). The type and time
  /// predicates are written inside each half so both
  /// `(resource_type, last_updated)` indexes serve them; the variables are
  /// the same in each half ([_historyVariables] repeats them).
  static String _versionsSql(String where) =>
      '(SELECT resource_type, id, version_id, resource, last_updated, '
      'deleted FROM resources_history$where '
      'UNION ALL '
      'SELECT resource_type, id, version_id, resource, last_updated, '
      '0 AS deleted FROM resources$where)';

  /// The rows of type or system history as SQL: `_at` is a join to the
  /// latest `last_updated` per resource at or before that instant, `_since`
  /// a range; the page is `LIMIT/OFFSET` on the ordered rows, and the count
  /// is `count(*)` over the same rows.
  String _historySql({
    required String select,
    required String? resourceType,
    required DateTime? since,
    required DateTime? at,
    CompartmentScope? compartment,
  }) {
    final member =
        compartment == null ? null : _historyCompartmentSql(compartment);
    final typeCond = resourceType == null ? null : 'resource_type = ?';
    if (at != null) {
      final inner = [if (typeCond != null) typeCond, 'last_updated <= ?'];
      final sub = _versionsSql(' WHERE ${inner.join(' AND ')}');
      final rh = _versionsSql(typeCond == null ? '' : ' WHERE $typeCond');
      return 'SELECT $select FROM $rh rh INNER JOIN ( '
          'SELECT resource_type, id, MAX(last_updated) AS max_lu '
          'FROM $sub GROUP BY resource_type, id) sub '
          'ON rh.resource_type = sub.resource_type AND rh.id = sub.id '
          'AND rh.last_updated = sub.max_lu'
          '${member == null ? '' : ' WHERE $member'}';
    }
    final inner = [
      if (typeCond != null) typeCond,
      // R4B http.html §3.1.0.12 (read 2026-11-19): "created at or after
      // the given instant". It was `>`, so a version saved in the
      // millisecond a `_since` cursor names was never returned.
      if (since != null) 'last_updated >= ?',
    ];
    final rh =
        _versionsSql(inner.isEmpty ? '' : ' WHERE ${inner.join(' AND ')}');
    return 'SELECT $select FROM $rh rh'
        '${member == null ? '' : ' WHERE $member'}';
  }

  /// The variables of [_historySql], in order: the `_at` form binds the
  /// outer union's type (twice) then the inner union's type and instant
  /// (twice); the range form binds type, `_since` and [after]'s four
  /// columns twice; then the compartment's focal id twice.
  List<Variable<Object>> _historyVariables({
    required String? resourceType,
    required DateTime? since,
    required DateTime? at,
    HistoryPosition? after,
    CompartmentScope? compartment,
  }) {
    final type =
        resourceType == null ? null : Variable.withString(resourceType);
    return [
      if (at != null) ...[
        for (var half = 0; half < 2; half++)
          if (type != null) type,
        for (var half = 0; half < 2; half++) ...[
          if (type != null) type,
          Variable.withInt(at.millisecondsSinceEpoch),
        ],
      ] else
        for (var half = 0; half < 2; half++) ...[
          if (type != null) type,
          if (since != null) Variable.withInt(since.millisecondsSinceEpoch),
          if (after != null) ...[
            Variable.withInt(after.lastUpdated.millisecondsSinceEpoch),
            Variable.withString(after.versionId),
            Variable.withString(after.resourceType),
            Variable.withString(after.id),
          ],
        ],
      if (compartment != null) ...[
        Variable.withString(compartment.id),
        Variable.withString(compartment.id),
      ],
    ];
  }

  /// The order of a history page: newest first (R4B http.html §3.1.0.12,
  /// "sorted with oldest versions last"), then version, type and id, so
  /// the order is total and `OFFSET` pages neither repeat nor skip a
  /// version that shares its millisecond and version id with another
  /// (2,786 such groups in the MIMIC-IV load, measured 2026-11-20).
  static const _historyOrder = 'rh.last_updated DESC, rh.version_id DESC, '
      'rh.resource_type DESC, rh.id DESC';

  /// A page of type or system history in [_historyOrder]: the keys of the
  /// page from the two order indexes ([_createHistoryOrderIndexes]), merged,
  /// then those rows alone; with [after], the rows that come after that
  /// one in the order (a keyset page: the cost of a page does not grow with
  /// its depth, as an `OFFSET` does). The variables are
  /// [_historyVariables]'s range form: the type, `_since` and [after] once
  /// for each half.
  String _keyedHistorySql({
    required String? resourceType,
    required DateTime? since,
    required HistoryPosition? after,
    required String limit,
  }) {
    final where = [
      if (resourceType != null) 'resource_type = ?',
      if (since != null) 'last_updated >= ?',
      if (after != null)
        '(last_updated, version_id, resource_type, id) < (?, ?, ?, ?)',
    ];
    final cond = where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}';
    return 'WITH k AS ( '
        "SELECT 'h' AS src, rowid AS rid, last_updated AS lu, "
        'version_id AS vid, resource_type AS t, id AS i '
        'FROM resources_history$cond '
        'UNION ALL '
        "SELECT 'r', rowid, last_updated, version_id, resource_type, id "
        'FROM resources$cond '
        'ORDER BY 3 DESC, 4 DESC, 5 DESC, 6 DESC$limit) '
        'SELECT h.resource_type, h.id, h.version_id, h.resource, '
        'h.last_updated, h.deleted, k.lu, k.vid, k.t, k.i '
        'FROM k JOIN resources_history h '
        "ON k.src = 'h' AND h.rowid = k.rid "
        'UNION ALL '
        'SELECT r.resource_type, r.id, r.version_id, r.resource, '
        'r.last_updated, 0, k.lu, k.vid, k.t, k.i '
        "FROM k JOIN resources r ON k.src = 'r' AND r.rowid = k.rid "
        'ORDER BY 7 DESC, 8 DESC, 9 DESC, 10 DESC';
  }

  Future<List<HistoryEntry>> _historyPage({
    String? resourceType,
    DateTime? since,
    DateTime? at,
    int? count,
    int? offset,
    HistoryPosition? after,
    CompartmentScope? compartment,
  }) async {
    final keyed = compartment == null && at == null;
    if (after != null && (!keyed || (offset ?? 0) != 0)) {
      throw ArgumentError(
        'after pages type and system history without _at, a compartment or '
        'an offset',
      );
    }
    final limit = count != null
        ? ' LIMIT $count OFFSET ${offset ?? 0}'
        : (offset != null && offset > 0 ? ' LIMIT -1 OFFSET $offset' : '');
    final String sql;
    if (keyed) {
      sql = _keyedHistorySql(
        resourceType: resourceType,
        since: since,
        after: after,
        limit: limit,
      );
    } else {
      sql = '${_historySql(
        select: 'rh.*',
        resourceType: resourceType,
        since: since,
        at: at,
        compartment: compartment,
      )} ORDER BY $_historyOrder$limit';
    }
    final rows = await customSelect(
      sql,
      variables: _historyVariables(
        resourceType: resourceType,
        since: since,
        at: at,
        after: after,
        compartment: compartment,
      ),
      readsFrom: {resources, resourcesHistory, referenceSearchParameters},
    ).get();
    return [
      for (final row in rows)
        HistoryEntry.fromRow(resourcesHistory.map(row.data), r4Model),
    ];
  }

  Future<int> _historyCount({
    String? resourceType,
    DateTime? since,
    DateTime? at,
    CompartmentScope? compartment,
  }) async {
    final row = await customSelect(
      _historySql(
        select: 'count(*) AS c',
        resourceType: resourceType,
        since: since,
        at: at,
        compartment: compartment,
      ),
      variables: _historyVariables(
        resourceType: resourceType,
        since: since,
        at: at,
        compartment: compartment,
      ),
      readsFrom: {resources, resourcesHistory, referenceSearchParameters},
    ).getSingle();
    return row.read<int>('c');
  }

  /// The resources with these ids that exist, in id order, in `IN (...)`
  /// chunks; see `FhirDao.getResources`.
  Future<List<fhir.Resource>> getResources(
    fhir.R4ResourceType resourceType,
    Iterable<String> ids,
  ) =>
      fhirDao.getResources(resourceType, ids);

  /// The matching ids and nothing else read; see `FhirDao.searchIds`.
  Future<Set<String>> searchIds({
    required fhir.R4ResourceType resourceType,
    Map<String, List<String>>? searchParameters,
    List<HasParameter>? hasParameters,
    CompartmentScope? compartment,
    Set<String>? ids,
  }) =>
      fhirDao.searchIds(
        resourceType: resourceType,
        searchParameters: searchParameters,
        hasParameters: hasParameters,
        compartment: compartment,
        ids: ids,
      );

  Future<List<fhir.Resource>> search({
    required fhir.R4ResourceType resourceType,
    Map<String, List<String>>? searchParameters,
    List<HasParameter>? hasParameters,
    int? count,
    int? offset,
    List<String>? sort,
    CompartmentScope? compartment,
    Set<String>? ids,
  }) =>
      fhirDao.search(
        resourceType: resourceType,
        searchParameters: searchParameters,
        hasParameters: hasParameters,
        count: count,
        offset: offset,
        sort: sort,
        compartment: compartment,
        ids: ids,
      );

  Future<int> searchCount({
    required fhir.R4ResourceType resourceType,
    Map<String, List<String>>? searchParameters,
    List<HasParameter>? hasParameters,
    CompartmentScope? compartment,
    Set<String>? ids,
  }) =>
      fhirDao.searchCount(
        resourceType: resourceType,
        searchParameters: searchParameters,
        hasParameters: hasParameters,
        compartment: compartment,
        ids: ids,
      );

  /// The `(type, id)` targets of a reference search parameter on the given
  /// resources, for `_include`. See `FhirDao.referenceTargets`.
  Future<Set<(String, String)>> referenceTargets(
    String resourceType,
    Iterable<String> ids, {
    String? parameter,
    String? targetType,
  }) =>
      fhirDao.referenceTargets(
        resourceType,
        ids,
        parameter: parameter,
        targetType: targetType,
      );

  /// Refreshes planner statistics where the data has outgrown them. See
  /// `FhirDb.optimizePlannerStatistics`; the server calls it hourly and on
  /// stop.
  Future<void> optimizeStatistics() => optimizePlannerStatistics();

  /// Every resource in [scope]'s compartment, by type. See
  /// `FhirDao.compartmentMembers`.
  Future<Map<String, Set<String>>> compartmentMembers(
    CompartmentScope scope, {
    Iterable<String>? types,
    DateTime? since,
  }) =>
      fhirDao.compartmentMembers(scope, types: types, since: since);

  /// The ids of every [resourceType] resource in any [compartmentType]
  /// compartment; see `FhirDao.compartmentTypeMembers`.
  Future<Set<String>> compartmentTypeMembers(
    String compartmentType,
    String resourceType, {
    DateTime? since,
  }) =>
      fhirDao.compartmentTypeMembers(
        compartmentType,
        resourceType,
        since: since,
      );

  // ──────────────────────────────────────────────────────────────────────────
  // Server-specific: export
  // ──────────────────────────────────────────────────────────────────────────

  /// The stored JSON of every current [resourceType] resource, one string
  /// per resource, in pages of [pageSize] rows read by keyset on the
  /// `(resource_type, last_updated)` index with rowid as the tie-break
  /// (`(last_updated, rowid) > (?, ?) ORDER BY last_updated, rowid LIMIT n`),
  /// so an export of any size holds one page at a time and never decodes a
  /// resource: the text is what `saveResource` stored and is written out as
  /// it is.
  ///
  /// Measured on the 929k MIMIC copy (2026-09-08, plain sqlite3): a rowid
  /// keyset with `resource_type = ?` made the planner take the type index
  /// and sort every Observation rowid PER PAGE (2.8 s per 10k rows); forcing
  /// the rowid scan reads the whole table for a small type (Condition, 5k
  /// rows: 1.3 s). This keyset walks the index in order for both: 100k
  /// Observations in 366 ms, 5k Conditions in 13 ms.
  ///
  /// `resources` rows that carry a given `meta.tag`, as a predicate on the
  /// `_tag` index rows; binds the tag's system and code, in that order.
  static const _taggedSql = 'EXISTS (SELECT 1 FROM token_search_parameters t '
      'WHERE t.resource_type = resources.resource_type '
      "AND t.id = resources.id AND t.search_name = '_tag' "
      'AND t.token_system = ? AND t.token_value = ?)';

  /// [since] keeps resources with `last_updated >= since`. [ids] restricts
  /// to those ids, read in `IN (...)` chunks of [pageSize]. Row order is
  /// last-updated order, or id order when [ids] is given. [withoutTag]
  /// leaves out every resource carrying that `meta.tag` (system and code,
  /// through the `_tag` index rows): the server's specification load tags
  /// its 4,212 conformance resources, and a system-level `$export` with no
  /// `_type` is the deployment's data, not the specification (REVIEW
  /// §6.1).
  ///
  /// REVIEW-2026-09-06 finding 34: `$export` used to read a whole type into
  /// a `List<Resource>` (decode, then re-encode every one) before writing.
  Stream<String> exportJson(
    fhir.R4ResourceType resourceType, {
    DateTime? since,
    Iterable<String>? ids,
    fhir.Coding? withoutTag,
    int pageSize = 500,
  }) async* {
    final type = resourceType.toString();
    final sinceMs = since?.millisecondsSinceEpoch;
    final notTagged = withoutTag == null ? '' : 'AND NOT $_taggedSql ';
    final tagVariables = withoutTag == null
        ? const <Variable<Object>>[]
        : [
            Variable.withString(withoutTag.system?.toString() ?? ''),
            Variable.withString(withoutTag.code?.toString() ?? ''),
          ];
    if (ids != null) {
      final sorted = ids.toList()..sort();
      for (var i = 0; i < sorted.length; i += pageSize) {
        final chunk = sorted.sublist(
          i,
          i + pageSize > sorted.length ? sorted.length : i + pageSize,
        );
        final marks = List.filled(chunk.length, '?').join(', ');
        final rows = await customSelect(
          'SELECT resource FROM resources WHERE resource_type = ? '
          'AND id IN ($marks) '
          '${sinceMs == null ? '' : 'AND last_updated >= ? '}'
          '${notTagged}ORDER BY id',
          variables: [
            Variable.withString(type),
            for (final id in chunk) Variable.withString(id),
            if (sinceMs != null) Variable.withInt(sinceMs),
            ...tagVariables,
          ],
          readsFrom: {resources},
        ).get();
        for (final row in rows) {
          yield row.read<String>('resource');
        }
      }
      return;
    }
    var lastUpdated = -1;
    var lastRowid = -1;
    while (true) {
      final rows = await customSelect(
        'SELECT last_updated AS lu, rowid AS rid, resource FROM resources '
        'WHERE resource_type = ? '
        '${sinceMs == null ? '' : 'AND last_updated >= ? '}'
        '$notTagged'
        'AND (last_updated, rowid) > (?, ?) '
        'ORDER BY last_updated, rowid LIMIT ?',
        variables: [
          Variable.withString(type),
          if (sinceMs != null) Variable.withInt(sinceMs),
          ...tagVariables,
          Variable.withInt(lastUpdated),
          Variable.withInt(lastRowid),
          Variable.withInt(pageSize),
        ],
        readsFrom: {resources},
      ).get();
      if (rows.isEmpty) return;
      for (final row in rows) {
        lastUpdated = row.read<int>('lu');
        lastRowid = row.read<int>('rid');
        yield row.read<String>('resource');
      }
      if (rows.length < pageSize) return;
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Server-specific: getResourcesByTypeSince (unused by the server since
  // the streamed export of 2026-09-08; kept for
  // fhirant_server/tool/review_2026-09-06/export_stream_bench.dart, which
  // measures the old way against the new)
  // ──────────────────────────────────────────────────────────────────────────

  @Deprecated('Unused by the server; the export streams FhirAntDb.exportJson')
  Future<List<fhir.Resource>> getResourcesByTypeSince(
    fhir.R4ResourceType resourceType, {
    DateTime? since,
  }) async {
    final resourceTypeString = resourceType.toString();
    final query = select(resources)
      ..where((tbl) {
        final typeCond = tbl.resourceType.equals(resourceTypeString);
        if (since != null) {
          return typeCond &
              tbl.lastUpdated
                  .isBiggerOrEqualValue(since.millisecondsSinceEpoch);
        }
        return typeCond;
      })
      ..orderBy([(tbl) => OrderingTerm.asc(tbl.lastUpdated)]);
    final rows = await query.get();
    return rows
        .map((row) => fhir.Resource.fromJsonString(row.resource))
        .toList();
  }

  // ──────────────────────────────────────────────────────────────────────────
  // User management methods
  // ──────────────────────────────────────────────────────────────────────────

  Future<int> getUserCount() async {
    final rows = await customSelect('SELECT COUNT(*) AS c FROM users').get();
    return rows.first.read<int>('c');
  }

  Future<User?> getUserByUsername(String username) async {
    final rows = await customSelect(
      'SELECT * FROM users WHERE username = ?',
      variables: [Variable.withString(username)],
    ).get();
    if (rows.isEmpty) return null;
    return User.fromRow(rows.first);
  }

  /// The account a token's `sub` names ([User.accountKey]), or null.
  Future<User?> getUserByAccountKey(String accountKey) async {
    final rows = await customSelect(
      'SELECT * FROM users WHERE account_key = ?',
      variables: [Variable.withString(accountKey)],
    ).get();
    if (rows.isEmpty) return null;
    return User.fromRow(rows.first);
  }

  Future<User?> getUserById(int id) async {
    final rows = await customSelect(
      'SELECT * FROM users WHERE id = ?',
      variables: [Variable.withInt(id)],
    ).get();
    if (rows.isEmpty) return null;
    return User.fromRow(rows.first);
  }

  Future<int> createUser({
    required String username,
    required String passwordHash,
    required String salt,
    String role = 'clinician',
    String? scopes,
    String? patientId,
    DateTime? awaitingOwnerUntil,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // The id comes from the INSERT's own execution. It was read afterwards
    // with `SELECT last_insert_rowid()`, which reports the connection's most
    // recent insert into any table, so a write landing between the two was
    // answered instead (100 overlapping calls, 99 wrong; fhirant
    // REVIEW-2026-10-17, ASVS V15.4.2).
    try {
      return await customInsert(
        'INSERT INTO users '
        '(username, password_hash, salt, role, active, created_at, scopes, '
        'patient_id, awaiting_owner_until) '
        'VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?)',
        variables: [
          Variable.withString(username),
          Variable.withString(passwordHash),
          Variable.withString(salt),
          Variable.withString(role),
          Variable.withInt(now),
          Variable<String>(scopes),
          Variable<String>(patientId),
          Variable<int>(_epochSeconds(awaitingOwnerUntil)),
        ],
      );
    } on Object catch (e) {
      // A caller's "is it taken" read cannot see a concurrent INSERT; the
      // UNIQUE constraint's refusal can, so it is the one reported.
      if (_isUsernameTaken(e)) throw UsernameTaken(username);
      rethrow;
    }
  }

  /// SQLITE_CONSTRAINT_UNIQUE on users.username, as each store raises it
  /// (measured 2026-10-21): a SqliteException (extendedResultCode 2067,
  /// "UNIQUE constraint failed: users.username") on the calling isolate,
  /// the CLI's; wrapped in a DriftRemoteException from a background
  /// isolate, the app's.
  static bool _isUsernameTaken(Object e) {
    final cause = e is DriftRemoteException ? e.remoteCause : e;
    return cause is SqliteException &&
        cause.extendedResultCode == 2067 &&
        cause.message.contains('users.username');
  }

  Future<void> updateLastLogin(int id) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      'UPDATE users SET last_login = ? WHERE id = ?',
      [now, id],
    );
  }

  /// Replaces a user's stored password hash and salt. Used to transparently
  /// upgrade a legacy/low-cost hash to the current KDF on a successful login.
  Future<void> updatePassword(int id, String passwordHash, String salt) async {
    await customStatement(
      'UPDATE users SET password_hash = ?, salt = ? WHERE id = ?',
      [passwordHash, salt, id],
    );
  }

  /// The columns schema 28 adds to `users` for an account waiting for its
  /// owner, and their types.
  static const _ownerClaimColumns = {
    'awaiting_owner_until': 'INTEGER',
    'claim_password_hash': 'TEXT',
    'claim_salt': 'TEXT',
    'claim_code': 'TEXT',
  };

  /// Puts the account in wait for its owner until [until]: [passwordHash]
  /// and [salt] replace its password (the caller makes them from a secret
  /// nobody keeps), and any password the owner already sent is dropped.
  /// An administrator's reset (OWASP ASVS 5.0.0 V6.4.6).
  Future<void> awaitOwner(
    int id,
    String passwordHash,
    String salt,
    DateTime until,
  ) async {
    await customStatement(
      'UPDATE users SET password_hash = ?, salt = ?, awaiting_owner_until = ?, '
      'claim_password_hash = NULL, claim_salt = NULL, claim_code = NULL '
      'WHERE id = ?',
      [passwordHash, salt, _epochSeconds(until), id],
    );
  }

  /// Holds the password the owner of the account [username] sent, under
  /// [code], replacing one sent before. Only while the account waits for
  /// its owner; false, and nothing written, otherwise.
  Future<bool> holdClaim(
    String username,
    String passwordHash,
    String salt,
    String code,
  ) async {
    final changed = await customUpdate(
      'UPDATE users SET claim_password_hash = ?, claim_salt = ?, '
      'claim_code = ? WHERE username = ? AND awaiting_owner_until > ?',
      variables: [
        Variable.withString(passwordHash),
        Variable.withString(salt),
        Variable.withString(code),
        Variable.withString(username),
        Variable.withInt(_epochSeconds(DateTime.now())!),
      ],
      updateKind: UpdateKind.update,
    );
    return changed > 0;
  }

  /// An administrator approves the password the account's owner sent, by
  /// the [code] the owner was shown. On a match it becomes the account's
  /// password and the wait ends. A code that does not match drops the held
  /// password: the owner sends it again, so each code gets one try.
  Future<ClaimApproval> approveClaim(int id, String code) =>
      transaction(() async {
        final user = await getUserById(id);
        if (user == null) return ClaimApproval.noAccount;
        final until = user.awaitingOwnerUntil;
        if (until == null) return ClaimApproval.notAwaiting;
        if (!until.isAfter(DateTime.now())) return ClaimApproval.expired;
        final row = await customSelect(
          'SELECT claim_code FROM users WHERE id = ?',
          variables: [Variable.withInt(id)],
        ).getSingle();
        final held = row.readNullable<String>('claim_code');
        if (held == null) return ClaimApproval.nothingSent;
        if (held != code) {
          await customStatement(
            'UPDATE users SET claim_password_hash = NULL, claim_salt = NULL, '
            'claim_code = NULL WHERE id = ?',
            [id],
          );
          return ClaimApproval.wrongCode;
        }
        await customStatement(
          'UPDATE users SET password_hash = claim_password_hash, '
          'salt = claim_salt, awaiting_owner_until = NULL, '
          'claim_password_hash = NULL, claim_salt = NULL, claim_code = NULL, '
          'failed_login_count = 0, locked_until = NULL WHERE id = ?',
          [id],
        );
        return ClaimApproval.approved;
      });

  static int? _epochSeconds(DateTime? at) =>
      at == null ? null : at.millisecondsSinceEpoch ~/ 1000;

  Future<void> deactivateUser(int id) async {
    await customStatement(
      'UPDATE users SET active = 0 WHERE id = ?',
      [id],
    );
  }

  /// The condition, inside one UPDATE on `users`, that the row being
  /// changed is not the last active administrator. SQLite evaluates the
  /// count within the statement, so the check and the change are one
  /// operation (fhirant REVIEW-2026-10-17, ASVS V15.4.2: two admins demoting
  /// each other at once both succeeded when they were two).
  static const _notLastActiveAdmin = "NOT (role = 'admin' AND active = 1 AND "
      "(SELECT COUNT(*) FROM users WHERE role = 'admin' AND active = 1) <= 1)";

  /// Sets the account's role unless that would demote the last active
  /// administrator; says whether it was set.
  Future<bool> setRoleUnlessLastAdmin(int id, String role) async {
    final changed = await customUpdate(
      'UPDATE users SET role = ? WHERE id = ? AND '
      "(? = 'admin' OR $_notLastActiveAdmin)",
      variables: [
        Variable.withString(role),
        Variable.withInt(id),
        Variable.withString(role),
      ],
      updateKind: UpdateKind.update,
    );
    return changed == 1;
  }

  /// Deactivates the account unless it is the last active administrator;
  /// says whether it was deactivated.
  Future<bool> deactivateUnlessLastAdmin(int id) async {
    final changed = await customUpdate(
      'UPDATE users SET active = 0 WHERE id = ? AND $_notLastActiveAdmin',
      variables: [Variable.withInt(id)],
      updateKind: UpdateKind.update,
    );
    return changed == 1;
  }

  Future<List<User>> getAllUsers() async {
    final rows = await customSelect('SELECT * FROM users').get();
    return rows.map(User.fromRow).toList();
  }

  /// Increment the failed login counter for a user and return the new count.
  Future<int> incrementFailedLogins(int id) async {
    await customStatement(
      'UPDATE users SET failed_login_count = failed_login_count + 1 '
      'WHERE id = ?',
      [id],
    );
    final rows = await customSelect(
      'SELECT failed_login_count FROM users WHERE id = ?',
      variables: [Variable.withInt(id)],
    ).get();
    return rows.first.read<int>('failed_login_count');
  }

  /// Reset the failed login counter and clear any lockout for a user.
  Future<void> resetFailedLogins(int id) async {
    await customStatement(
      'UPDATE users SET failed_login_count = 0, locked_until = NULL '
      'WHERE id = ?',
      [id],
    );
  }

  /// Gives the account [passwordHash] and [salt] as its password, ends any
  /// wait for its owner and any password the owner sent, clears its failed
  /// sign-ins and lock, and ends its sessions. The phone app's recovery,
  /// when nobody can sign in on the phone (fhirant_server
  /// `AdminProvisioning.recoverAdministrator`).
  Future<void> recoverPassword(
    int id,
    String passwordHash,
    String salt,
  ) =>
      transaction(() async {
        await customStatement(
          'UPDATE users SET password_hash = ?, salt = ?, '
          'awaiting_owner_until = NULL, claim_password_hash = NULL, '
          'claim_salt = NULL, claim_code = NULL, failed_login_count = 0, '
          'locked_until = NULL WHERE id = ?',
          [passwordHash, salt, id],
        );
        await bumpTokenGeneration(id);
      });

  /// Lock an account until the given time.
  Future<void> lockAccount(int id, DateTime until) async {
    final untilEpoch = until.millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      'UPDATE users SET locked_until = ? WHERE id = ?',
      [untilEpoch, id],
    );
  }

  /// Unlock an account (admin action). Alias for [resetFailedLogins].
  Future<void> unlockAccount(int id) => resetFailedLogins(id);

  /// Sets (or clears, with null) the Patient this account is about. Its id
  /// goes into the token's `patient` claim and confines patient/ scopes.
  Future<void> setUserPatient(int id, String? patientId) async {
    await customStatement(
      'UPDATE users SET patient_id = ? WHERE id = ?',
      [patientId, id],
    );
  }

  /// Ends every session the account has: its token generation moves on,
  /// and a token issued under an earlier one (`User.tokenGeneration`, the
  /// JWT's `gen` claim) is refused. Called on a password, role, scope or
  /// activation change (REVIEW-2026-09-17 A14).
  Future<void> bumpTokenGeneration(int id) async {
    await customStatement(
      'UPDATE users SET token_generation = token_generation + 1 WHERE id = ?',
      [id],
    );
  }

  /// Reactivates an account [deactivateUser] switched off.
  Future<void> activateUser(int id) async {
    await customStatement(
      'UPDATE users SET active = 1 WHERE id = ?',
      [id],
    );
  }

  /// Changes the account's role; the caller validates the value.
  Future<void> updateUserRole(int id, String role) async {
    await customStatement(
      'UPDATE users SET role = ? WHERE id = ?',
      [role, id],
    );
  }

  /// Changes the account's scopes, as a JSON array text, or null for the
  /// role's defaults; the caller validates the values.
  Future<void> updateUserScopes(int id, String? scopesJson) async {
    await customStatement(
      'UPDATE users SET scopes = ? WHERE id = ?',
      [scopesJson, id],
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Registered OAuth clients (apps)
  // ──────────────────────────────────────────────────────────────────────────

  /// Every registered app, by client_id.
  Future<List<OAuthClient>> getOAuthClients() async {
    final rows = await customSelect(
      'SELECT client_id, name, first_seen, jwks, jwks_uri, system_scopes, '
      'device, audit_forwarder FROM oauth_clients ORDER BY client_id',
    ).get();
    final redirects = await customSelect(
      'SELECT client_id, redirect_uri FROM oauth_client_redirects '
      'ORDER BY client_id, redirect_uri',
    ).get();
    final byClient = <String, List<String>>{};
    for (final r in redirects) {
      byClient
          .putIfAbsent(r.read<String>('client_id'), () => [])
          .add(r.read<String>('redirect_uri'));
    }
    return [
      for (final r in rows)
        OAuthClient(
          clientId: r.read<String>('client_id'),
          name: r.read<String>('name'),
          registered: DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('first_seen') * 1000,
            isUtc: true,
          ),
          redirectUris: byClient[r.read<String>('client_id')] ?? const [],
          jwks: r.read<String?>('jwks'),
          jwksUri: r.read<String?>('jwks_uri'),
          systemScopes: [
            for (final s in (r.read<String?>('system_scopes') ?? '').split(' '))
              if (s.isNotEmpty) s,
          ],
          device: r.read<int>('device') != 0,
          auditForwarder: r.read<int>('audit_forwarder') != 0,
        ),
    ];
  }

  /// The app registered as [clientId], or null.
  Future<OAuthClient?> getOAuthClient(String clientId) async {
    for (final c in await getOAuthClients()) {
      if (c.clientId == clientId) return c;
    }
    return null;
  }

  /// Whether this is the server on the ground, which phones send their
  /// access logs to and whose own forwarding passes them on: a phone is
  /// registered here as a device ([OAuthClient.device]), or one ever was.
  /// Removing the last phone does not end it, so that phone's records
  /// still waiting go on.
  Future<bool> relaysDeviceLogs() async {
    final rows = await customSelect(
      'SELECT 1 FROM device_log_relay UNION ALL '
      'SELECT 1 FROM oauth_clients WHERE device != 0 LIMIT 1',
    ).get();
    return rows.isNotEmpty;
  }

  /// Whether [clientId] is a registered app: one indexed read, for every
  /// request a session of that app makes.
  Future<bool> isOAuthClientRegistered(String clientId) async {
    final rows = await customSelect(
      'SELECT 1 FROM oauth_clients WHERE client_id = ?',
      variables: [Variable.withString(clientId)],
    ).get();
    return rows.isNotEmpty;
  }

  /// Keeps a one-time code, by its SHA-256 [codeHash], that lets one phone
  /// register itself as a device named [name] with [systemScopes] until
  /// [expires]. Codes already past their time are dropped here.
  Future<void> addDeviceInvitation(
    String codeHash, {
    required String name,
    required List<String> systemScopes,
    required DateTime expires,
  }) async {
    await transaction(() async {
      await customStatement(
        'DELETE FROM device_invitations WHERE expires <= ?',
        [DateTime.now().millisecondsSinceEpoch ~/ 1000],
      );
      await customStatement(
        'INSERT INTO device_invitations (code_hash, name, system_scopes, '
        'expires) VALUES (?, ?, ?, ?)',
        [
          codeHash,
          name,
          systemScopes.join(' '),
          expires.millisecondsSinceEpoch ~/ 1000,
        ],
      );
    });
  }

  /// Uses the code whose SHA-256 is [codeHash] to register [clientId] as a
  /// device with the key set [jwks]: the code goes and the device is
  /// registered in one transaction, so a code registers at most one
  /// device. Returns the registration's name and scopes, or why not:
  /// `unknown` (no such code, used, or past its time) or `taken` (an app
  /// is already registered as [clientId]; the code stays, unused).
  Future<({String? refused, String? name, List<String> scopes})>
      redeemDeviceInvitation(
    String codeHash, {
    required String clientId,
    required String jwks,
    DateTime? now,
  }) =>
          transaction(() async {
            final at = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
            final rows = await customSelect(
              'SELECT name, system_scopes FROM device_invitations '
              'WHERE code_hash = ? AND expires > ?',
              variables: [
                Variable.withString(codeHash),
                Variable.withInt(at),
              ],
            ).get();
            if (rows.isEmpty) {
              return (refused: 'unknown', name: null, scopes: const <String>[]);
            }
            if (await isOAuthClientRegistered(clientId)) {
              return (refused: 'taken', name: null, scopes: const <String>[]);
            }
            await customStatement(
              'DELETE FROM device_invitations WHERE code_hash = ?',
              [codeHash],
            );
            final name = rows.single.read<String>('name');
            final scopes = rows.single
                .read<String>('system_scopes')
                .split(' ')
                .where((s) => s.isNotEmpty)
                .toList();
            await putOAuthClient(
              clientId,
              name: name,
              redirectUris: const [],
              jwks: jwks,
              systemScopes: scopes,
              device: true,
            );
            return (refused: null, name: name, scopes: scopes);
          });

  /// Registers [clientId], or changes it: its name and the whole list of
  /// addresses it may be sent back to, replaced in one transaction.
  ///
  /// [jwks] (a JWK Set as JSON) or [jwksUri], with [systemScopes], let the
  /// app sign in as itself; each call replaces all three. [device] marks a
  /// phone registered at this server ([OAuthClient.device]);
  /// [auditForwarder] an app that passes on other devices' access logs
  /// ([OAuthClient.auditForwarder]).
  Future<void> putOAuthClient(
    String clientId, {
    required String name,
    required List<String> redirectUris,
    String? jwks,
    String? jwksUri,
    List<String> systemScopes = const [],
    bool device = false,
    bool auditForwarder = false,
  }) async {
    await transaction(() async {
      await customStatement(
        'INSERT INTO oauth_clients '
        '(client_id, name, jwks, jwks_uri, system_scopes, device, '
        'audit_forwarder) '
        'VALUES (?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(client_id) DO UPDATE SET name = excluded.name, '
        'jwks = excluded.jwks, jwks_uri = excluded.jwks_uri, '
        'system_scopes = excluded.system_scopes, device = excluded.device, '
        'audit_forwarder = excluded.audit_forwarder',
        [
          clientId,
          name,
          jwks,
          jwksUri,
          if (systemScopes.isEmpty) null else systemScopes.join(' '),
          if (device) 1 else 0,
          if (auditForwarder) 1 else 0,
        ],
      );
      if (device) {
        await customStatement(
          'INSERT OR IGNORE INTO device_log_relay (id) VALUES (1)',
        );
      }
      await customStatement(
        'DELETE FROM oauth_client_redirects WHERE client_id = ?',
        [clientId],
      );
      for (final uri in redirectUris.toSet()) {
        await customStatement(
          'INSERT INTO oauth_client_redirects (client_id, redirect_uri) '
          'VALUES (?, ?)',
          [clientId, uri],
        );
      }
    });
  }

  /// Records the client assertion [jti] of [clientId], which lapses at
  /// [expires]; false when it was recorded already, which is a replay.
  /// Lapsed ones are dropped first: past its `exp` an assertion is refused
  /// for that alone.
  Future<bool> claimAssertionJti(
    String clientId,
    String jti,
    DateTime expires,
  ) async {
    await customStatement(
      "DELETE FROM client_assertion_jtis WHERE expires < strftime('%s', 'now')",
    );
    final n = await customUpdate(
      'INSERT OR IGNORE INTO client_assertion_jtis (client_id, jti, expires) '
      'VALUES (?, ?, ?)',
      variables: [
        Variable.withString(clientId),
        Variable.withString(jti),
        Variable.withInt(expires.millisecondsSinceEpoch ~/ 1000),
      ],
      updateKind: UpdateKind.insert,
    );
    return n > 0;
  }

  // ──────────────────────────────────────────────────────────────────────────
  // This device's identity, and its access log sent to a site server
  // ──────────────────────────────────────────────────────────────────────────

  /// This device's client_id and private key (a JWK as JSON), made by
  /// [create] the first time and kept from then on. Two callers at once
  /// get the same one: the insert is ignored when a row exists.
  Future<({String clientId, String privateJwk})> deviceIdentity(
    ({String clientId, String privateJwk}) Function() create,
  ) async {
    Future<({String clientId, String privateJwk})?> read() async {
      final rows = await customSelect(
        'SELECT client_id, private_jwk FROM device_identity WHERE id = 1',
      ).get();
      if (rows.isEmpty) return null;
      return (
        clientId: rows.single.read<String>('client_id'),
        privateJwk: rows.single.read<String>('private_jwk'),
      );
    }

    final held = await read();
    if (held != null) return held;
    final made = create();
    await customStatement(
      'INSERT OR IGNORE INTO device_identity (id, client_id, private_jwk) '
      'VALUES (1, ?, ?)',
      [made.clientId, made.privateJwk],
    );
    return (await read())!;
  }

  /// Where this device's access log goes, or null when nowhere.
  Future<AuditForwarding?> auditForwarding() async {
    final rows = await customSelect(
      'SELECT site, site_certificate, sent_through, last_attempt, '
      'last_success, last_error FROM audit_forwarding WHERE id = 1',
    ).get();
    if (rows.isEmpty) return null;
    final r = rows.single;
    DateTime? at(String column) {
      final s = r.read<int?>(column);
      return s == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(s * 1000, isUtc: true);
    }

    return AuditForwarding(
      site: r.read<String>('site'),
      siteCertificate: r.read<String?>('site_certificate'),
      sentThrough: r.read<int>('sent_through'),
      lastAttempt: at('last_attempt'),
      lastSuccess: at('last_success'),
      lastError: r.read<String?>('last_error'),
    );
  }

  /// Sends this device's access log to [site] from now on, or to nowhere
  /// when [site] is null. [certificate] is the SHA-256 fingerprint of the
  /// site's own certificate, for a site whose certificate no authority
  /// signed (a phone's). A new site starts from the beginning of the log
  /// this device holds; the same site keeps its place.
  Future<void> setAuditForwardingSite(
    String? site, {
    String? certificate,
  }) async {
    if (site == null) {
      await customStatement('DELETE FROM audit_forwarding WHERE id = 1');
      return;
    }
    await customStatement(
      'INSERT INTO audit_forwarding (id, site, site_certificate) '
      'VALUES (1, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET site = excluded.site, '
      'site_certificate = excluded.site_certificate, '
      'sent_through = CASE WHEN audit_forwarding.site = excluded.site '
      'THEN audit_forwarding.sent_through ELSE 0 END, '
      'last_error = NULL',
      [site, certificate],
    );
  }

  /// Takes the right to send the access log for [hold], unless a send
  /// that took it has not yet run out: one send at a time across every
  /// process and isolate on the store, so no record goes twice because two
  /// sends read the same place. False when no site is set or a send holds
  /// it. One statement, so two claims cannot both win.
  Future<bool> claimAuditForwarding(Duration hold) async {
    final n = await customUpdate(
      "UPDATE audit_forwarding SET busy_until = strftime('%s', 'now') + ? "
      'WHERE id = 1 AND (busy_until IS NULL OR '
      "busy_until < strftime('%s', 'now'))",
      variables: [Variable.withInt(hold.inSeconds)],
      updateKind: UpdateKind.update,
    );
    return n > 0;
  }

  /// Moves the end of the right [claimAuditForwarding] took to [hold] from
  /// now, for a send still going.
  Future<void> renewAuditForwarding(Duration hold) async {
    await customStatement(
      "UPDATE audit_forwarding SET busy_until = strftime('%s', 'now') + ? "
      'WHERE id = 1',
      [hold.inSeconds],
    );
  }

  /// Gives up the right [claimAuditForwarding] took.
  Future<void> releaseAuditForwarding() async {
    await customStatement(
      'UPDATE audit_forwarding SET busy_until = NULL WHERE id = 1',
    );
  }

  /// Records a send to [site]: the place it reached, when it got through,
  /// or [error] when it did not. Nothing when the site was changed or
  /// cleared meanwhile.
  Future<void> recordAuditForwarding(
    String site, {
    required int sentThrough,
    String? error,
  }) async {
    await customStatement(
      'UPDATE audit_forwarding SET sent_through = ?, '
      "last_attempt = strftime('%s', 'now'), "
      "last_success = CASE WHEN ? IS NULL THEN strftime('%s', 'now') "
      'ELSE last_success END, last_error = ? WHERE id = 1 AND site = ?',
      [sentThrough, error, error, site],
    );
  }

  /// Up to [limit] AuditEvents this store holds, after the place [after]
  /// in the order they were written (`audit_outbox`), each with its place.
  Future<List<StoredResource>> auditEventsAfter(
    int after, {
    int limit = 100,
  }) async {
    final rows = await customSelect(
      'SELECT o.seq, o.written_here_unnamed, r.id, r.last_updated, '
      'r.resource FROM audit_outbox o '
      "JOIN resources r ON r.resource_type = 'AuditEvent' AND r.id = o.id "
      'WHERE o.seq > ? ORDER BY o.seq LIMIT ?',
      variables: [Variable.withInt(after), Variable.withInt(limit)],
    ).get();
    return [
      for (final r in rows)
        StoredResource(
          r.read<String>('id'),
          r.read<int>('last_updated'),
          r.read<String>('resource'),
          seq: r.read<int>('seq'),
          writtenHereUnnamed: r.read<int>('written_here_unnamed') == 1,
        ),
    ];
  }

  /// How many AuditEvents this store holds after the place [after].
  Future<int> countAuditEventsAfter(int after) async {
    final row = await customSelect(
      'SELECT count(*) AS c FROM audit_outbox o '
      "JOIN resources r ON r.resource_type = 'AuditEvent' AND r.id = o.id "
      'WHERE o.seq > ?',
      variables: [Variable.withInt(after)],
    ).getSingle();
    return row.read<int>('c');
  }

  /// `lastUpdated`, in milliseconds, of the oldest AuditEvent after the
  /// place [after]: what the retention sweep must keep. Null when none.
  Future<int?> oldestAuditEventAfter(int after) async {
    final row = await customSelect(
      'SELECT min(r.last_updated) AS m FROM audit_outbox o '
      "JOIN resources r ON r.resource_type = 'AuditEvent' AND r.id = o.id "
      'WHERE o.seq > ?',
      variables: [Variable.withInt(after)],
    ).getSingle();
    return row.read<int?>('m');
  }

  /// Drops the places of AuditEvents no longer held (the retention sweep
  /// removed them).
  Future<void> pruneAuditOutbox() async {
    await customStatement(
      'DELETE FROM audit_outbox WHERE NOT EXISTS (SELECT 1 FROM resources r '
      "WHERE r.resource_type = 'AuditEvent' AND r.id = audit_outbox.id)",
    );
  }

  /// Removes the app [clientId], its addresses, and the authorization codes
  /// it holds. Its sessions carry its client_id, and fhirant_server refuses
  /// a session whose app is not registered.
  Future<void> deleteOAuthClient(String clientId) async {
    await transaction(() async {
      await customStatement(
        'DELETE FROM authorization_codes WHERE client_id = ?',
        [clientId],
      );
      await customStatement(
        'DELETE FROM oauth_client_redirects WHERE client_id = ?',
        [clientId],
      );
      await customStatement(
        'DELETE FROM oauth_clients WHERE client_id = ?',
        [clientId],
      );
    });
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Authorization code management methods
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> createAuthorizationCode({
    required String code,
    required String clientId,
    required int userId,
    required String redirectUri,
    required String scope,
    String? codeChallenge,
    String? codeChallengeMethod,
    required DateTime expiresAt,
    int tokenGeneration = 0,
  }) async {
    final expiresAtEpoch = expiresAt.millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      'INSERT INTO authorization_codes '
      '(code, client_id, user_id, redirect_uri, scope, code_challenge, '
      'code_challenge_method, expires_at, token_generation) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        code,
        clientId,
        userId,
        redirectUri,
        scope,
        codeChallenge,
        codeChallengeMethod,
        expiresAtEpoch,
        tokenGeneration,
      ],
    );
  }

  Future<AuthorizationCode?> getAuthorizationCode(String code) async {
    final rows = await customSelect(
      'SELECT * FROM authorization_codes WHERE code = ?',
      variables: [Variable.withString(code)],
    ).get();
    if (rows.isEmpty) return null;
    return AuthorizationCode.fromRow(rows.first);
  }

  Future<void> markAuthorizationCodeUsed(String code) async {
    await customStatement(
      'UPDATE authorization_codes SET used = 1 WHERE code = ?',
      [code],
    );
  }

  /// Marks [code] used and says whether this call was the one that did:
  /// one statement, so two concurrent exchanges of the same code cannot
  /// both succeed (the check and the mark used to be two statements;
  /// fhirant REVIEW-2026-09-17 A16). False when the code was already used
  /// or does not exist.
  Future<bool> consumeAuthorizationCode(String code) async {
    final changed = await customUpdate(
      'UPDATE authorization_codes SET used = 1 WHERE code = ? AND used = 0',
      variables: [Variable.withString(code)],
      updateKind: UpdateKind.update,
    );
    return changed == 1;
  }

  /// Delete expired or used authorization codes (cleanup).
  Future<void> cleanupAuthorizationCodes() async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      'DELETE FROM authorization_codes WHERE used = 1 OR expires_at < ?',
      [now],
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Revoked token management methods
  // ──────────────────────────────────────────────────────────────────────────

  /// Store a revoked token hash with its expiration time.
  Future<void> revokeToken(String tokenHash, DateTime expiresAt) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final expiresAtEpoch = expiresAt.millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      'INSERT OR IGNORE INTO revoked_tokens '
      '(token_hash, revoked_at, expires_at) VALUES (?, ?, ?)',
      [tokenHash, now, expiresAtEpoch],
    );
  }

  /// Revokes [tokenHash] and says whether this call was the one that did:
  /// one statement, so two concurrent uses of the same refresh token cannot
  /// both pass (the revoked check and the revoke used to be two statements
  /// with the new session issued between them; fhirant REVIEW-2026-10-17,
  /// ASVS V15.4.2). False when it was already revoked.
  Future<bool> consumeToken(String tokenHash, DateTime expiresAt) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final changed = await customUpdate(
      'INSERT OR IGNORE INTO revoked_tokens '
      '(token_hash, revoked_at, expires_at) VALUES (?, ?, ?)',
      variables: [
        Variable.withString(tokenHash),
        Variable.withInt(now),
        Variable.withInt(expiresAt.millisecondsSinceEpoch ~/ 1000),
      ],
      updateKind: UpdateKind.insert,
    );
    return changed == 1;
  }

  /// Check whether a token hash has been revoked.
  Future<bool> isTokenRevoked(String tokenHash) async {
    final rows = await customSelect(
      'SELECT 1 FROM revoked_tokens WHERE token_hash = ?',
      variables: [Variable.withString(tokenHash)],
    ).get();
    return rows.isNotEmpty;
  }

  /// Delete expired revoked-token entries (garbage collection).
  Future<void> cleanupRevokedTokens() async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await customStatement(
      'DELETE FROM revoked_tokens WHERE expires_at < ?',
      [now],
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Export job management methods
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> createExportJob({
    required String jobId,
    required String status,
    required String requestUrl,
    required DateTime transactionTime,
    String? resourceTypes,
    DateTime? since,
    required String exportLevel,
    String? patientId,
    String? groupId,
    String? typeFilters,
    String? requestedBy,
    String? fileKey,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final txTime = transactionTime.millisecondsSinceEpoch ~/ 1000;
    final sinceTime =
        since != null ? since.millisecondsSinceEpoch ~/ 1000 : null;
    await customStatement(
      'INSERT INTO export_jobs (job_id, status, request_url, transaction_time, '
      'created_at, resource_types, since, export_level, patient_id, group_id, '
      'type_filters, requested_by, file_key) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        jobId,
        status,
        requestUrl,
        txTime,
        now,
        resourceTypes,
        sinceTime,
        exportLevel,
        patientId,
        groupId,
        typeFilters,
        requestedBy,
        fileKey,
      ],
    );
  }

  Future<ExportJob?> getExportJob(String jobId) async {
    final rows = await customSelect(
      'SELECT * FROM export_jobs WHERE job_id = ?',
      variables: [Variable.withString(jobId)],
    ).get();
    if (rows.isEmpty) return null;
    return ExportJob.fromRow(rows.first);
  }

  Future<void> updateExportJob(
    String jobId, {
    String? status,
    String? outputJson,
    String? errorJson,
    DateTime? completedAt,
  }) async {
    final sets = <String>[];
    final values = <Object?>[];
    if (status != null) {
      sets.add('status = ?');
      values.add(status);
    }
    if (outputJson != null) {
      sets.add('output_json = ?');
      values.add(outputJson);
    }
    if (errorJson != null) {
      sets.add('error_json = ?');
      values.add(errorJson);
    }
    if (completedAt != null) {
      sets.add('completed_at = ?');
      values.add(completedAt.millisecondsSinceEpoch ~/ 1000);
    }
    if (sets.isEmpty) return;
    values.add(jobId);
    await customStatement(
      'UPDATE export_jobs SET ${sets.join(', ')} WHERE job_id = ?',
      values,
    );
  }

  Future<void> deleteExportJob(String jobId) async {
    await customStatement(
      'DELETE FROM export_jobs WHERE job_id = ?',
      [jobId],
    );
  }

  /// The finished jobs (completed, error, cancelled) whose `completed_at` is
  /// before [cutoff]: what an export sweep deletes, files and row.
  Future<List<ExportJob>> finishedExportJobsBefore(DateTime cutoff) async {
    final rows = await customSelect(
      "SELECT * FROM export_jobs WHERE status IN ('completed', 'error', "
      "'cancelled') AND completed_at IS NOT NULL AND completed_at < ?",
      variables: [Variable.withInt(cutoff.millisecondsSinceEpoch ~/ 1000)],
    ).get();
    return rows.map(ExportJob.fromRow).toList();
  }

  /// Every job id in the table, for reconciling the export directory.
  Future<Set<String>> exportJobIds() async {
    final rows = await customSelect('SELECT job_id FROM export_jobs').get();
    return rows.map((r) => r.read<String>('job_id')).toSet();
  }

  /// Marks every job still `pending` or `in_progress` as failed. A job runs
  /// as a future in the server process; after a restart nothing is running
  /// it, and without this it would answer 202 to every poll for ever.
  /// Returns how many were marked.
  Future<int> failStaleExportJobs(String reason) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final error = jsonEncode([
      {
        'resourceType': 'OperationOutcome',
        'issue': [
          {'severity': 'error', 'code': 'exception', 'diagnostics': reason},
        ],
      },
    ]);
    return customUpdate(
      "UPDATE export_jobs SET status = 'error', error_json = ?, "
      "completed_at = ? WHERE status IN ('pending', 'in_progress')",
      variables: [Variable.withString(error), Variable.withInt(now)],
      updates: {},
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Lifecycle
  // ──────────────────────────────────────────────────────────────────────────

  Future<void> initialize() async {
    await customSelect('SELECT 1').get();
  }

  Future<void> clear() async {
    await batch((batch) {
      batch
        ..deleteWhere(resources, (tbl) => const Constant(true))
        ..deleteWhere(resourcesHistory, (tbl) => const Constant(true))
        ..deleteWhere(stringSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(tokenSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(referenceSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(dateSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(numberSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(quantitySearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(uriSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(compositeSearchParameters, (tbl) => const Constant(true))
        ..deleteWhere(specialSearchParameters, (tbl) => const Constant(true));
      // Note: Logs are intentionally NOT cleared to maintain audit trail
    });
  }
}

/// The backup was written by a newer FHIRant than this one.
class BackupSchemaTooNew implements Exception {
  /// Creates the refusal for a backup at [backupVersion].
  const BackupSchemaTooNew(this.backupVersion, this.thisVersion);

  /// The backup's schema version.
  final int backupVersion;

  /// This database's schema version.
  final int thisVersion;

  @override
  String toString() =>
      'This backup was made by a newer FHIRant (schema $backupVersion; this '
      'one is $thisVersion). Update the app, then restore.';
}

/// The passphrase does not open the file, or it is not a FHIRant backup.
class BackupUnreadable implements Exception {
  /// Creates the failure with the cipher's message.
  const BackupUnreadable(this.detail);

  /// What SQLite said.
  final String detail;

  @override
  String toString() =>
      'That passphrase does not open this file, or the file is not a FHIRant '
      'backup.';
}

/// This SQLite build has no cipher, so nothing here can be encrypted.
class NoCipherInThisBuild implements Exception {
  /// Creates the refusal.
  const NoCipherInThisBuild();

  @override
  String toString() =>
      'This build of SQLite has no cipher (PRAGMA cipher answers nothing): a '
      'backup would be written in the clear, so none is written.';
}

/// Where a history page ends: the order key of its last version
/// (`last_updated`, version id, type, id), so the next page starts after it
/// (`getSystemHistory` / `getTypeHistory` `after`).
class HistoryPosition {
  /// A position by its four parts.
  const HistoryPosition({
    required this.lastUpdated,
    required this.versionId,
    required this.resourceType,
    required this.id,
  });

  /// The position of [entry].
  HistoryPosition.of(HistoryEntry entry)
      : this(
          lastUpdated: entry.lastUpdated,
          versionId: entry.versionId,
          resourceType: entry.resourceType,
          id: entry.id,
        );

  /// The version's `meta.lastUpdated`, to the millisecond the store keeps.
  final DateTime lastUpdated;

  /// The version id.
  final String versionId;

  /// The resource type.
  final String resourceType;

  /// The resource id.
  final String id;
}
