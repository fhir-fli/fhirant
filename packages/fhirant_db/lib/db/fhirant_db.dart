import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;

import 'package:drift/drift.dart';
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_db/fhir_r4_db.dart';
import 'package:fhirant_db/db/local_save.dart';
import 'package:fhirant_db/db/server_types.dart';
import 'package:fhirant_db/db/spec_tag.dart';
import 'package:fhirant_db/db/store_cipher.dart';
import 'package:sqlite3/sqlite3.dart' show Database, sqlite3;

/// FHIR ANT server database.
///
/// Whether a backup's row may be restored: the table it is in and the
/// stored resource's JSON. See [FhirAntDb.restoreEncrypted].
typedef BackupRowCheck = Future<bool> Function(String table, String resource);

/// Whether a delete's tombstone in a backup's [table], of [resourceType]/
/// [id], is restored ([FhirAntDb.restoreEncrypted]).
typedef BackupTombstoneCheck = Future<bool> Function(
  String table,
  String resourceType,
  String id,
);

/// Checks a restore repeats inside its merge, for the rows and tombstones
/// of one [resourceType] ([FhirAntDb.restoreEncrypted]).
typedef BackupRecheck = ({
  String resourceType,
  BackupRowCheck row,
  BackupTombstoneCheck tombstone,
});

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

  /// Whether this store is a main server's or the cloud's: who saved each
  /// version is then kept in the version, as its `local-saved-by`
  /// extension ([withLocalSavedBy]), and `version_savers` is not written
  /// (Grey 2026-12-20; a restore of the records alone drops that table,
  /// so the history no longer said who saved anything). HAPI made the same
  /// move for a version's source: `ResourceHistoryTable.java`, "This was
  /// added in 6.8.0 - In the future we should drop
  /// ResourceHistoryProvenanceEntity" (read 2026-12-20). A phone keeps the
  /// table and carries no extension (Grey 2026-12-19): false.
  bool savesSaverInVersion = false;

  @override
  int get schemaVersion => 53;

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
          await _createPeopleTables();
          await _createDeviceInvitationsTable();
          await _createDefinitionGenerationTable();
          await _createDeviceLogRelayTable();
          await _createLiveSubscriptionsTable();
          await _createLiveHereTable();
          await _createClockReadingsTable();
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
      );

  /// The newest version id the store holds of [resourceType]/[id], a
  /// delete's tombstone included, or null when it never held it. Version
  /// ids here count up from 1 (`versionIdAsTime` is false).
  Future<String?> latestVersionId(String resourceType, String id) async {
    const where = ' WHERE resource_type = ? AND id = ?';
    final row = await customSelect(
      'SELECT version_id FROM ${_versionsSql(where)} '
      'ORDER BY CAST(version_id AS INTEGER) DESC LIMIT 1',
      variables: [
        Variable.withString(resourceType),
        Variable.withString(id),
        Variable.withString(resourceType),
        Variable.withString(id),
      ],
    ).getSingleOrNull();
    return row?.read<String>('version_id');
  }

  /// The people phones ask this server to let them sync as, who saved
  /// each version here, and the records a sync holds back (schema 42).
  ///
  /// `person_phones`: one row per phone and person it asked for (Grey
  /// 2026-12-16: a person is made on the phone; when it joins a main
  /// server it asks for their account there, which syncs once an
  /// administrator approves). Simple.org works so: a person registers on
  /// the phone and the server approves them before they sync
  /// (simple-android doc/user-states.md, read 2026-12-16).
  ///
  /// `version_savers`: the person who saved each version here, recorded
  /// with the save ([savedByZoneKey]); a phone sends each version up as
  /// the person who saved it. A server writes none: the version keeps it
  /// ([savesSaverInVersion]).
  ///
  /// `sync_waiting`: records a sync could not send yet (their saver is not
  /// approved above), looked at again on every run past the cursor.
  ///
  /// `sync_refused` (schema 43): changes the level above refused, with its
  /// answer, kept until they go through ([refuseSync]).
  ///
  /// `sync_clashes` (schema 44): each value that lost to a later save, as
  /// this server settled it or the level above told it, kept for an
  /// administrator to review ([addSyncClashes]).
  Future<void> _createPeopleTables() async {
    await customStatement('''
      CREATE TABLE IF NOT EXISTS person_phones (
        person_id TEXT NOT NULL,
        client_id TEXT NOT NULL,
        name TEXT NOT NULL,
        status TEXT NOT NULL
          CHECK (status IN ('waiting', 'approved', 'refused')),
        asked INTEGER NOT NULL,
        decided INTEGER,
        PRIMARY KEY (person_id, client_id)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS version_savers (
        resource_key TEXT NOT NULL,
        version_id TEXT NOT NULL,
        person_id TEXT NOT NULL,
        PRIMARY KEY (resource_key, version_id)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_waiting (
        peer TEXT NOT NULL,
        resource_key TEXT NOT NULL,
        PRIMARY KEY (peer, resource_key)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_refused (
        peer TEXT NOT NULL,
        resource_key TEXT NOT NULL,
        version_id TEXT NOT NULL,
        saved_by TEXT,
        status INTEGER NOT NULL,
        answer TEXT NOT NULL,
        since INTEGER NOT NULL,
        last INTEGER NOT NULL,
        PRIMARY KEY (peer, resource_key)
      )
    ''');
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_clashes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        resource_key TEXT NOT NULL,
        field TEXT NOT NULL,
        kept_from_below INTEGER NOT NULL,
        below_value TEXT,
        above_value TEXT,
        below_at INTEGER,
        above_at INTEGER,
        below_by TEXT,
        above_by TEXT,
        settled_at TEXT,
        sent_by TEXT,
        recorded INTEGER NOT NULL,
        reviewed_by TEXT,
        reviewed_at INTEGER
      )
    ''');
  }

  /// The person the current zone's writes are saved by, or null
  /// ([savedByZoneKey]).
  static String? get _saver {
    final v = Zone.current[savedByZoneKey];
    return v is String && v.isNotEmpty ? v : null;
  }

  Future<void> _recordSaver(fhir.Resource saved, String person) async {
    final id = saved.id?.valueString;
    final version = saved.meta?.versionId?.valueString;
    if (id == null || version == null) return;
    await setVersionSaver('${saved.resourceType}/$id', version, person);
  }

  /// Records [personId] as the saver of version [versionId] of
  /// [resourceKey]; replaces a row already there.
  Future<void> setVersionSaver(
    String resourceKey,
    String versionId,
    String personId,
  ) =>
      customStatement(
        'INSERT INTO version_savers (resource_key, version_id, person_id) '
        'VALUES (?, ?, ?) ON CONFLICT(resource_key, version_id) DO UPDATE '
        'SET person_id = excluded.person_id',
        [resourceKey, versionId, personId],
      );

  /// Who saved each version of [resourceKeys]: by key, then version id. A
  /// key with no recorded saver is absent. Read 400 keys at a time. On a
  /// server ([savesSaverInVersion]) from the versions themselves, their
  /// `local-saved-by` ([localSavedByUrl]); else from `version_savers`.
  Future<Map<String, Map<String, String>>> versionSavers(
    List<String> resourceKeys,
  ) async {
    if (savesSaverInVersion) return _saversInVersions(resourceKeys);
    final out = <String, Map<String, String>>{};
    for (var i = 0; i < resourceKeys.length; i += 400) {
      final chunk = resourceKeys.sublist(i, min(i + 400, resourceKeys.length));
      final rows = await customSelect(
        'SELECT resource_key, version_id, person_id FROM version_savers '
        'WHERE resource_key IN (${List.filled(chunk.length, '?').join(', ')})',
        variables: [for (final k in chunk) Variable.withString(k)],
      ).get();
      for (final r in rows) {
        (out[r.read<String>('resource_key')] ??=
            {})[r.read<String>('version_id')] = r.read<String>('person_id');
      }
    }
    return out;
  }

  /// The records a sync with [peer] held back.
  Future<Set<String>> syncWaiting(String peer) async {
    final rows = await customSelect(
      'SELECT resource_key FROM sync_waiting WHERE peer = ?',
      variables: [Variable.withString(peer)],
    ).get();
    return {for (final r in rows) r.read<String>('resource_key')};
  }

  /// Replaces the records a sync with [peer] holds back with [keys].
  Future<void> setSyncWaiting(String peer, Set<String> keys) =>
      transaction(() async {
        await customStatement(
          'DELETE FROM sync_waiting WHERE peer = ?',
          [peer],
        );
        for (final k in keys) {
          await customStatement(
            'INSERT INTO sync_waiting (peer, resource_key) VALUES (?, ?)',
            [peer, k],
          );
        }
      });

  /// Records that [peer], the level above, refused the change to
  /// [resourceKey] sent up to it, through version [versionId] saved by
  /// [savedBy] (null: not recorded), answering HTTP [status] with
  /// [answer], at [at]. A record refused before keeps when it was first
  /// refused; the rest is replaced. Kept until [clearSyncRefused]: as
  /// DHIS2 keeps a refused upload's conflicts until it goes through
  /// (dhis2-android-sdk workflow.md, "Tracker conflicts").
  Future<void> refuseSync(
    String peer,
    String resourceKey, {
    required String versionId,
    required String? savedBy,
    required int status,
    required String answer,
    required DateTime at,
  }) =>
      customStatement(
        'INSERT INTO sync_refused (peer, resource_key, version_id, saved_by, '
        'status, answer, since, last) VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(peer, resource_key) DO UPDATE SET '
        'version_id = excluded.version_id, saved_by = excluded.saved_by, '
        'status = excluded.status, answer = excluded.answer, '
        'last = excluded.last',
        [
          peer,
          resourceKey,
          versionId,
          savedBy,
          status,
          answer,
          at.millisecondsSinceEpoch,
          at.millisecondsSinceEpoch,
        ],
      );

  /// The changes [peer] refused and that have not gone through since, in
  /// key order.
  Future<List<SyncRefusal>> syncRefused(String peer) async {
    final rows = await customSelect(
      'SELECT * FROM sync_refused WHERE peer = ? ORDER BY resource_key',
      variables: [Variable.withString(peer)],
    ).get();
    DateTime at(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    return [
      for (final r in rows)
        if (r.read<String>('answer') case final answer)
          (
            key: r.read<String>('resource_key'),
            versionId: r.read<String>('version_id'),
            savedBy: r.readNullable<String>('saved_by'),
            status: r.read<int>('status'),
            answer: answer,
            code: firstIssueOf(answer).code,
            diagnostics: firstIssueOf(answer).diagnostics,
            since: at(r.read<int>('since')),
            last: at(r.read<int>('last')),
          ),
    ];
  }

  /// Forgets [peer]'s refusals of [resourceKeys]: they went through.
  Future<void> clearSyncRefused(String peer, List<String> resourceKeys) =>
      transaction(() async {
        for (final k in resourceKeys) {
          await customStatement(
            'DELETE FROM sync_refused WHERE peer = ? AND resource_key = ?',
            [peer, k],
          );
        }
      });

  /// Keeps [clashes], recorded [at], for review (Grey 2026-12-18: each
  /// value that lost to a later save is listed for an administrator, as
  /// ODK Central flags a parallel update for a project manager to review
  /// and mark resolved); returns their ids, in order. A clash kept already
  /// (the same record, field, side kept, times and place settled) is not
  /// kept again; its id is returned.
  Future<List<int>> addSyncClashes(
    List<NewSyncClash> clashes, {
    required DateTime at,
  }) =>
      transaction(() async {
        final ids = <int>[];
        for (final c in clashes) {
          // The same clash told again (a call made again after its answer
          // was lost, or a level above telling it again) is kept once.
          final same = await customSelect(
            'SELECT id FROM sync_clashes WHERE resource_key = ? AND '
            'field = ? AND kept_from_below = ? AND below_at IS ? AND '
            'above_at IS ? AND settled_at IS ?',
            variables: [
              Variable.withString(c.key),
              Variable.withString(c.field),
              Variable.withBool(c.keptFromBelow),
              Variable<int>(c.belowAt),
              Variable<int>(c.aboveAt),
              Variable<String>(c.settledAt),
            ],
          ).getSingleOrNull();
          if (same != null) {
            ids.add(same.read<int>('id'));
            continue;
          }
          ids.add(
            await customInsert(
              'INSERT INTO sync_clashes (resource_key, field, '
              'kept_from_below, below_value, above_value, below_at, '
              'above_at, below_by, above_by, settled_at, sent_by, recorded) '
              'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
              variables: [
                Variable.withString(c.key),
                Variable.withString(c.field),
                Variable.withBool(c.keptFromBelow),
                Variable<String>(c.below),
                Variable<String>(c.above),
                Variable<int>(c.belowAt),
                Variable<int>(c.aboveAt),
                Variable<String>(c.belowBy),
                Variable<String>(c.aboveBy),
                Variable<String>(c.settledAt),
                Variable<String>(c.sentBy),
                Variable.withInt(at.millisecondsSinceEpoch),
              ],
            ),
          );
        }
        return ids;
      });

  /// The clashes not yet reviewed, or with [reviewed] those reviewed;
  /// newest first.
  Future<List<SyncClash>> syncClashes({bool reviewed = false}) async {
    final rows = await customSelect(
      'SELECT * FROM sync_clashes WHERE reviewed_at IS '
      '${reviewed ? 'NOT ' : ''}NULL ORDER BY recorded DESC, id DESC',
    ).get();
    DateTime at(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
    return [
      for (final r in rows)
        (
          id: r.read<int>('id'),
          key: r.read<String>('resource_key'),
          field: r.read<String>('field'),
          keptFromBelow: r.read<int>('kept_from_below') != 0,
          below: r.readNullable<String>('below_value'),
          above: r.readNullable<String>('above_value'),
          belowAt: r.readNullable<int>('below_at'),
          aboveAt: r.readNullable<int>('above_at'),
          belowBy: r.readNullable<String>('below_by'),
          aboveBy: r.readNullable<String>('above_by'),
          settledAt: r.readNullable<String>('settled_at'),
          sentBy: r.readNullable<String>('sent_by'),
          recorded: at(r.read<int>('recorded')),
          reviewedBy: r.readNullable<String>('reviewed_by'),
          reviewedAt: switch (r.readNullable<int>('reviewed_at')) {
            final int ms => at(ms),
            null => null,
          },
        ),
    ];
  }

  /// How many clashes wait for review.
  Future<int> countSyncClashes() async => (await customSelect(
        'SELECT COUNT(*) AS n FROM sync_clashes WHERE reviewed_at IS NULL',
      ).getSingle())
          .read<int>('n');

  /// Marks the clash [id] reviewed by [by] at [at]; false when there is no
  /// such clash or it was reviewed already.
  Future<bool> markSyncClashReviewed(
    int id, {
    required String by,
    required DateTime at,
  }) async =>
      await customUpdate(
        'UPDATE sync_clashes SET reviewed_by = ?, reviewed_at = ? '
        'WHERE id = ? AND reviewed_at IS NULL',
        variables: [
          Variable.withString(by),
          Variable.withInt(at.millisecondsSinceEpoch),
          Variable.withInt(id),
        ],
        updates: const {},
      ) ==
      1;

  /// Records that the phone [clientId] asks to sync as the person
  /// [personId], named [name]; returns where the ask stands. A first ask
  /// waits for an administrator. Asking again changes only the name, and
  /// only while it waits.
  Future<PersonPhoneStatus> askPersonOnPhone(
    String personId,
    String clientId,
    String name,
  ) =>
      transaction(() async {
        await customStatement(
          'INSERT INTO person_phones '
          '(person_id, client_id, name, status, asked) '
          "VALUES (?, ?, ?, 'waiting', strftime('%s', 'now')) "
          'ON CONFLICT(person_id, client_id) DO UPDATE SET name = '
          "CASE WHEN status = 'waiting' THEN excluded.name ELSE name END",
          [personId, clientId, name],
        );
        return (await personPhone(personId, clientId))!.status;
      });

  /// The phone [clientId]'s ask for the person [personId], or null.
  Future<PersonPhone?> personPhone(String personId, String clientId) async {
    final rows = await _personPhoneRows(
      'WHERE p.person_id = ? AND p.client_id = ?',
      [Variable.withString(personId), Variable.withString(clientId)],
    );
    return rows.isEmpty ? null : rows.single;
  }

  /// Every phone's ask, those waiting first, then newest first.
  Future<List<PersonPhone>> personPhones() => _personPhoneRows('', const []);

  Future<List<PersonPhone>> _personPhoneRows(
    String where,
    List<Variable<Object>> variables,
  ) async {
    final rows = await customSelect(
      'SELECT p.*, u.username FROM person_phones p '
      'LEFT JOIN users u ON u.person_id = p.person_id $where '
      "ORDER BY p.status != 'waiting', p.asked DESC",
      variables: variables,
    ).get();
    DateTime at(int seconds) =>
        DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    return [
      for (final r in rows)
        PersonPhone(
          personId: r.read<String>('person_id'),
          clientId: r.read<String>('client_id'),
          name: r.read<String>('name'),
          status: PersonPhoneStatus.values.byName(r.read<String>('status')),
          asked: at(r.read<int>('asked')),
          decided: switch (r.readNullable<int>('decided')) {
            final s? => at(s),
            null => null,
          },
          username: r.readNullable<String>('username'),
        ),
    ];
  }

  /// The account of the person [personId], or null.
  Future<User?> getUserByPersonId(String personId) async {
    final rows = await customSelect(
      'SELECT * FROM users WHERE person_id = ?',
      variables: [Variable.withString(personId)],
    ).get();
    return rows.isEmpty ? null : User.fromRow(rows.first);
  }

  /// Approves the phone [clientId]'s ask to sync as [personId] and
  /// returns the person's account. The first approval makes the account:
  /// its username is the name the phone gave (with " 2", " 3" and so on
  /// when another account has it, or when the name is shorter than a
  /// username may be), its role [role], [canAddPeople] as given, its
  /// password [passwordHash] and
  /// [salt] (one nobody knows: syncing needs none, and the person sets
  /// their own with a claim code to use this server's screens). A later
  /// approval, for another phone, leaves the account as it is. Throws
  /// [StateError] when the phone never asked.
  Future<User> approvePersonPhone(
    String personId,
    String clientId, {
    required String passwordHash,
    required String salt,
    String role = 'clinician',
    bool canAddPeople = false,
  }) =>
      transaction(() async {
        final ask = await personPhone(personId, clientId);
        if (ask == null) {
          throw StateError('$clientId never asked for $personId');
        }
        var user = await getUserByPersonId(personId);
        if (user == null) {
          final name = ask.name.trim();
          final base = name.length > 90 ? name.substring(0, 90) : name;
          for (var n = base.length >= 3 ? 1 : 2; user == null; n++) {
            final username = n == 1 ? base : '$base $n';
            try {
              final id = await createUser(
                username: username,
                passwordHash: passwordHash,
                salt: salt,
                role: role,
              );
              await customStatement(
                // Its password is one nobody knows (own_password 0): it
                // signs in only by an approved phone, until its owner
                // sets one with a claim code.
                'UPDATE users SET person_id = ?, can_add_people = ?, '
                'own_password = 0 WHERE id = ?',
                [personId, canAddPeople, id],
              );
              user = await getUserById(id);
            } on UsernameTaken {
              continue;
            }
          }
        }
        await customStatement(
          "UPDATE person_phones SET status = 'approved', "
          "decided = strftime('%s', 'now') "
          'WHERE person_id = ? AND client_id = ?',
          [personId, clientId],
        );
        return user;
      });

  /// Refuses the phone [clientId]'s ask to sync as [personId].
  Future<void> refusePersonPhone(String personId, String clientId) =>
      customStatement(
        "UPDATE person_phones SET status = 'refused', "
        "decided = strftime('%s', 'now') "
        'WHERE person_id = ? AND client_id = ?',
        [personId, clientId],
      );

  /// One-time codes an administrator makes so one phone can register
  /// itself as a device of this server (`POST /auth/register-device`).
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
        account_key TEXT NOT NULL DEFAULT ($_newAccountKeySql),
        person_id TEXT,
        can_add_people INTEGER NOT NULL DEFAULT 0,
        own_password INTEGER NOT NULL DEFAULT 1
      )
    ''');
    await _createAccountKeyIndex();
    // One account per person (Grey 2026-12-16: one person, one id).
    await customStatement(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_users_person_id '
      'ON users (person_id) WHERE person_id IS NOT NULL',
    );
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

  /// This device's own identity as an app of its receiving server
  /// (`device_identity`: its client_id and private key, made once), and
  /// where its access log goes and how far it has got there
  /// (`audit_forwarding`, schema 34; and, schema 40, how the automatic
  /// upload of records to it last went, `records_*`). Neither travels in a
  /// backup
  /// ([deviceOnlyTables]): a restored copy on another phone is another
  /// device, and must not sign as this one.
  Future<void> _createAuditForwardingTables() async {
    // A change of the receiving server that one administrator asked for
    // and another has yet to approve (schema 53, [requestReceiverChange]).
    await customStatement('''
      CREATE TABLE IF NOT EXISTS receiver_change (
        id INTEGER NOT NULL PRIMARY KEY CHECK (id = 1),
        receiver TEXT,
        receiver_certificate TEXT,
        requested_by TEXT NOT NULL,
        requested_by_name TEXT NOT NULL,
        requested_at INTEGER NOT NULL
      )
    ''');
    // A change to the administrators one asked for and another has yet
    // to approve ([askAdminChange]). AUTOINCREMENT: a number is never
    // used again, so an approval names one change and no later one.
    await customStatement('''
      CREATE TABLE IF NOT EXISTS admin_change (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        kind TEXT NOT NULL,
        target_key TEXT,
        target_name TEXT NOT NULL,
        detail TEXT NOT NULL,
        requested_by TEXT NOT NULL,
        requested_by_name TEXT NOT NULL,
        requested_at INTEGER NOT NULL
      )
    ''');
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
        receiver TEXT NOT NULL,
        receiver_certificate TEXT,
        sent_through INTEGER NOT NULL DEFAULT 0,
        last_attempt INTEGER,
        last_success INTEGER,
        last_error TEXT,
        busy_until INTEGER,
        records_last_attempt INTEGER,
        records_last_success INTEGER,
        records_last_error TEXT
      )
    ''');
    // The order AuditEvents were written in, as a count that only goes up
    // (AUTOINCREMENT: SQLite never reuses a number, sqlite.org/autoinc.html).
    // The place the forwarder keeps is a number here. A time was not a
    // place: `last_updated` is in milliseconds and the store's clock in
    // microseconds, so once a phone's clock was set back every later
    // record shared one millisecond, and a record whose random id sorted
    // before the saved one was never sent (review 2026-12-06: 12, 14 and
    // 23 of 45 reached the main server). CouchDB's change feed keeps its place
    // the same way, by counting (docs.couchdb.org, `_changes`, `since`).
    // A trigger fills it, so every write path counts: the audit queue,
    // a Bundle, a restore. A new version of an AuditEvent takes a new
    // number in place of its old one.
    await customStatement('''
      CREATE TABLE IF NOT EXISTS audit_outbox (
        seq INTEGER PRIMARY KEY AUTOINCREMENT,
        id TEXT NOT NULL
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
        file_key TEXT NOT NULL,
        without_types TEXT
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
  /// ([markSpecFileLoaded]).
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
  /// The order of type and system history ([_historyOrder]: newest first,
  /// ties broken by version, type and id) as an index on each half of the
  /// versions, so a
  /// page is a merge of two index scans and the rows of that page alone.
  /// Without them each page sorted every version the store holds: 3.8-5.5 s
  /// a page of 500 on the 929,047 versions of MIMIC-IV, 5-191 ms with them,
  /// the same rows (measured 2026-11-20,
  /// fhirant_server/tool/sync_cost_2026-11-20/history_keyed.dart).
  Future<void> _createHistoryOrderIndexes() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_resources_history_order ON '
      'resources_history (last_updated, stamp, version_id, resource_type, '
      'id)',
    );
    await customStatement(
      'CREATE INDEX IF NOT EXISTS idx_resources_order ON '
      'resources (last_updated, stamp, version_id, resource_type, id)',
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
        took_version TEXT,
        PRIMARY KEY (peer, resource_key)
      )
    ''');
    // Schema 51: what each person a phone synced as may do at a main
    // server, and where their own take-down stopped ([personReach]).
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_person_reach (
        peer TEXT NOT NULL,
        person_id TEXT NOT NULL,
        scopes TEXT NOT NULL,
        remote_since TEXT,
        PRIMARY KEY (peer, person_id)
      )
    ''');
    // Each time a person left this phone, or lost their access at a main
    // server ([personLeft]); in the order they were recorded.
    await customStatement('''
      CREATE TABLE IF NOT EXISTS sync_person_left (
        n INTEGER PRIMARY KEY AUTOINCREMENT,
        person_id TEXT NOT NULL,
        peer TEXT
      )
    ''');
  }

  /// What [personId] may do at [peer], as it last signed them in on this
  /// phone (their granted scopes, sorted), and where the last take-down as
  /// them that went through stopped in [peer]'s history; null when this
  /// phone never synced as them there. A phone takes down only what the
  /// person syncing may read (FHIR Bulk Data STU2 export.html, read
  /// 2026-12-26: "The FHIR server SHALL limit the data returned to only
  /// those FHIR resources for which the client is authorized"; Grey
  /// 2026-12-26), so each person keeps their own place: one who may read
  /// more than they did starts from the beginning again, and people
  /// taking turns on one phone each go on from their own.
  Future<({List<String> scopes, String? remoteSince})?> personReach(
    String peer,
    String personId,
  ) async {
    final row = await customSelect(
      'SELECT scopes, remote_since FROM sync_person_reach '
      'WHERE peer = ? AND person_id = ?',
      variables: [Variable.withString(peer), Variable.withString(personId)],
    ).getSingleOrNull();
    if (row == null) return null;
    return (
      scopes: (jsonDecode(row.read<String>('scopes')) as List).cast<String>(),
      remoteSince: row.read<String?>('remote_since'),
    );
  }

  /// Every person's [personReach] at [peer], by person id.
  Future<Map<String, List<String>>> peopleReach(String peer) async {
    final rows = await customSelect(
      'SELECT person_id, scopes FROM sync_person_reach WHERE peer = ?',
      variables: [Variable.withString(peer)],
    ).get();
    return {
      for (final r in rows)
        r.read<String>('person_id'):
            (jsonDecode(r.read<String>('scopes')) as List).cast<String>(),
    };
  }

  /// Where the record of people leaving stands now ([personLeft]): a
  /// sync run takes it as it starts, and records nobody who left after.
  Future<int> leftMark() async {
    final row = await customSelect(
      'SELECT COALESCE(MAX(n), 0) AS n FROM sync_person_left',
    ).getSingle();
    return row.read<int>('n');
  }

  /// Records what [personId] may do at [peer] as their sign-in there
  /// granted it ([scopes]): taken as their reach at once, whether or not
  /// the run goes through, so a run that fails takes nothing off the phone
  /// that its people may read. Scopes other than those kept start their
  /// place from the beginning (null). Nothing is recorded, and false is
  /// returned, when they left or lost their access after [since] (a
  /// [leftMark] taken when the run began: a run in another process still
  /// carrying them).
  Future<bool> setPersonScopes(
    String peer,
    String personId, {
    required List<String> scopes,
    required int since,
  }) =>
      transaction(() async {
        if (await _leftAfter(personId, peer, since)) return false;
        final sorted = [...scopes]..sort();
        final kept = await personReach(peer, personId);
        if (kept != null && _same(kept.scopes, sorted)) return true;
        await customStatement(
          'INSERT INTO sync_person_reach (peer, person_id, scopes, '
          'remote_since) VALUES (?, ?, ?, NULL) '
          'ON CONFLICT(peer, person_id) DO UPDATE SET '
          'scopes = excluded.scopes, remote_since = NULL',
          [peer, personId, jsonEncode(sorted)],
        );
        return true;
      });

  /// Records where [personId]'s read of [peer]'s history stopped
  /// ([remoteSince]), read under [readWith]; kept only when those are the
  /// scopes recorded for them now ([setPersonScopes]), so a place read
  /// before a role changed is never kept, and only when they have not left
  /// since [since].
  Future<void> setPersonPlace(
    String peer,
    String personId, {
    required String? remoteSince,
    required List<String> readWith,
    required int since,
  }) =>
      transaction(() async {
        if (await _leftAfter(personId, peer, since)) return;
        final kept = await personReach(peer, personId);
        if (kept == null || !_same(kept.scopes, readWith)) return;
        await customStatement(
          'UPDATE sync_person_reach SET remote_since = ? '
          'WHERE peer = ? AND person_id = ?',
          [remoteSince, peer, personId],
        );
      });

  /// Records that [personId] left this phone (every main server: [peer]
  /// null) or lost their access at [peer], and drops their reach there.
  Future<void> personLeft(String personId, {String? peer}) =>
      transaction(() async {
        await customStatement(
          'INSERT INTO sync_person_left (person_id, peer) VALUES (?, ?)',
          [personId, peer],
        );
        await forgetPersonReach(personId, peer: peer);
      });

  /// Drops [personId]'s [personReach] at [peer], or at every main server
  /// when null ([personLeft] records why).
  Future<void> forgetPersonReach(String personId, {String? peer}) =>
      peer == null
          ? customStatement(
              'DELETE FROM sync_person_reach WHERE person_id = ?',
              [personId],
            )
          : customStatement(
              'DELETE FROM sync_person_reach WHERE person_id = ? AND peer = ?',
              [personId, peer],
            );

  Future<bool> _leftAfter(String personId, String peer, int since) async {
    final row = await customSelect(
      'SELECT 1 FROM sync_person_left WHERE person_id = ? AND n > ? '
      'AND (peer IS NULL OR peer = ?) LIMIT 1',
      variables: [
        Variable.withString(personId),
        Variable.withInt(since),
        Variable.withString(peer),
      ],
    ).getSingleOrNull();
    return row != null;
  }

  static bool _same(List<String> a, List<String> b) {
    final x = a.toSet();
    final y = b.toSet();
    return x.length == y.length && x.containsAll(y);
  }

  /// The keys (`Type/id`) of every record of [types] this store holds, a
  /// delete's tombstone included.
  Future<Set<String>> keysOfTypes(Set<String> types) async {
    if (types.isEmpty) return const {};
    final names = _typesSql(const {}, types, const {})!;
    final rows = await customSelect(
      "SELECT resource_type || '/' || id AS k FROM resources WHERE $names "
      "UNION SELECT resource_type || '/' || id FROM resources_history "
      'WHERE $names',
    ).get();
    return {for (final r in rows) r.read<String>('k')};
  }

  /// Takes [resourceKeys] (`Type/id`) out of this store and out of every
  /// sync's bookkeeping, with no delete recorded: nothing of them is left
  /// to go up, and the level above keeps them as they are. For a phone
  /// whose people may no longer read them (sync/main_server_sync.dart):
  /// Couchbase Lite does the same by default when a user loses access to
  /// a channel, "auto-purged from the local database" (Couchbase Lite 4.1
  /// replication.html, "Auto-purge on Channel Access Revocation", read
  /// 2026-12-26). Their index rows, and those of anything they contain,
  /// go with them, as a restore replaces them.
  ///
  /// Every table it empties is announced once it commits ([_announce]), so
  /// a screen watching the records drops them (Scarab security, measured
  /// 2026-12-27: an open chart kept showing them).
  Future<void> removeLocally(List<String> resourceKeys) async {
    if (resourceKeys.isEmpty) return;
    await transaction(() async {
      for (final key in resourceKeys) {
        final slash = key.indexOf('/');
        final type = key.substring(0, slash);
        final id = key.substring(slash + 1);
        for (final table in FhirDb.searchTableNames) {
          await customStatement(
            'DELETE FROM "$table" WHERE resource_type = ? AND id = ?',
            [type, id],
          );
          await customStatement(
            'DELETE FROM "$table" WHERE resource_type LIKE ? '
            'AND id >= ? AND id < ?',
            ['#%', '$key#', '$key\$'],
          );
        }
        for (final table in ['resources', 'resources_history']) {
          await customStatement(
            'DELETE FROM $table WHERE resource_type = ? AND id = ?',
            [type, id],
          );
        }
        for (final table in _bookkeepingByKey) {
          await customStatement(
            'DELETE FROM $table WHERE resource_key = ?',
            [key],
          );
        }
      }
    });
    _announce(_removedLocallyFrom);
  }

  /// The tables [removeLocally] deletes from.
  static const List<String> _removedLocallyFrom = [
    ...FhirDb.searchTableNames,
    'resources',
    'resources_history',
    ..._bookkeepingByKey,
  ];

  /// The tables that hold a record's sync bookkeeping by its key.
  static const List<String> _bookkeepingByKey = [
    'version_savers',
    'sync_waiting',
    'sync_refused',
    'sync_pairs',
    // The values that lost to a later save hold the record's own fields
    // (review of 2026-12-26).
    'sync_clashes',
  ];

  /// Tells drift's watchers (stream queries, `tableUpdates`; Scarab's
  /// change stream) that [tables] changed. A write through
  /// `customStatement` does not: drift 2.36.0 connection_user.dart,
  /// customStatement, verbatim: "This method does not update stream
  /// queries on this drift database. ... You can also call
  /// [markTablesUpdated] manually after awaiting [customStatement]." By
  /// name, since most of these tables are not drift tables. Called after
  /// the write commits.
  void _announce(Iterable<String> tables) =>
      notifyUpdates({for (final table in tables) TableUpdate(table)});

  /// Each live-update Subscription's owner and how many events it has had
  /// (schema 47). The owner is the server's statement of who created it,
  /// never the client's, so it lives here and not in the resource, where a
  /// PUT could set it.
  ///
  /// Subscriptions R5 Backport STU 1.1.0 errors.html, "Handling Errors as
  /// a Server" (read 2026-12-21, verbatim): "A server SHALL: Increment the
  /// eventsSinceSubscriptionStart counter internally." R4B
  /// SubscriptionStatus.eventsSinceSubscriptionStart is "Events since the
  /// Subscription was created", so the count outlives a restart of the
  /// server and is kept here, not in memory.
  Future<void> _createLiveSubscriptionsTable() => customStatement('''
        CREATE TABLE IF NOT EXISTS live_subscriptions (
          subscription_id TEXT PRIMARY KEY,
          events INTEGER NOT NULL DEFAULT 0,
          owner TEXT
        )
      ''');

  /// Records [owner] as the owner of the live-update Subscription
  /// [subscriptionId] when it has none; an owner already recorded stays,
  /// and so does the count. One statement, so two first writes at once
  /// cannot both win.
  Future<void> setLiveOwner(String subscriptionId, String owner) =>
      customStatement(
        'INSERT INTO live_subscriptions (subscription_id, owner) VALUES (?, ?) '
        'ON CONFLICT(subscription_id) DO UPDATE '
        'SET owner = COALESCE(live_subscriptions.owner, excluded.owner)',
        [subscriptionId, owner],
      );

  /// The owner [setLiveOwner] recorded for [subscriptionId], or null.
  Future<String?> liveOwnerOf(String subscriptionId) async {
    final rows = await customSelect(
      'SELECT owner FROM live_subscriptions WHERE subscription_id = ?',
      variables: [Variable.withString(subscriptionId)],
    ).get();
    return rows.isEmpty ? null : rows.first.read<String?>('owner');
  }

  /// The live-update Subscriptions [owner] owns ([setLiveOwner]), as the
  /// owner was recorded.
  Future<List<String>> liveSubscriptionsOwnedBy(String owner) async {
    final rows = await customSelect(
      'SELECT subscription_id FROM live_subscriptions WHERE owner = ?',
      variables: [Variable.withString(owner)],
    ).get();
    return [for (final r in rows) r.read<String>('subscription_id')];
  }

  /// Counts one more event for the live-update Subscription
  /// [subscriptionId] and returns its number: one more than the last, 1
  /// for the first. One statement, so two events counted together never
  /// share a number.
  Future<int> countLiveEvent(String subscriptionId) async {
    final row = await customSelect(
      'INSERT INTO live_subscriptions (subscription_id, events) VALUES (?, 1) '
      'ON CONFLICT(subscription_id) DO UPDATE SET events = events + 1 '
      'RETURNING events',
      variables: [Variable.withString(subscriptionId)],
    ).getSingle();
    return row.read<int>('events');
  }

  /// How many events the live-update Subscription [subscriptionId] has
  /// had; 0 when none.
  Future<int> liveEventsOf(String subscriptionId) async {
    final rows = await customSelect(
      'SELECT events FROM live_subscriptions WHERE subscription_id = ?',
      variables: [Variable.withString(subscriptionId)],
    ).get();
    return rows.isEmpty ? 0 : rows.first.read<int>('events');
  }

  /// Forgets [subscriptionId]'s owner and count, once it is deleted.
  Future<void> forgetLiveSubscription(String subscriptionId) => customStatement(
        'DELETE FROM live_subscriptions WHERE subscription_id = ?',
        [subscriptionId],
      );

  /// On a phone, the live-update Subscription it made at each main server
  /// for each person (schema 48): one per person per phone, so a person
  /// signing in again binds the one they had rather than leaving another
  /// on the main server counting events for nobody.
  Future<void> _createLiveHereTable() => customStatement('''
        CREATE TABLE IF NOT EXISTS live_here (
          peer TEXT NOT NULL,
          person TEXT NOT NULL,
          subscription_id TEXT NOT NULL,
          PRIMARY KEY (peer, person)
        )
      ''');

  /// The live-update Subscription this phone made at [peer] for [person],
  /// or null.
  Future<String?> liveHereOf(String peer, String person) async {
    final rows = await customSelect(
      'SELECT subscription_id FROM live_here WHERE peer = ? AND person = ?',
      variables: [Variable.withString(peer), Variable.withString(person)],
    ).get();
    return rows.isEmpty ? null : rows.first.read<String>('subscription_id');
  }

  /// Records [subscriptionId] as the live-update Subscription this phone
  /// made at [peer] for [person], in place of any before it.
  Future<void> setLiveHere(String peer, String person, String subscriptionId) =>
      customStatement(
        'INSERT INTO live_here (peer, person, subscription_id) '
        'VALUES (?, ?, ?) ON CONFLICT(peer, person) DO UPDATE '
        'SET subscription_id = excluded.subscription_id',
        [peer, person, subscriptionId],
      );

  /// Forgets the live-update Subscription this phone made for [person] at
  /// [peer], or at every main server when [peer] is null.
  Future<void> forgetLiveHere(String person, {String? peer}) => peer == null
      ? customStatement('DELETE FROM live_here WHERE person = ?', [person])
      : customStatement(
          'DELETE FROM live_here WHERE peer = ? AND person = ?',
          [peer, person],
        );

  /// How far another clock read from this device's (schema 49): the level
  /// above's, from the `Date` of its answers, and each phone's, from the
  /// time it signed its sign-in at. One row per [source], the latest.
  Future<void> _createClockReadingsTable() => customStatement('''
        CREATE TABLE IF NOT EXISTS clock_readings (
          source TEXT PRIMARY KEY,
          kind TEXT NOT NULL,
          ahead_ms INTEGER NOT NULL,
          read_at_ms INTEGER NOT NULL
        )
      ''');

  /// Records that [source]'s clock read [ahead] ahead of this device's
  /// (behind when negative) at [readAt], by this device's clock, in place
  /// of its reading before. [kind] is `server` (the level above) or
  /// `phone`.
  Future<void> recordClockReading({
    required String source,
    required String kind,
    required Duration ahead,
    required DateTime readAt,
  }) =>
      customStatement(
        'INSERT INTO clock_readings (source, kind, ahead_ms, read_at_ms) '
        'VALUES (?, ?, ?, ?) ON CONFLICT(source) DO UPDATE SET '
        'kind = excluded.kind, ahead_ms = excluded.ahead_ms, '
        'read_at_ms = excluded.read_at_ms',
        [source, kind, ahead.inMilliseconds, readAt.millisecondsSinceEpoch],
      );

  /// Every clock reading taken at or after [since] and no later than
  /// [until], by this device's clock. A reading stamped after [until] was
  /// taken while this clock read ahead and has since been set back: how
  /// far the others read then says nothing of the clock now (review
  /// 2026-12-23: set back from 12 hours ahead, the readings stamped
  /// tomorrow kept the warning up for 13 hours).
  Future<List<({String source, String kind, Duration ahead, DateTime readAt})>>
      clockReadingsSince(DateTime since, {DateTime? until}) async {
    final rows = await customSelect(
      'SELECT source, kind, ahead_ms, read_at_ms FROM clock_readings '
      'WHERE read_at_ms >= ? AND read_at_ms <= ?',
      variables: [
        Variable.withInt(since.millisecondsSinceEpoch),
        Variable.withInt(
          (until ?? DateTime.now()).millisecondsSinceEpoch,
        ),
      ],
    ).get();
    return [
      for (final r in rows)
        (
          source: r.read<String>('source'),
          kind: r.read<String>('kind'),
          ahead: Duration(milliseconds: r.read<int>('ahead_ms')),
          readAt: DateTime.fromMillisecondsSinceEpoch(
            r.read<int>('read_at_ms'),
            isUtc: true,
          ),
        ),
    ];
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

  /// The roles an account can have.
  static const Set<String> accountRoles = {
    'admin',
    'clinician',
    'registration',
    'readonly',
  };

  /// Tables whose rows a backup does not carry and a restore leaves alone:
  /// what they hold describes the device that wrote them, not the record
  /// or the server's accounts. The search parameter indexer's lease
  /// (fhir_db 0.16) names a run on the device that wrote the backup; a
  /// copied one would read as a run here.
  static const Set<String> deviceOnlyTables = {
    'sync_lease',
    'device_identity',
    'audit_forwarding',
    'receiver_change',
    // A waiting change to the administrators names who asked: one a
    // backup brought would be approved here as asked by someone who never
    // asked it.
    'admin_change',
    'audit_outbox',
    // A code signs in as the account it names, for minutes: one
    // administrator restored a code for the other, signed in with it and
    // approved their own change (review 2027-01-01).
    'authorization_codes',
    'client_assertion_jtis',
    'device_invitations',
    'definition_generation',
    'device_log_relay',
    // This device's clock against others': it describes the clock here.
    'clock_readings',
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

  /// When a `$sync` with [peer] last completed ([setSyncCursor]), UTC, to
  /// the second; null when none has.
  Future<DateTime?> syncLastRun(String peer) async {
    final row = await customSelect(
      'SELECT last_run FROM sync_peers WHERE peer = ?',
      variables: [Variable.withString(peer)],
    ).getSingleOrNull();
    final seconds = row?.read<int?>('last_run');
    return seconds == null
        ? null
        : DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true);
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
  /// (`Type/id`) at on each side, or null when it has never been synced
  /// ([SyncPair]).
  Future<SyncPair?> syncPair(
    String peer,
    String resourceKey,
  ) async {
    final row = await customSelect(
      'SELECT local_version, remote_version, took_version FROM sync_pairs '
      'WHERE peer = ? AND resource_key = ?',
      variables: [Variable.withString(peer), Variable.withString(resourceKey)],
    ).getSingleOrNull();
    if (row == null) return null;
    return _pairOf(row);
  }

  /// [syncPair] for each of [resourceKeys] in one query: the keys that
  /// were synced before, with their pairs; a key never synced is absent.
  /// At most 500 keys, the size of a sync's page.
  Future<Map<String, SyncPair>> syncPairs(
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
      'SELECT resource_key, local_version, remote_version, took_version '
      'FROM sync_pairs '
      'WHERE peer = ? AND resource_key IN '
      '(${List.filled(resourceKeys.length, '?').join(', ')})',
      variables: [
        Variable.withString(peer),
        for (final k in resourceKeys) Variable.withString(k),
      ],
    ).get();
    return {
      for (final row in rows) row.read<String>('resource_key'): _pairOf(row),
    };
  }

  static SyncPair _pairOf(QueryRow row) => (
        local: row.read<String?>('local_version'),
        remote: row.read<String?>('remote_version'),
        took: row.read<String?>('took_version'),
      );

  /// Records the versions a `$sync` with [peer] left [resourceKey] at
  /// ([SyncPair]). Without [took], the version taken stays as it was.
  Future<void> setSyncPair(
    String peer,
    String resourceKey, {
    required String? local,
    required String? remote,
    String? took,
  }) async {
    await customStatement(
      'INSERT INTO sync_pairs (peer, resource_key, local_version, '
      'remote_version, took_version) VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(peer, resource_key) DO UPDATE SET '
      'local_version = excluded.local_version, '
      'remote_version = excluded.remote_version'
      '${took == null ? '' : ', took_version = excluded.took_version'}',
      [peer, resourceKey, local, remote, took],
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
    // What each person a phone synced as may do above, and their place;
    // who left it.
    'sync_person_reach',
    'sync_person_left',
    // Who may sync from which phone, who saved each version, and what waits
    // for its person: a row planted by a restore nobody proved would
    // approve a person on a phone, or send records up as someone (review
    // 2026-12-16).
    'person_phones',
    'version_savers',
    'sync_waiting',
    'sync_refused',
    // Lost values with patient data in them, and who reviewed them.
    'sync_clashes',
    // Whose each live-update Subscription is, and how many events it has
    // had: a row planted by a restore would make someone its owner.
    'live_subscriptions',
    // Which Subscription this phone binds for each person: a planted row
    // binds nothing (the main server checks the owner), but it is the
    // phone's own state, not a record.
    'live_here',
  };

  /// [versionSavers] on a server: each version's `local-saved-by`, read by
  /// SQLite's JSON functions, so no version is parsed here.
  Future<Map<String, Map<String, String>>> _saversInVersions(
    List<String> resourceKeys,
  ) async {
    final out = <String, Map<String, String>>{};
    for (var i = 0; i < resourceKeys.length; i += 400) {
      final pairs = [
        for (final k in resourceKeys.sublist(
          i,
          min(i + 400, resourceKeys.length),
        ))
          if (k.indexOf('/') case final slash when slash > 0)
            (k.substring(0, slash), k.substring(slash + 1)),
      ];
      if (pairs.isEmpty) continue;
      final where = ' WHERE (resource_type, id) IN '
          "(VALUES ${List.filled(pairs.length, '(?, ?)').join(', ')})";
      final keyVars = [
        for (final (type, id) in pairs) ...[
          Variable.withString(type),
          Variable.withString(id),
        ],
      ];
      final rows = await customSelect(
        "SELECT v.resource_type || '/' || v.id AS key, v.version_id, "
        "(SELECT json_extract(e.value, '\$.valueUri') FROM "
        "json_each(json_extract(v.resource, '\$.meta.extension')) AS e "
        "WHERE json_extract(e.value, '\$.url') = ? LIMIT 1) AS person "
        'FROM ${_versionsSql(where)} AS v',
        variables: [
          Variable.withString(localSavedByUrl),
          ...keyVars,
          ...keyVars,
        ],
      ).get();
      for (final r in rows) {
        final person = r.read<String?>('person');
        if (person == null) continue;
        (out[r.read<String>('key')] ??= {})[r.read<String>('version_id')] =
            person;
      }
    }
    return out;
  }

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
        // let whoever opens the backup sign in to its receiving server as
        // this device.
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
  /// A backup from another schema is refused ([BackupOtherSchema]). A
  /// wrong passphrase, or a file that is not a backup, is
  /// [BackupUnreadable]. Returns the number of resources
  /// restored.
  ///
  /// With [withServerState] false only the FHIR record comes in: the
  /// [serverStateTables] (accounts, OAuth client pins, revoked tokens,
  /// export jobs, specification loads) are left as they are.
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
  /// network. With [admitTombstone], each tombstone is passed to it, table,
  /// type and id, the same way (the server adds no delete to a signed note
  /// it holds).
  ///
  /// With [recheckInMerge], the backup's rows and tombstones of that one
  /// resource type are passed to its checks a second time inside the
  /// merge's transaction, just before anything is written: what [admit]
  /// decided from the store as it stood during the screening is decided
  /// again from the store as it stands at the merge (review 2026-12-28: a
  /// note signed between the two was written over). Its checks read this
  /// store only; they do not wait on the network.
  Future<int> restoreEncrypted(
    String path,
    String passphrase, {
    bool withServerState = true,
    BackupRowCheck? admit,
    BackupTombstoneCheck? admitTombstone,
    BackupRecheck? recheckInMerge,
    Restorer? restoredBy,
    bool Function(List<String> systemScopes)? relays,
    void Function(RestoredAccess added)? onAccess,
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
    // [copyEncrypted] writes the file with [storeCipherLegacy].
    final int version;
    try {
      final raw = sqlite3.open(path);
      try {
        _configureBackup(raw, passphrase, storeCipherLegacy);
        version = raw.select('PRAGMA user_version').first.values.first! as int;
        // `user_version` alone reads as 0 from a file the key does not
        // open; the schema read is what fails.
        raw.select('SELECT count(*) FROM sqlite_master');
      } finally {
        raw.close();
      }
    } catch (e) {
      throw BackupUnreadable('$e');
    }
    if (version != schemaVersion) {
      throw BackupOtherSchema(version, schemaVersion);
    }

    await _attachBackup(path, passphrase, storeCipherLegacy);
    try {
      await _requireRowsUnderTheirOwnKeys();
      if (admit != null) await _screenBackup(admit);
      if (admitTombstone != null) await _screenTombstones(admitTombstone);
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
        if (recheckInMerge != null) {
          await _screenBackup(
            recheckInMerge.row,
            onlyType: recheckInMerge.resourceType,
          );
          await _screenTombstones(
            recheckInMerge.tombstone,
            onlyType: recheckInMerge.resourceType,
          );
        }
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
          // Only the index rows of a resource the backup holds (or of
          // something one contains): a row for any other record came in
          // beside that record's own, so a held record was found by a
          // search for what the backup's row said (review 2026-12-29).
          await customStatement(
            'INSERT INTO main."$table" SELECT * FROM bk."$table" x '
            'WHERE (x.resource_type, x.id) IN '
            '(SELECT resource_type, id FROM bk.resources) '
            "OR (x.resource_type LIKE '#%' AND EXISTS ( "
            'SELECT 1 FROM bk.resources r '
            "WHERE x.id >= r.resource_type || '/' || r.id || '#' "
            r"AND x.id < r.resource_type || '/' || r.id || '$'))",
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
        // Whether administrator accounts and phones the backup brings
        // wait for an administrator here ([Restorer]): counted before
        // anything is merged.
        final byAdministrator = await _isCountedAdministrator(restoredBy);
        final hold = withServerState &&
            await _holdsRestoredAdministrators(byAdministrator);
        final administered = await countedAdministrators() > 0;
        final appsBefore = {
          for (final a in await getOAuthClients()) a.clientId,
        };
        final usersBefore = {
          for (final r in await customSelect('SELECT id FROM main.users').get())
            r.read<int>('id'),
        };
        final phonesBefore = {
          for (final r in await customSelect(
            'SELECT person_id, client_id FROM main.person_phones',
          ).get())
            (r.read<String>('person_id'), r.read<String>('client_id')),
        };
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
        if (hold) {
          await _holdRestoredAdministrators(
            byAdministrator ? restoredBy : null,
            usersBefore: usersBefore,
            phonesBefore: phonesBefore,
          );
        }
        // A phone it approved for somebody who had an account here
        // already asks again, whoever they are: one administrator
        // restored an approval of their own phone for a clinician, signed
        // in as them and changed a note they had signed (HIPAA review
        // 2027-01-01).
        if (administered) {
          await _holdRestoredPhones(
            usersBefore: usersBefore,
            phonesBefore: phonesBefore,
          );
        }
        final relaysHeld = hold && relays != null
            ? await _holdRestoredRelays(
                byAdministrator ? restoredBy : null,
                appsBefore: appsBefore,
                relays: relays,
              )
            : const <String>[];
        // An approval whose person has no account here (the backup's
        // account was left out: its username or key is taken) asks again,
        // so an administrator sees it and approving makes the account
        // (review 2026-12-16: it stayed approved, with no account).
        await customStatement(
          "UPDATE main.person_phones SET status = 'waiting', decided = NULL "
          "WHERE status = 'approved' AND NOT EXISTS "
          '(SELECT 1 FROM main.users u WHERE u.person_id = '
          'main.person_phones.person_id)',
        );
        if (onAccess != null) {
          onAccess(
            RestoredAccess(
              accounts: [
                for (final u in await getAllUsers())
                  if (!usersBefore.contains(u.id)) u,
              ],
              phones: [
                for (final p in await personPhones())
                  if (!phonesBefore.contains((p.personId, p.clientId))) p,
              ],
              relaysHeld: relaysHeld,
            ),
          );
        }
        final n = await customSelect('SELECT count(*) AS c FROM bk.resources')
            .getSingle();
        return n.read<int>('c');
      });
      // Every table it may have written, announced ([_announce]).
      _announce(tables.intersection(backupTables));
      // Every row: the connection's analysis_limit would make this the
      // approximate refresh, and a restore rewrote every table.
      await analyzeFully();
      return restored;
    } finally {
      await customStatement('DETACH DATABASE bk');
    }
  }

  /// Passes every delete's tombstone in the attached backup `bk` (each row
  /// with `deleted` set in a table keyed by resource type and id) to
  /// [admit], and deletes the rows it refuses.
  Future<void> _screenTombstones(
    BackupTombstoneCheck admit, {
    String? onlyType,
  }) async {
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
      if (!columns.containsAll(['deleted', 'resource_type', 'id'])) continue;
      var after = 0;
      while (true) {
        final rows = await customSelect(
          'SELECT rowid AS r, resource_type, id FROM bk."$table" '
          'WHERE rowid > ? AND deleted = 1'
          '${onlyType == null ? '' : ' AND resource_type = ?'} '
          'ORDER BY rowid LIMIT $page',
          variables: [
            Variable.withInt(after),
            if (onlyType != null) Variable.withString(onlyType),
          ],
        ).get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          after = row.read<int>('r');
          if (await admit(
            table,
            row.read<String>('resource_type'),
            row.read<String>('id'),
          )) {
            continue;
          }
          await customStatement(
            'DELETE FROM bk."$table" WHERE rowid = ?',
            [after],
          );
        }
      }
    }
  }

  /// Every row of the attached backup that holds a resource under a type
  /// and id holds that resource: its JSON names the same type and id, or
  /// the file is not one this software wrote ([BackupUnreadable]). The
  /// merge writes a row under its key, and each check reads the resource
  /// (review 2026-12-28: a past version keyed to a signed note, its JSON
  /// naming another record, was judged as that other record and added to
  /// the note; a current row keyed the same way moved the note's search
  /// entries to another patient). A delete's row holds a skeleton and is
  /// not read as a resource ([_screenBackup]).
  Future<void> _requireRowsUnderTheirOwnKeys() async {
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
      if (!columns.containsAll(['resource', 'resource_type', 'id'])) continue;
      final live = columns.contains('deleted') ? ' AND deleted = 0' : '';
      var after = 0;
      while (true) {
        final rows = await customSelect(
          'SELECT rowid AS r, resource, resource_type, id FROM bk."$table" '
          'WHERE rowid > ?$live ORDER BY rowid LIMIT $page',
          variables: [Variable.withInt(after)],
        ).get();
        if (rows.isEmpty) break;
        for (final row in rows) {
          after = row.read<int>('r');
          final type = row.read<String>('resource_type');
          final id = row.read<String>('id');
          Object? held;
          try {
            held = jsonDecode(row.read<String>('resource'));
          } on FormatException {
            held = null;
          }
          if (held is! Map ||
              held['resourceType'] != type ||
              held['id'] != id) {
            throw BackupUnreadable(
              'a row of $table stored as $type/$id does not hold that '
              'resource',
            );
          }
        }
      }
    }
  }

  /// Passes every row of every table in the attached backup `bk` that has a
  /// `resource` column, tombstones aside, to [admit], a page at a time, and
  /// deletes the rows it
  /// refuses. A refused current version (`resources`) takes its index rows,
  /// and those of what it contains, with it: the merge copies the backup's
  /// index rows wholesale. With [onlyType], only the rows of that resource
  /// type, in the tables keyed by type and id.
  Future<void> _screenBackup(BackupRowCheck admit, {String? onlyType}) async {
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
      if (onlyType != null && !keyed) continue;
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
          'WHERE rowid > ?$live'
          '${onlyType == null ? '' : ' AND resource_type = ?'} '
          'ORDER BY rowid LIMIT $page',
          variables: [
            Variable.withInt(after),
            if (onlyType != null) Variable.withString(onlyType),
          ],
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
    // An account with any other role is left out. Nothing makes one, and
    // `device` is what a server signed in as itself is: an account
    // restored with it signed in by password and changed anyone's signed
    // note (review 2027-01-01).
    final roles = accountRoles.map((r) => "'$r'").join(', ');
    const columns = 'username, password_hash, salt, role, active, '
        'created_at, last_login, scopes, failed_login_count, locked_until, '
        'patient_id, awaiting_owner_until, claim_password_hash, claim_salt, '
        'claim_code, account_key, person_id, can_add_people, own_password';
    // New usernames whose id is free keep it.
    await customStatement(
      'INSERT INTO main.users (id, $columns) '
      'SELECT b.id, ${columns.split(', ').map((c) => 'b.$c').join(', ')} '
      'FROM bk.users b '
      'WHERE b.role IN ($roles) AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.username = b.username) '
      'AND NOT EXISTS (SELECT 1 FROM main.users m WHERE m.id = b.id) '
      'AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.account_key = b.account_key) '
      // One account per person: the one here is kept, as for a username.
      'AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.person_id = b.person_id)',
    );
    // New usernames whose id is taken get the next one.
    await customStatement(
      'INSERT INTO main.users ($columns) '
      'SELECT ${columns.split(', ').map((c) => 'b.$c').join(', ')} '
      'FROM bk.users b '
      'WHERE b.role IN ($roles) AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.username = b.username) '
      'AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.account_key = b.account_key) '
      // One account per person: the one here is kept, as for a username.
      'AND NOT EXISTS '
      '(SELECT 1 FROM main.users m WHERE m.person_id = b.person_id)',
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

  /// Saves [resource] only if the newest version held of it (a delete's
  /// record included) is still [judged]: null for a record never held.
  /// Throws [ChangedMeanwhile], writing nothing, when it is not. The read
  /// and the save are one transaction.
  ///
  /// For a request that reads a record, decides from what it read whether
  /// the change is allowed, and then saves: [judged] is the version read
  /// before deciding, so a change that landed in between is not written
  /// over unjudged (review 2026-12-28: an amendment and a label change sent
  /// together left a signed note without its amendment).
  ///
  /// [stillAllowed] runs in that transaction, after the version check and
  /// before the save, and throws to stop the save: for a decision that
  /// rests on OTHER records too, which the version of this one does not
  /// cover (review 2026-12-29: a staff record was made at an id a note
  /// came to name while the request was under way). Nothing else writes
  /// between it and the save.
  Future<fhir.Resource> saveResourceIfStill(
    fhir.Resource resource, {
    required String? judged,
    String? ifMatchVersion,
    bool mergeTags = true,
    Future<void> Function()? stillAllowed,
  }) =>
      transaction(() async {
        final now = await latestVersionId(
          resource.resourceTypeString,
          resource.id?.valueString ?? '',
        );
        if (now != judged) throw ChangedMeanwhile(judged: judged, now: now);
        await stillAllowed?.call();
        return saveResource(
          resource,
          ifMatchVersion: ifMatchVersion,
          mergeTags: mergeTags,
        );
      });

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
  ///
  /// Inside a zone that carries [savedByZoneKey], the person it names is
  /// recorded as the saver of the new version, in the same transaction
  /// ([versionSavers]): in the version itself on a server
  /// ([savesSaverInVersion]).
  ///
  /// Outside a zone that carries [keepLocalSaveZoneKey] (a sync's own
  /// writes), the local-save extensions are dropped (local_save.dart).
  Future<fhir.Resource> saveResource(
    fhir.Resource resource, {
    String? ifMatchVersion,
    bool mergeTags = true,
    bool asServer = false,
  }) {
    Future<fhir.Resource> save() => fhirDao.saveResource(
          _stamped(_localSaveChecked(resource)),
          ifMatchVersion: ifMatchVersion,
          mergeTags: mergeTags,
          asServer: asServer,
        );
    final person = _saver;
    if (person == null || savesSaverInVersion) return save();
    return transaction(() async {
      final saved = await save();
      await _recordSaver(saved, person);
      return saved;
    });
  }

  /// See [FhirDao.saveResources]: a first version is stored once, and a
  /// stored resource's row moves into history as it is replaced.
  ///
  /// [asServer] is for the server's own writes, the specification load:
  /// only such a save writes a tag in `FhirDao.serverOwnedTags`.
  ///
  /// A bulk load (the access log's batches, the specification, sample
  /// data) records no saver, on a server or a phone: the access log's
  /// batch is written from whichever zone flushes it, and was stamped as
  /// that person's, other people's events with it (review 2026-12-20,
  /// reproduced: 462 of 466 events).
  Future<bool> saveResources(
    List<fhir.Resource> resourcesList, {
    bool asServer = false,
  }) =>
      fhirDao.saveResources(
        [for (final r in resourcesList) _localSaveChecked(r)],
        asServer: asServer,
      );

  /// [resource] with who saved it ([withLocalSavedBy]), on a server
  /// ([savesSaverInVersion]) when a person signed in saves it and it is
  /// not a sync's own write ([keepLocalSaveZoneKey]), which carries its
  /// own; else itself.
  fhir.Resource _stamped(fhir.Resource resource) {
    final person = _saver;
    if (!savesSaverInVersion ||
        person == null ||
        Zone.current[keepLocalSaveZoneKey] == true) {
      return resource;
    }
    return fhir.Resource.fromJson(
      withLocalSavedBy(resource.toJson(), person),
    );
  }

  /// [resource] without the local-save extensions, unless a sync is
  /// writing it ([keepLocalSaveZoneKey]): no other client sets them.
  static fhir.Resource _localSaveChecked(fhir.Resource resource) {
    if (Zone.current[keepLocalSaveZoneKey] == true) return resource;
    // The typed meta, so a save with none (nearly every one) costs no
    // toJson.
    final ext = resource.meta?.extension_;
    if (ext == null ||
        !ext.any(
          (e) => e.url.valueString?.startsWith(localSaveExtensionBase) ?? false,
        )) {
      return resource;
    }
    return fhir.Resource.fromJson(withoutLocalSave(resource.toJson()));
  }

  /// Saves [resourcesList] in one transaction and returns each as stored
  /// (version, lastUpdated), in the order given; a failure is thrown and
  /// nothing is stored. See [FhirDao.saveResourceList]: a handful of
  /// statements for the whole list, where [saveResource] makes about five
  /// per resource.
  /// Inside a zone that carries [savedByZoneKey], records its person as
  /// the saver of each, in the same transaction.
  Future<List<fhir.Resource>> saveResourceList(
    List<fhir.Resource> input,
  ) {
    final resourcesList = [
      for (final r in input) _stamped(_localSaveChecked(r)),
    ];
    final person = _saver;
    if (person == null || savesSaverInVersion) {
      return fhirDao.saveResourceList(resourcesList);
    }
    return transaction(() async {
      final saved = await fhirDao.saveResourceList(resourcesList);
      for (final r in saved) {
        await _recordSaver(r, person);
      }
      return saved;
    });
  }

  /// Which of [resourcesList] the store already holds a current version of,
  /// as `Type/id` keys. One query; a resource with no id is held by nothing.
  /// The specification load asks before each chunk, so it fills what is
  /// missing and overwrites nothing (REVIEW-2026-09-17 S3b).
  Future<Set<String>> heldKeys(List<fhir.Resource> resourcesList) async {
    final wanted = [
      for (final r in resourcesList)
        if (r.id?.valueString != null)
          (r.resourceType.toString(), r.id!.valueString!),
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

  /// Writes a delete's tombstone over [resourceType]/[id] when the record
  /// stands deleted here already, as the next version, with
  /// [tombstoneMeta] (its local-save extensions) when a sync writes it
  /// ([keepLocalSaveZoneKey]); its version id, or null when the record is
  /// not deleted here (never held, or present).
  ///
  /// Only a sync between our servers writes one: the level above keeps a
  /// delete it was sent of a record it had deleted itself, as each server
  /// keeps every version (Grey 2026-12-19), so both have both deletes and
  /// date the record's delete alike (review 2026-12-20: each kept its own
  /// and the two disagreed). A REST DELETE of a deleted record writes
  /// nothing (R4B http.html, delete, read 2026-12-20: "Performing this
  /// interaction on a resource that is already deleted has no effect").
  Future<String?> addTombstoneOverDelete(
    fhir.R4ResourceType resourceType,
    String id, {
    Map<String, dynamic>? tombstoneMeta,
  }) async {
    final version = await transaction(() async {
      final type = resourceType.toString();
      final present = await customSelect(
        'SELECT 1 FROM resources WHERE resource_type = ? AND id = ?',
        variables: [Variable.withString(type), Variable.withString(id)],
      ).getSingleOrNull();
      if (present != null) return null;
      final latest = await latestVersionId(type, id);
      if (latest == null) return null;
      final last = await customSelect(
        'SELECT deleted FROM resources_history WHERE resource_type = ? '
        'AND id = ? AND version_id = ?',
        variables: [
          Variable.withString(type),
          Variable.withString(id),
          Variable.withString(latest),
        ],
      ).getSingleOrNull();
      if (last == null || last.read<bool>('deleted') != true) return null;
      // The tombstone as fhir_db 0.17.1 deleteResource writes it
      // (fhir_dao.dart): the next version, meta with the DELETED tag.
      final next = '${BigInt.parse(latest) + BigInt.one}';
      final now = await versionStamp();
      final meta =
          Zone.current[keepLocalSaveZoneKey] == true ? tombstoneMeta : null;
      await customStatement(
        'INSERT INTO resources_history (resource_type, id, version_id, '
        'resource, last_updated, stamp, deleted) '
        'VALUES (?, ?, ?, ?, ?, ?, 1)',
        [
          type,
          id,
          next,
          jsonEncode({
            'resourceType': type,
            'id': id,
            'meta': {
              ...?meta,
              'versionId': next,
              'lastUpdated': now.toIso8601String(),
              'tag': [
                ...?(meta?['tag'] as List?),
                {'system': HistoryEntry.deletedTagSystem, 'code': 'DELETED'},
              ],
            },
          }),
          now.millisecondsSinceEpoch,
          now.microsecondsSinceEpoch,
        ],
      );
      final person = _saver;
      if (person != null && !savesSaverInVersion) {
        await setVersionSaver('$type/$id', next, person);
      }
      return next;
    });
    if (version != null) {
      _announce(const ['resources_history', 'version_savers']);
    }
    return version;
  }

  /// [deleteResource], only if the newest version held is still [judged]:
  /// [saveResourceIfStill] for a delete (review 2026-12-28: a draft's
  /// delete, allowed while it was a draft, deleted it after it was signed
  /// meanwhile). Throws [ChangedMeanwhile] otherwise, deleting nothing.
  Future<bool> deleteResourceIfStill(
    fhir.R4ResourceType resourceType,
    String id, {
    required String? judged,
    String? ifMatchVersion,
  }) =>
      transaction(() async {
        final now = await latestVersionId(resourceType.toString(), id);
        if (now != judged) throw ChangedMeanwhile(judged: judged, now: now);
        return deleteResource(resourceType, id, ifMatchVersion: ifMatchVersion);
      });

  /// Inside a zone that carries [savedByZoneKey], records its person as
  /// the saver of the delete's version, in the same transaction: in the
  /// tombstone on a server ([savesSaverInVersion]), else in
  /// `version_savers`.
  ///
  /// [tombstoneMeta] goes into the delete's tombstone (fhir_db 0.16.7) when
  /// a sync is writing it ([keepLocalSaveZoneKey]): its local-save
  /// extensions.
  Future<bool> deleteResource(
    fhir.R4ResourceType resourceType,
    String id, {
    String? ifMatchVersion,
    Map<String, dynamic>? tombstoneMeta,
  }) {
    final person = _saver;
    final sync = Zone.current[keepLocalSaveZoneKey] == true;
    Future<bool> delete() => fhirDao.deleteResource(
          resourceType,
          id,
          ifMatchVersion: ifMatchVersion,
          tombstoneMeta: sync
              ? tombstoneMeta
              // Who deleted it, in the delete's own version, on a server
              // ([savesSaverInVersion]).
              : savesSaverInVersion && person != null
                  ? withLocalSavedBy(const {}, person)['meta']
                      as Map<String, dynamic>
                  : null,
        );
    if (person == null || savesSaverInVersion) return delete();
    return transaction(() async {
      final deleted = await delete();
      if (deleted) {
        final version = await latestVersionId(resourceType.toString(), id);
        if (version != null) {
          await setVersionSaver('$resourceType/$id', version, person);
        }
      }
      return deleted;
    });
  }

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
  Future<List<PagedVersion>> getTypeHistory(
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
  ///
  /// [without] leaves out every version of those resource types: the
  /// types the caller may not read (the server's access log for anyone
  /// but its administrators), so the page and the total hold what the
  /// caller may see. [only], for a caller who may read some types alone,
  /// keeps just those types, and the records [alsoKeys] (`Type/id`) they
  /// may read in a type they may not (their own staff records).
  Future<List<PagedVersion>> getSystemHistory({
    DateTime? since,
    DateTime? at,
    int? count,
    int? offset,
    HistoryPosition? after,
    CompartmentScope? compartment,
    Set<String> without = const {},
    Set<String>? only,
    Set<String> alsoKeys = const {},
  }) =>
      _historyPage(
        since: since,
        at: at,
        count: count,
        offset: offset,
        after: after,
        compartment: compartment,
        without: without,
        only: only,
        alsoKeys: alsoKeys,
      );

  /// The ids of [type] any version of which, deletes included, holds
  /// [text] in its JSON: candidates a caller then reads and judges (a
  /// person's own staff records, auth/own_staff_read.dart in
  /// fhirant_server, by their person id and their Practitioner's id).
  Future<Set<String>> idsHoldingText(
    fhir.R4ResourceType type,
    String text,
  ) async {
    final rows = await customSelect(
      'SELECT id FROM resources WHERE resource_type = ? '
      'AND instr(resource, ?) > 0 '
      'UNION SELECT id FROM resources_history WHERE resource_type = ? '
      'AND instr(resource, ?) > 0',
      variables: [
        Variable.withString('$type'),
        Variable.withString(text),
        Variable.withString('$type'),
        Variable.withString(text),
      ],
    ).get();
    return {for (final r in rows) r.read<String>('id')};
  }

  /// The total [getSystemHistory] pages over.
  Future<int> countSystemHistory({
    DateTime? since,
    DateTime? at,
    CompartmentScope? compartment,
    Set<String> without = const {},
    Set<String>? only,
    Set<String> alsoKeys = const {},
  }) =>
      _historyCount(
        since: since,
        at: at,
        compartment: compartment,
        without: without,
        only: only,
        alsoKeys: alsoKeys,
      );

  /// The SQL condition on which versions a history keeps, or null for
  /// all: none of the resource types [without]; with [only], just those
  /// types and the records [alsoKeys] (`Type/id`) whatever their type. Each
  /// name is checked (a type's letters; an id as R4B datatypes.html `id`)
  /// and goes into the SQL as a literal, as the compartment's types do.
  static String? _typesSql(
    Set<String> without,
    Set<String>? only,
    Set<String> alsoKeys,
  ) {
    String names(Iterable<String> values, String what, RegExp form) {
      for (final v in values) {
        if (!form.hasMatch(v)) {
          throw ArgumentError.value(v, what, 'not a resource type or key');
        }
      }
      return (values.toList()..sort()).map((v) => "'$v'").join(', ');
    }

    final type = RegExp(r'^[A-Za-z]+$');
    final key = RegExp(r'^[A-Za-z]+/[A-Za-z0-9\-.]{1,64}$');
    final keyList = '(${names(alsoKeys, 'alsoKeys', key)})';
    final conditions = [
      if (without.isNotEmpty)
        'resource_type NOT IN (${names(without, 'without', type)})',
      if (only != null)
        '(${[
          'resource_type IN (${names(only, 'only', type)})',
          if (alsoKeys.isNotEmpty) "resource_type || '/' || id IN $keyList",
        ].join(' OR ')})',
    ];
    return conditions.isEmpty ? null : conditions.join(' AND ');
  }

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
  /// schema 14 stores each current version there only). `stamp` is the
  /// version's save time in microseconds (fhir_db 0.17.0), which orders the
  /// versions saved in one millisecond. The type and time
  /// predicates are written inside each half so both
  /// `(resource_type, last_updated)` indexes serve the type and the
  /// `_since` time (the `_at` time is a `stamp`, which those indexes do
  /// not hold); the variables are the same in each half
  /// ([_historyVariables] repeats them).
  static String _versionsSql(String where) =>
      '(SELECT resource_type, id, version_id, resource, last_updated, '
      'stamp, deleted FROM resources_history$where '
      'UNION ALL '
      'SELECT resource_type, id, version_id, resource, last_updated, '
      'stamp, 0 AS deleted FROM resources$where)';

  /// The rows of type or system history as SQL: `_at` is, for each
  /// resource, the first version in history order among those saved at or
  /// before that instant, to the microsecond (as fhir_db 0.17.0
  /// `getHistory` cuts `_at`: a version saved later in the millisecond
  /// `_at` names was not yet current); `_since` is a range. The page is
  /// `LIMIT/OFFSET` on the ordered rows, and the count is `count(*)` over
  /// the same rows.
  ///
  /// `_at` was a join to the latest `last_updated` per resource, which
  /// holds milliseconds: a resource saved twice in one millisecond came
  /// back as two current versions.
  String _historySql({
    required String select,
    required String? resourceType,
    required DateTime? since,
    required DateTime? at,
    CompartmentScope? compartment,
    Set<String> without = const {},
    Set<String>? only,
    Set<String> alsoKeys = const {},
  }) {
    final member =
        compartment == null ? null : _historyCompartmentSql(compartment);
    final notTypes = _typesSql(without, only, alsoKeys);
    final typeCond = [
      if (resourceType != null) 'resource_type = ?',
      if (notTypes != null) notTypes,
    ].join(' AND ');
    if (at != null) {
      final inner = [if (typeCond.isNotEmpty) typeCond, 'stamp <= ?'];
      final sub = _versionsSql(' WHERE ${inner.join(' AND ')}');
      return 'SELECT $select FROM ( '
          'SELECT v.*, ROW_NUMBER() OVER ( '
          'PARTITION BY v.resource_type, v.id '
          'ORDER BY v.last_updated DESC, v.stamp DESC, v.version_id DESC '
          ') AS rn FROM $sub v) rh WHERE rh.rn = 1'
          '${member == null ? '' : ' AND $member'}';
    }
    final inner = [
      if (typeCond.isNotEmpty) typeCond,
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
  /// type and the instant (in microseconds) twice; the range form binds
  /// type, `_since` and [after]'s five columns twice; then the
  /// compartment's focal id twice.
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
      if (at != null)
        for (var half = 0; half < 2; half++) ...[
          if (type != null) type,
          Variable.withInt(at.microsecondsSinceEpoch),
        ]
      else
        for (var half = 0; half < 2; half++) ...[
          if (type != null) type,
          if (since != null) Variable.withInt(since.millisecondsSinceEpoch),
          if (after != null) ...[
            Variable.withInt(after.lastUpdated.millisecondsSinceEpoch),
            Variable.withInt(after.stamp),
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
  /// "sorted with oldest versions last"), by `last_updated` and, inside one
  /// millisecond, by `stamp`, the save time in microseconds (fhir_db
  /// 0.17.0; the version id is text, and ordered alone it put version 9
  /// above version 10 of a record saved twice in a millisecond). Then
  /// version, type and id, so the order is total and `OFFSET` pages neither
  /// repeat nor skip a version that shares its instant and version id with
  /// another (2,786 groups shared a millisecond and version id in the
  /// MIMIC-IV load, measured 2026-11-20).
  static const _historyOrder = 'rh.last_updated DESC, rh.stamp DESC, '
      'rh.version_id DESC, rh.resource_type DESC, rh.id DESC';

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
    Set<String> without = const {},
    Set<String>? only,
    Set<String> alsoKeys = const {},
  }) {
    final notTypes = _typesSql(without, only, alsoKeys);
    final where = [
      if (resourceType != null) 'resource_type = ?',
      if (notTypes != null) notTypes,
      if (since != null) 'last_updated >= ?',
      if (after != null)
        '(last_updated, stamp, version_id, resource_type, id) < (?, ?, ?, ?, ?)',
    ];
    final cond = where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}';
    return 'WITH k AS ( '
        "SELECT 'h' AS src, rowid AS rid, last_updated AS lu, stamp AS st, "
        'version_id AS vid, resource_type AS t, id AS i '
        'FROM resources_history$cond '
        'UNION ALL '
        "SELECT 'r', rowid, last_updated, stamp, version_id, resource_type, "
        'id FROM resources$cond '
        'ORDER BY 3 DESC, 4 DESC, 5 DESC, 6 DESC, 7 DESC$limit) '
        'SELECT h.resource_type, h.id, h.version_id, h.resource, '
        'h.last_updated, h.stamp, h.deleted, k.lu, k.st, k.vid, k.t, k.i '
        'FROM k JOIN resources_history h '
        "ON k.src = 'h' AND h.rowid = k.rid "
        'UNION ALL '
        'SELECT r.resource_type, r.id, r.version_id, r.resource, '
        'r.last_updated, r.stamp, 0, k.lu, k.st, k.vid, k.t, k.i '
        "FROM k JOIN resources r ON k.src = 'r' AND r.rowid = k.rid "
        'ORDER BY 8 DESC, 9 DESC, 10 DESC, 11 DESC, 12 DESC';
  }

  Future<List<PagedVersion>> _historyPage({
    String? resourceType,
    DateTime? since,
    DateTime? at,
    int? count,
    int? offset,
    HistoryPosition? after,
    CompartmentScope? compartment,
    Set<String> without = const {},
    Set<String>? only,
    Set<String> alsoKeys = const {},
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
        without: without,
        only: only,
        alsoKeys: alsoKeys,
      );
    } else {
      sql = '${_historySql(
        select: 'rh.*',
        resourceType: resourceType,
        since: since,
        at: at,
        compartment: compartment,
        without: without,
        only: only,
        alsoKeys: alsoKeys,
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
      for (final data in rows.map((row) => resourcesHistory.map(row.data)))
        PagedVersion(HistoryEntry.fromRow(data, r4Model), stamp: data.stamp),
    ];
  }

  Future<int> _historyCount({
    String? resourceType,
    DateTime? since,
    DateTime? at,
    CompartmentScope? compartment,
    Set<String> without = const {},
    Set<String>? only,
    Set<String> alsoKeys = const {},
  }) async {
    final row = await customSelect(
      _historySql(
        select: 'count(*) AS c',
        resourceType: resourceType,
        since: since,
        at: at,
        compartment: compartment,
        without: without,
        only: only,
        alsoKeys: alsoKeys,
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

  /// Replaces a user's stored password hash and salt.
  Future<void> updatePassword(int id, String passwordHash, String salt) async {
    await customStatement(
      'UPDATE users SET password_hash = ?, salt = ? WHERE id = ?',
      [passwordHash, salt, id],
    );
  }

  /// Puts the account in wait for its owner until [until]: [passwordHash]
  /// and [salt] replace its password (the caller makes them from a secret
  /// nobody keeps), and any password the owner already sent is dropped.
  /// An administrator's reset (OWASP ASVS 5.0.0 V6.4.6).
  ///
  /// Not the last administrator who counts ([_notLastActiveAdmin]): false,
  /// and nothing written, then.
  Future<bool> awaitOwner(
    int id,
    String passwordHash,
    String salt,
    DateTime until,
  ) async {
    final changed = await customUpdate(
      'UPDATE users SET password_hash = ?, salt = ?, awaiting_owner_until = ?, '
      'claim_password_hash = NULL, claim_salt = NULL, claim_code = NULL '
      'WHERE id = ? AND $_notLastActiveAdmin',
      variables: [
        Variable.withString(passwordHash),
        Variable.withString(salt),
        Variable.withInt(_epochSeconds(until)!),
        Variable.withInt(id),
      ],
      updateKind: UpdateKind.update,
    );
    return changed == 1;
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
  ///
  /// With [apply] false nothing is approved: the answer is what approving
  /// would be, and a code that does not match still drops the password
  /// (an administrator asking another to approve an administrator's
  /// password, [askAdminChange]). With [dropOnWrongCode] false a code that
  /// does not match drops nothing: the code of an approval asked earlier,
  /// when the owner has since sent again.
  Future<ClaimApproval> approveClaim(
    int id,
    String code, {
    bool apply = true,
    bool dropOnWrongCode = true,
  }) =>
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
          if (!dropOnWrongCode) return ClaimApproval.wrongCode;
          await customStatement(
            'UPDATE users SET claim_password_hash = NULL, claim_salt = NULL, '
            'claim_code = NULL WHERE id = ?',
            [id],
          );
          return ClaimApproval.wrongCode;
        }
        if (!apply) return ClaimApproval.approved;
        await customStatement(
          'UPDATE users SET password_hash = claim_password_hash, '
          'salt = claim_salt, awaiting_owner_until = NULL, own_password = 1, '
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
      "(SELECT COUNT(*) FROM users WHERE role = 'admin' AND active = 1) <= 1) "
      // Nor the last administrator who counts ([_countedAdministratorWhere]
      // of the row being changed): an administrator nobody can sign in as
      // is no one left (review 2026-12-31: the one usable administrator
      // demoted themself beside one waiting for its owner, and none was
      // left).
      'AND NOT ($_countedAdministratorWhere AND '
      '$_countedAdministrators <= 1)';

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
          'UPDATE users SET password_hash = ?, salt = ?, own_password = 1, '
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

  /// Whether the account may add people: write other people's staff
  /// records ([User.canAddPeople]).
  Future<void> setCanAddPeople(int id, bool canAddPeople) async {
    await customStatement(
      'UPDATE users SET can_add_people = ? WHERE id = ?',
      [canAddPeople, id],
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
      // A new key is a new phone: what the old key's holder was approved
      // to sync as goes with it (review 2026-12-31: an administrator put
      // their own key on the other administrator's phone and signed in as
      // them by its approval). So does an approval with no registration
      // under this id, which only a backup brings (review 2026-12-31: a
      // device joined under that id took it over).
      await customStatement(
        'DELETE FROM person_phones WHERE client_id = ? AND NOT EXISTS '
        '(SELECT 1 FROM oauth_clients c WHERE c.client_id = ? AND '
        'c.jwks IS ? AND c.jwks_uri IS ?)',
        [clientId, clientId, jwks, jwksUri],
      );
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
  // This device's identity, and its access log sent to a receiving server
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
      'SELECT receiver, receiver_certificate, sent_through, last_attempt, '
      'last_success, last_error, records_last_attempt, '
      'records_last_success, records_last_error '
      'FROM audit_forwarding WHERE id = 1',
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
      receiver: r.read<String>('receiver'),
      receiverCertificate: r.read<String?>('receiver_certificate'),
      sentThrough: r.read<int>('sent_through'),
      lastAttempt: at('last_attempt'),
      lastSuccess: at('last_success'),
      lastError: r.read<String?>('last_error'),
      recordsLastAttempt: at('records_last_attempt'),
      recordsLastSuccess: at('records_last_success'),
      recordsLastError: r.read<String?>('records_last_error'),
    );
  }

  /// Sends this device's access log to [receiver] from now on, or to
  /// nowhere when [receiver] is null. [certificate] is the SHA-256
  /// fingerprint of the receiving server's own certificate, for one whose
  /// certificate no authority signed (a phone's). A new receiving server
  /// starts from the beginning of the log this device holds; the same one
  /// keeps its place.
  Future<void> setAuditForwardingReceiver(
    String? receiver, {
    String? certificate,
  }) async {
    if (receiver == null) {
      await customStatement('DELETE FROM audit_forwarding WHERE id = 1');
      return;
    }
    await customStatement(
      'INSERT INTO audit_forwarding (id, receiver, receiver_certificate) '
      'VALUES (1, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET receiver = excluded.receiver, '
      'receiver_certificate = excluded.receiver_certificate, '
      'sent_through = CASE WHEN audit_forwarding.receiver = '
      'excluded.receiver '
      'THEN audit_forwarding.sent_through ELSE 0 END, '
      'last_error = NULL, '
      'records_last_attempt = CASE WHEN audit_forwarding.receiver = '
      'excluded.receiver THEN audit_forwarding.records_last_attempt END, '
      'records_last_success = CASE WHEN audit_forwarding.receiver = '
      'excluded.receiver THEN audit_forwarding.records_last_success END, '
      'records_last_error = NULL',
      [receiver, certificate],
    );
  }

  /// The change of the receiving server that waits for another
  /// administrator, or null.
  Future<ReceiverChange?> receiverChange() async {
    final rows = await customSelect(
      'SELECT receiver, receiver_certificate, requested_by, '
      'requested_by_name, requested_at FROM receiver_change WHERE id = 1 '
      'AND requested_at > ?',
      variables: [Variable.withInt(_changeCutoff())],
    ).get();
    if (rows.isEmpty) return null;
    final r = rows.single;
    return ReceiverChange(
      receiver: r.readNullable<String>('receiver'),
      receiverCertificate: r.readNullable<String>('receiver_certificate'),
      requestedBy: r.read<String>('requested_by'),
      requestedByName: r.read<String>('requested_by_name'),
      requestedAt: r.read<DateTime>('requested_at'),
    );
  }

  /// Sets the receiving server when none is set, as
  /// [setAuditForwardingReceiver] does, and answers null. With one set,
  /// nothing changes: the ask ([receiver] null to send nowhere) is kept
  /// for another administrator to approve ([approveReceiverChange]),
  /// replacing an earlier one, and is answered. An ask for what is set
  /// already drops any that waits and answers null.
  ///
  /// One administrator could point the server at any address, and what
  /// that address sent down was taken as the level above's (Grey
  /// 2026-12-30: stored once, changed only with a second administrator;
  /// NIST SP 800-53 Rev 5 CA-3, CM-5, AC-5, read 2026-12-28).
  Future<ReceiverChange?> requestReceiverChange(
    String? receiver, {
    required String by,
    required String byName,
    String? certificate,
  }) =>
      transaction(() async {
        final set = await auditForwarding();
        if (set == null) {
          await customStatement('DELETE FROM receiver_change');
          if (receiver != null) {
            await setAuditForwardingReceiver(
              receiver,
              certificate: certificate,
            );
          }
          return null;
        }
        if (set.receiver == receiver &&
            set.receiverCertificate == certificate) {
          await customStatement('DELETE FROM receiver_change');
          return null;
        }
        await customStatement(
          'INSERT OR REPLACE INTO receiver_change (id, receiver, '
          'receiver_certificate, requested_by, requested_by_name, '
          "requested_at) VALUES (1, ?, ?, ?, ?, strftime('%s', 'now'))",
          [receiver, certificate, by, byName],
        );
        return receiverChange();
      });

  /// Drops the change that waits; says whether one did.
  Future<bool> cancelReceiverChange() async {
    final changed = await customUpdate(
      'DELETE FROM receiver_change',
      updateKind: UpdateKind.delete,
    );
    return changed > 0;
  }

  /// The administrator [by] approves the change that waits, which they
  /// saw as [receiver] and [certificate]: it becomes the receiving
  /// server. Refused, with nothing changed, when none waits or another
  /// does now ([ReceiverApproval.otherChange]), and when [by] is not
  /// another administrator ([ReceiverApproval.notAnother],
  /// [_isAnotherAdministrator]).
  ///
  /// Another administrator is another person because the administrators
  /// themselves change only with a second one's approval once there are
  /// two ([askAdminChange]): one who asks cannot make an account to
  /// approve with. A line of who made whom (users.vouched_by, walked here
  /// until 2026-12-31) did not hold: an administrator who was not the
  /// first made two accounts, asked as one and approved as the other
  /// (scratchpad lock/probe_siblings.log, 201 201 202 200).
  Future<ReceiverApproval> approveReceiverChange(
    String? receiver, {
    required String by,
    String? certificate,
  }) =>
      transaction(() async {
        final change = await receiverChange();
        if (change == null ||
            change.receiver != receiver ||
            change.receiverCertificate != certificate) {
          return ReceiverApproval.otherChange;
        }
        if (!await _isAnotherAdministrator(by, change.requestedBy)) {
          return ReceiverApproval.notAnother;
        }
        await setAuditForwardingReceiver(receiver, certificate: certificate);
        await customStatement('DELETE FROM receiver_change');
        return ReceiverApproval.approved;
      });

  /// Seconds since the epoch before which a waiting change has ended
  /// ([AdminChange.lifetime]).
  static int _changeCutoff() =>
      DateTime.now().subtract(AdminChange.lifetime).millisecondsSinceEpoch ~/
      1000;

  /// Which accounts are administrators whose approval counts as a second
  /// person's: active, with the administrator role, and able to sign in
  /// with a password of their own or an approved phone. Not one waiting
  /// for its owner, nor one a phone approval made whose phones are all
  /// refused or gone (its password nobody knows): neither can be used by
  /// anybody, and counting it would leave the one other administrator
  /// waiting for an approval that never comes.
  static const _countedAdministratorWhere =
      "role = 'admin' AND active = 1 AND awaiting_owner_until IS NULL "
      'AND (own_password = 1 OR EXISTS (SELECT 1 FROM person_phones p '
      'JOIN oauth_clients c ON c.client_id = p.client_id '
      "WHERE p.person_id = users.person_id AND p.status = 'approved' "
      // A phone signs a person in only while it is registered as a
      // device (auth/client_credentials.dart checkAssertion).
      'AND c.device = 1)) '
      'AND $_scopesApprove';

  /// Whether the row's scopes let it list and approve the changes that
  /// wait (`GET /admin/changes` needs `r` and its approval `c`, on a path
  /// whose type is `admin`; fhirant_server SmartScopeEnforcer). None
  /// stored are the role's, which do. An administrator whose scopes do
  /// not was counted and could approve nothing (HIPAA review 2027-01-01).
  /// A `patient/` scope on an account with no patient refuses every
  /// request (authorizeRequest).
  static const _scopesApprove = "(scopes IS NULL OR scopes = '' OR "
      "(EXISTS (SELECT 1 FROM $_eachScope WHERE value GLOB 'user/[*].*[c*]*' "
      "OR value GLOB 'system/[*].*[c*]*' OR value GLOB 'user/admin.*[c*]*' "
      "OR value GLOB 'system/admin.*[c*]*') AND "
      "EXISTS (SELECT 1 FROM $_eachScope WHERE value GLOB 'user/[*].*[r*]*' "
      "OR value GLOB 'system/[*].*[r*]*' OR value GLOB 'user/admin.*[r*]*' "
      "OR value GLOB 'system/admin.*[r*]*') AND "
      'NOT (patient_id IS NULL AND EXISTS '
      "(SELECT 1 FROM $_eachScope WHERE value GLOB 'patient/*'))))";

  static const _eachScope = 'json_each(CASE WHEN json_valid(scopes) '
      "THEN scopes ELSE '[]' END)";

  static const _countedAdministrators =
      '(SELECT COUNT(*) FROM users WHERE $_countedAdministratorWhere)';

  /// How many administrators count for a second approval
  /// ([_countedAdministrators]).
  Future<int> countedAdministrators() async {
    final row =
        await customSelect('SELECT $_countedAdministrators AS n').getSingle();
    return row.read<int>('n');
  }

  /// Runs [act], in one transaction with the count, when fewer than two
  /// administrators count ([countedAdministrators]): one administrator
  /// changes the administrators alone (Grey 2026-12-31: the first is
  /// trusted, as with the receiving server). Null, with nothing run, when
  /// two or more do: the change is asked for instead ([askAdminChange]).
  Future<T?> unlessTwoAdministrators<T extends Object>(
    Future<T> Function() act,
  ) =>
      transaction(() async {
        if (await countedAdministrators() >= 2) return null;
        return act();
      });

  /// Runs [act], a change that need not name an administrator but may take
  /// one out of the count (refusing or removing the only phone an
  /// administrator signs in by, [_countedAdministratorWhere]), in one
  /// transaction with the count before and after. It is undone, and
  /// nothing changed, when it would leave no administrator who counts
  /// ([AdministratorsGuard.lastAdministrator]), and, with [mayAsk], when
  /// it would take one out while two or more count
  /// ([AdministratorsGuard.asks]: it is asked for instead). [lost] are the
  /// accounts it took out, by key and username.
  Future<({AdministratorsGuard outcome, List<(String, String)> lost})>
      guardAdministrators(
    Future<void> Function() act, {
    required bool mayAsk,
  }) async {
    Future<List<(String, String)>> counted() async => [
          for (final r in await customSelect(
            'SELECT account_key, username FROM users '
            'WHERE $_countedAdministratorWhere',
          ).get())
            (r.read<String>('account_key'), r.read<String>('username')),
        ];
    var lost = <(String, String)>[];
    try {
      await transaction(() async {
        final before = await counted();
        await act();
        final after = {for (final a in await counted()) a.$1};
        lost = [
          for (final a in before)
            if (!after.contains(a.$1)) a,
        ];
        if (before.isNotEmpty && after.isEmpty) {
          throw const _Undone(AdministratorsGuard.lastAdministrator);
        }
        if (mayAsk && before.length >= 2 && lost.isNotEmpty) {
          throw const _Undone(AdministratorsGuard.asks);
        }
      });
    } on _Undone catch (e) {
      return (outcome: e.outcome, lost: lost);
    }
    return (outcome: AdministratorsGuard.made, lost: lost);
  }

  /// Whether the account [by] may approve what [requestedBy] asked: it is
  /// not the same account, and it is an administrator who counts
  /// ([_countedAdministrators]).
  Future<bool> _isAnotherAdministrator(String by, String requestedBy) async {
    if (by == requestedBy) return false;
    final row = await customSelect(
      'SELECT 1 FROM users WHERE account_key = ? AND '
      '$_countedAdministratorWhere',
      variables: [Variable.withString(by)],
    ).getSingleOrNull();
    return row != null;
  }

  /// Keeps a change to the administrators for another administrator to
  /// approve ([takeAdminChange]) and answers it. [by] and [byName] are who
  /// asks (their account's key and username).
  ///
  /// Each change gives or takes administrator control: an administrator
  /// alone could make accounts to stand for a second person, or remove
  /// the others and act alone (NIST SP 800-53 Rev 5 AC-5 separation of
  /// duties, AC-6(5) privileged accounts, AC-2(7) privileged user
  /// accounts; AWS Multi-party approval teams are "self-protecting":
  /// changes to the team require team approval; read 2026-12-31).
  Future<AdminChange> askAdminChange({
    required AdminChangeKind kind,
    required String? targetKey,
    required String targetName,
    required Map<String, dynamic> detail,
    required String by,
    required String byName,
  }) async {
    final id = await customInsert(
      'INSERT INTO admin_change (kind, target_key, target_name, detail, '
      'requested_by, requested_by_name, requested_at) '
      "VALUES (?, ?, ?, ?, ?, ?, strftime('%s', 'now'))",
      variables: [
        Variable.withString(kind.name),
        Variable<String>(targetKey),
        Variable.withString(targetName),
        Variable.withString(jsonEncode(detail)),
        Variable.withString(by),
        Variable.withString(byName),
      ],
    );
    return (await _adminChange(id))!;
  }

  /// The change [id] while it waits, or null.
  Future<AdminChange?> _adminChange(int id) async {
    final row = await customSelect(
      'SELECT * FROM admin_change WHERE id = ? AND requested_at > ?',
      variables: [Variable.withInt(id), Variable.withInt(_changeCutoff())],
    ).getSingleOrNull();
    return row == null ? null : _adminChangeOf(row);
  }

  static AdminChange _adminChangeOf(QueryRow r) => AdminChange(
        id: r.read<int>('id'),
        kind: AdminChangeKind.values.byName(r.read<String>('kind')),
        targetKey: r.readNullable<String>('target_key'),
        targetName: r.read<String>('target_name'),
        detail: jsonDecode(r.read<String>('detail')) as Map<String, dynamic>,
        requestedBy: r.read<String>('requested_by'),
        requestedByName: r.read<String>('requested_by_name'),
        requestedAt: r.read<DateTime>('requested_at'),
      );

  /// Every change to the administrators that waits, oldest first. Those
  /// that ended ([AdminChange.lifetime]) are dropped.
  Future<List<AdminChange>> adminChanges() async {
    await customStatement(
      'DELETE FROM admin_change WHERE requested_at <= ?',
      [_changeCutoff()],
    );
    final rows =
        await customSelect('SELECT * FROM admin_change ORDER BY id').get();
    return rows.map(_adminChangeOf).toList();
  }

  /// The change [id] while it waits, or null.
  Future<AdminChange?> adminChange(int id) => _adminChange(id);

  /// Whether the account [by] may drop [change]: the one who asked may,
  /// and anybody it is not about. One it is about may not, or they would
  /// hold off every change to themselves for good (HIPAA review
  /// 2027-01-01), except a new way to sign in to their own account
  /// ([AdminChangeKind.isWayIn]), which is theirs to refuse.
  static bool mayCancelAdminChange(AdminChange change, String by) =>
      change.requestedBy == by ||
      !change.targets.contains(by) ||
      change.kind.isWayIn;

  /// The account [by] drops the change [id] ([mayCancelAdminChange]).
  Future<AdminChangeCancel> cancelAdminChange(
    int id, {
    required String by,
  }) =>
      transaction(() async {
        final change = await _adminChange(id);
        if (change == null) return AdminChangeCancel.none;
        if (!mayCancelAdminChange(change, by)) {
          return AdminChangeCancel.aboutCaller;
        }
        await customStatement('DELETE FROM admin_change WHERE id = ?', [id]);
        return AdminChangeCancel.cancelled;
      });

  /// The administrator [by] approves the change [id]: it stops waiting,
  /// in one transaction with the check, so two approvals make it once, and
  /// is answered for the approver to make. Nothing changes when none
  /// waits by that number, or when [by] is not another administrator
  /// ([_isAnotherAdministrator]: the one who asked may not).
  ///
  /// The account the change is about may approve it when it can: that
  /// is its own consent, and no one acts alone. (An account being made an
  /// administrator, switched on, or given its password cannot sign in as
  /// one to approve.)
  ///
  /// With [asOwner], [by] approves as the owner of the account the change
  /// gives a new way to sign in to ([AdminChangeKind.isWayIn]), whatever
  /// their role; any other change is then [AdminChangeTake.none].
  Future<({AdminChangeTake outcome, AdminChange? change})> takeAdminChange(
    int id, {
    required String by,
    bool asOwner = false,
  }) =>
      transaction(() async {
        final change = await _adminChange(id);
        if (change == null) {
          return (outcome: AdminChangeTake.none, change: null);
        }
        if (asOwner && (!change.kind.isWayIn || change.targetKey != by)) {
          return (outcome: AdminChangeTake.none, change: null);
        }
        final another = asOwner
            ? by != change.requestedBy
            : await _isAnotherAdministrator(by, change.requestedBy);
        if (!another) {
          return (outcome: AdminChangeTake.notAnother, change: change);
        }
        await customStatement('DELETE FROM admin_change WHERE id = ?', [id]);
        return (outcome: AdminChangeTake.taken, change: change);
      });

  /// Whether administrator accounts and phones a restore brings wait for
  /// an administrator here ([_holdRestoredAdministrators]): when two or
  /// more administrators count, as for any change to them, and when one
  /// does and the restore was not run by an administrator who counts
  /// ([byAdministrator], read before the merge). Onto a store with no
  /// administrator who counts, a restore is its first set-up, and what it
  /// brings stands.
  Future<bool> _holdsRestoredAdministrators(bool byAdministrator) async {
    final counted = await countedAdministrators();
    if (counted >= 2) return true;
    return counted >= 1 && !byAdministrator;
  }

  /// Whether [by] ran the restore as an administrator who counts here
  /// ([_countedAdministratorWhere]), read from the store, not from the
  /// caller.
  Future<bool> _isCountedAdministrator(Restorer? by) async {
    if (by == null || by.accountKey == Restorer.nobody) return false;
    final row = await customSelect(
      'SELECT 1 FROM main.users WHERE account_key = ? AND '
      '$_countedAdministratorWhere',
      variables: [Variable.withString(by.accountKey)],
    ).getSingleOrNull();
    return row != null;
  }

  /// After a restore's merge: each administrator account the restore
  /// brought ([usersBefore] did not hold it) is switched off; each phone
  /// the restore let sync as an administrator ([phonesBefore] did not hold
  /// it) asks again, so an administrator here approves it
  /// ([AdminChangeKind.phone] when two count).
  ///
  /// When [by], an administrator who counts, ran the restore, switching
  /// each account on is asked for as them ([askAdminChange]), for another
  /// to approve. Otherwise nothing is asked: a restore by no account, an
  /// app or a clinician stands for no administrator, and an ask in their
  /// name would let any one administrator approve it alone (review
  /// 2026-12-31: an administrator registered an app with system scopes,
  /// restored an administrator of their own through it, and approved it).
  /// An administrator switches the account on as any change to an
  /// administrator: asked for and approved by another when two count.
  Future<void> _holdRestoredAdministrators(
    Restorer? by, {
    required Set<int> usersBefore,
    required Set<(String, String)> phonesBefore,
  }) async {
    final brought = await customSelect(
      'SELECT id, account_key, username FROM main.users '
      "WHERE role = 'admin' AND active = 1",
    ).get();
    for (final r in brought) {
      final id = r.read<int>('id');
      if (usersBefore.contains(id)) continue;
      await customStatement('UPDATE main.users SET active = 0 WHERE id = ?', [
        id,
      ]);
      if (by == null) continue;
      await askAdminChange(
        kind: AdminChangeKind.active,
        targetKey: r.read<String>('account_key'),
        targetName: r.read<String>('username'),
        detail: const {'active': true, 'restored': true},
        by: by.accountKey,
        byName: by.name,
      );
    }
    final phones = await customSelect(
      'SELECT p.person_id, p.client_id FROM main.person_phones p '
      'JOIN main.users u ON u.person_id = p.person_id '
      "WHERE p.status = 'approved' AND u.role = 'admin'",
    ).get();
    for (final r in phones) {
      final key = (r.read<String>('person_id'), r.read<String>('client_id'));
      if (phonesBefore.contains(key)) continue;
      await customStatement(
        "UPDATE main.person_phones SET status = 'waiting', decided = NULL "
        'WHERE person_id = ? AND client_id = ?',
        [key.$1, key.$2],
      );
    }
  }

  /// After a restore's merge: each phone it let sync as somebody whose
  /// account was here before ([usersBefore]) asks again, unless the phone
  /// was approved for them here already ([phonesBefore]).
  Future<void> _holdRestoredPhones({
    required Set<int> usersBefore,
    required Set<(String, String)> phonesBefore,
  }) async {
    for (final p in await personPhones()) {
      if (p.status != PersonPhoneStatus.approved ||
          phonesBefore.contains((p.personId, p.clientId))) {
        continue;
      }
      final user = await getUserByPersonId(p.personId);
      if (user == null || !usersBefore.contains(user.id)) continue;
      await customStatement(
        "UPDATE main.person_phones SET status = 'waiting', decided = NULL "
        'WHERE person_id = ? AND client_id = ?',
        [p.personId, p.clientId],
      );
    }
  }

  /// After a restore's merge: each registration it brought ([appsBefore]
  /// did not hold it) of a device that sends other people's records
  /// ([relays] of its scopes) is taken out again, and answered. When
  /// [by], an administrator who counts, restored, registering it is asked
  /// for as them ([AdminChangeKind.relay]); otherwise an administrator
  /// registers it, as [_holdRestoredAdministrators] leaves accounts.
  Future<List<String>> _holdRestoredRelays(
    Restorer? by, {
    required Set<String> appsBefore,
    required bool Function(List<String> systemScopes) relays,
  }) async {
    final held = <String>[];
    for (final a in await getOAuthClients()) {
      if (appsBefore.contains(a.clientId) ||
          !a.device ||
          !relays(a.systemScopes)) {
        continue;
      }
      await deleteOAuthClient(a.clientId);
      held.add(a.clientId);
      if (by == null) continue;
      await askAdminChange(
        kind: AdminChangeKind.relay,
        targetKey: null,
        targetName: a.name,
        detail: {
          'client_id': a.clientId,
          'registered': null,
          'was': null,
          'restored': true,
          'put': {
            'name': a.name,
            'redirect_uris': a.redirectUris,
            'jwks': a.jwks,
            'jwks_uri': a.jwksUri,
            'system_scopes': a.systemScopes,
            'device': a.device,
            'audit_forwarder': a.auditForwarder,
          },
        },
        by: by.accountKey,
        byName: by.name,
      );
    }
    return held;
  }

  /// Records an automatic upload of records to [receiver]: when it was
  /// tried, when it got through, or [error] when it did not. Nothing when
  /// the receiving server was changed or cleared meanwhile.
  Future<void> recordRecordsUpload(String receiver, {String? error}) async {
    await customStatement(
      'UPDATE audit_forwarding SET '
      "records_last_attempt = strftime('%s', 'now'), "
      "records_last_success = CASE WHEN ? IS NULL THEN strftime('%s', 'now') "
      'ELSE records_last_success END, records_last_error = ? '
      'WHERE id = 1 AND receiver = ?',
      [error, error, receiver],
    );
  }

  /// Takes the right to send the access log for [hold], unless a send that took
  /// it has not yet run out: one send at a time across every process and
  /// isolate on the store, so no record goes twice because two sends read the
  /// same place. False when no receiving server is set or a send holds it. One
  /// statement, so two claims cannot both win.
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

  /// Records a send to [receiver]: the place it reached, when it got
  /// through, or [error] when it did not. Nothing when the receiving server
  /// was changed or cleared meanwhile.
  Future<void> recordAuditForwarding(
    String receiver, {
    required int sentThrough,
    String? error,
  }) async {
    await customStatement(
      'UPDATE audit_forwarding SET sent_through = ?, '
      "last_attempt = strftime('%s', 'now'), "
      "last_success = CASE WHEN ? IS NULL THEN strftime('%s', 'now') "
      'ELSE last_success END, last_error = ? WHERE id = 1 AND receiver = ?',
      [sentThrough, error, error, receiver],
    );
  }

  /// Up to [limit] AuditEvents this store holds, after the place [after]
  /// in the order they were written (`audit_outbox`), each with its place.
  Future<List<StoredResource>> auditEventsAfter(
    int after, {
    int limit = 100,
  }) async {
    final rows = await customSelect(
      'SELECT o.seq, r.id, r.last_updated, '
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
      // A removed phone syncs as nobody; the people's accounts stay.
      await customStatement(
        'DELETE FROM person_phones WHERE client_id = ?',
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
    required String fileKey,
    String? withoutTypes,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final txTime = transactionTime.millisecondsSinceEpoch ~/ 1000;
    final sinceTime =
        since != null ? since.millisecondsSinceEpoch ~/ 1000 : null;
    await customStatement(
      'INSERT INTO export_jobs (job_id, status, request_url, transaction_time, '
      'created_at, resource_types, since, export_level, patient_id, group_id, '
      'type_filters, requested_by, file_key, without_types) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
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
        withoutTypes,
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

/// The backup was written by a FHIRant with another schema than this one.
class BackupOtherSchema implements Exception {
  /// Creates the refusal for a backup at [backupVersion].
  const BackupOtherSchema(this.backupVersion, this.thisVersion);

  /// The backup's schema version.
  final int backupVersion;

  /// This database's schema version.
  final int thisVersion;

  @override
  String toString() =>
      'This backup was made by another version of FHIRant (schema '
      '$backupVersion; this one is $thisVersion). Restore it with the '
      'version that made it.';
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

/// Thrown by [FhirAntDb.saveResourceIfStill]: the record changed between
/// the version the caller judged ([judged]) and the save ([now] is the
/// newest version held, null for none). Nothing was written.
class ChangedMeanwhile implements Exception {
  /// Creates one.
  const ChangedMeanwhile({required this.judged, required this.now});

  /// The newest version when the caller decided, or null for none.
  final String? judged;

  /// The newest version at the save, or null for none.
  final String? now;

  @override
  String toString() =>
      'ChangedMeanwhile: judged ${judged ?? 'none'}, now ${now ?? 'none'}';
}

/// A version on a page of type or system history (`getSystemHistory` /
/// `getTypeHistory`), with the [stamp] the store orders it by.
class PagedVersion extends HistoryEntry {
  /// The version [e], ordered by [stamp].
  PagedVersion(HistoryEntry e, {required this.stamp})
      : super(
          resourceType: e.resourceType,
          id: e.id,
          versionId: e.versionId,
          lastUpdated: e.lastUpdated,
          deleted: e.deleted,
          resource: e.resource,
          meta: e.meta,
        );

  /// The version's save time in microseconds since the epoch, as its row
  /// holds it (fhir_db 0.17.0 `stamp`).
  final int stamp;
}

/// Where a history page ends: the order key of its last version
/// (`last_updated`, `stamp`, version id, type, id), so the next page starts
/// after it (`getSystemHistory` / `getTypeHistory` `after`).
class HistoryPosition {
  /// A position by its five parts.
  const HistoryPosition({
    required this.lastUpdated,
    required this.stamp,
    required this.versionId,
    required this.resourceType,
    required this.id,
  });

  /// The position of [entry].
  HistoryPosition.of(PagedVersion entry)
      : this(
          lastUpdated: entry.lastUpdated,
          stamp: entry.stamp,
          versionId: entry.versionId,
          resourceType: entry.resourceType,
          id: entry.id,
        );

  /// The version's `meta.lastUpdated`, to the millisecond the store keeps.
  final DateTime lastUpdated;

  /// The version's save time in microseconds since the epoch
  /// ([PagedVersion.stamp]), which orders the versions of one millisecond.
  final int stamp;

  /// The version id.
  final String versionId;

  /// The resource type.
  final String resourceType;

  /// The resource id.
  final String id;
}

/// A change the level above refused ([FhirAntDb.syncRefused]): the record
/// (`Type/id`), the version here it was sent through, who saved it (null:
/// not recorded), the level above's HTTP status and answer (its reply
/// body as sent, usually an OperationOutcome), when it was first refused
/// and when last.
///
/// [code] and [diagnostics] are the first issue's `code` and
/// `diagnostics` in [answer], null when it is not an OperationOutcome or
/// the issue has none: R4B operationoutcome-definitions.html,
/// `issue.code` (1..1, from the required IssueType value set) "Describes
/// the type of the issue", `issue.diagnostics` (0..1) is "Additional
/// diagnostic information about the issue" (read 2026-12-19). A screen
/// shows a sentence of its own for [code] rather than parse [answer]. The
/// diagnostics are the main server's own words, written for its log: a
/// refusal inside the Bundle it applied names that Bundle's entry ("Bundle
/// entry 0: not authorized for PUT Patient/p1"), which the phone never
/// sent; a person reads the sentence chosen by [code].
typedef SyncRefusal = ({
  String key,
  String versionId,
  String? savedBy,
  int status,
  String answer,
  String? code,
  String? diagnostics,
  DateTime since,
  DateTime last,
});

/// The first issue's `code` and `diagnostics` in [answer], when it is an
/// OperationOutcome ([SyncRefusal]).
({String? code, String? diagnostics}) firstIssueOf(String answer) {
  final Object? body;
  try {
    body = jsonDecode(answer);
  } on FormatException {
    return (code: null, diagnostics: null);
  }
  if (body is! Map || body['resourceType'] != 'OperationOutcome') {
    return (code: null, diagnostics: null);
  }
  final issues = body['issue'];
  final first = issues is List && issues.isNotEmpty ? issues.first : null;
  if (first is! Map) return (code: null, diagnostics: null);
  final code = first['code'];
  final diagnostics = first['diagnostics'];
  return (
    code: code is String ? code : null,
    diagnostics: diagnostics is String ? diagnostics : null,
  );
}

/// A value that lost to a later save, to keep ([FhirAntDb.addSyncClashes]):
/// the record (`Type/id`), the field (or `(deleted)`), whether the value
/// from below was kept, each side's value as JSON (null: that side has
/// none), when each was saved (milliseconds since 1970) and by whom, where
/// it was settled (null: here; else the level above's address), and the
/// phone or server that sent it up.
typedef NewSyncClash = ({
  String key,
  String field,
  bool keptFromBelow,
  String? below,
  String? above,
  int? belowAt,
  int? aboveAt,
  String? belowBy,
  String? aboveBy,
  String? settledAt,
  String? sentBy,
});

/// A kept clash ([FhirAntDb.syncClashes]): [NewSyncClash]'s fields, its
/// id, when it was recorded, and who reviewed it when.
typedef SyncClash = ({
  int id,
  String key,
  String field,
  bool keptFromBelow,
  String? below,
  String? above,
  int? belowAt,
  int? aboveAt,
  String? belowBy,
  String? aboveBy,
  String? settledAt,
  String? sentBy,
  DateTime recorded,
  String? reviewedBy,
  DateTime? reviewedAt,
});

/// Undoes [FhirAntDb.guardAdministrators]'s transaction, with its answer.
class _Undone implements Exception {
  const _Undone(this.outcome);

  final AdministratorsGuard outcome;
}
