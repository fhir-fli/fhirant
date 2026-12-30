import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/services/backup_service.dart';
import 'package:fhirant_server/src/services/file_scanner.dart';
import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:test/test.dart';

/// The whole database as one passphrase-encrypted SQLite file
/// (REVIEW-2026-09-06 finding 33), on the sqlite3mc build this package
/// tests on: written by `BackupService.createFile`, merged back by
/// `restoreFile`, unreadable without the passphrase.
void main() {
  late Directory dir;
  late FhirAntDb db;

  fhir.Patient patient(String id, String family) => fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': id,
        'name': [
          {'family': family},
        ],
      });

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_backup_');
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<List<String>> families(FhirAntDb d) async => (await d.search(
        resourceType: fhir.R4ResourceType.Patient,
        searchParameters: {
          'family': <String>['a'],
        },
        sort: ['_id'],
      ))
          .map((r) => (r as fhir.Patient).name!.single.family!.valueString!)
          .toList();

  /// A backup is a store file under the passphrase (SQLCipher 4 format,
  /// REVIEW-2026-09-17 R1), so it opens the way a store does.
  FhirAntDb openCopy(String path, String passphrase) => FhirAntDb(
        NativeDatabase(
          File(path),
          setup: (raw) => applyStoreCipher(raw, passphrase),
        ),
      );

  test(
      'a restore that brings a StructureDefinition moves the count the '
      "server's decoded definitions are kept by", () async {
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      await source.saveResource(
        fhir.StructureDefinition.fromJson({
          'resourceType': 'StructureDefinition',
          'id': 'restored',
          'url': 'http://example.org/StructureDefinition/restored',
          'name': 'Restored',
          'status': 'active',
          'kind': 'resource',
          'abstract': false,
          'type': 'Patient',
          'baseDefinition': 'http://hl7.org/fhir/StructureDefinition/Patient',
          'derivation': 'constraint',
        }),
      );
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    final start = await db.structureDefinitionGeneration();
    await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
    );
    expect(await db.structureDefinitionGeneration(), greaterThan(start));
  });

  test('this build has the cipher', () async {
    final rows = await db.customSelect('PRAGMA cipher').get();
    expect(rows, isNotEmpty);
  });

  // HIPAA risk R10: a restore takes only an encrypted backup. An unkeyed
  // SQLite store reached restoreEncrypted and was answered as a wrong
  // passphrase (review of PR #175).
  test('an unencrypted SQLite store is refused as not encrypted', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    final plain = FhirAntDb(NativeDatabase(File('${dir.path}/plain.sqlite')));
    await plain.initialize();
    await plain.saveResource(patient('p9', 'Plain'));
    await plain.close();
    expect(
      await BackupService.isPlainSqliteFile('${dir.path}/plain.sqlite'),
      isTrue,
    );
    await expectLater(
      BackupService.restoreFile(
        db,
        '${dir.path}/plain.sqlite',
        passphrase: 'anything',
      ),
      throwsA(isA<BackupNotEncrypted>()),
    );
    expect(await families(db), ['Alpha']);

    // A backup is not mistaken for one: it starts with its salt.
    final backup = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );
    expect(await BackupService.isPlainSqliteFile(backup.path), isFalse);
  });

  test('the file opens with the passphrase and carries everything', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    await db.saveResource(patient('p1', 'Alpha two'));
    await db.saveResource(patient('p2', 'Amber'));
    await db.createUser(username: 'grey', passwordHash: 'h', salt: 's');
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );

    final copy = openCopy(file.path, 'correct horse');
    expect(await families(copy), ['Alpha two', 'Amber']);
    expect(
      (await copy.getResourceHistory(fhir.R4ResourceType.Patient, 'p1'))
          .map((r) => r.meta!.versionId!.valueString),
      ['2', '1'],
    );
    expect((await copy.getUserByUsername('grey'))?.username, 'grey');
    final version = await copy.customSelect('PRAGMA user_version').getSingle();
    expect(version.data.values.first, db.schemaVersion);
    // No indexes travel: the restore reads tables, and a backup opened as a
    // database builds them on request.
    Future<int> indexes() async => (await copy
            .customSelect(
              "SELECT count(*) AS c FROM sqlite_master WHERE type = 'index' "
              "AND name LIKE 'idx_%'",
            )
            .getSingle())
        .read<int>('c');
    expect(await indexes(), 0);
    await copy.createValueIndexes();
    expect(await indexes(), greaterThan(20));
    await copy.close();
  });

  test(
      'without the passphrase the file is not a database, and holds no '
      'readable data', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );
    final bytes = await file.readAsBytes();
    expect(String.fromCharCodes(bytes.take(16)), isNot(contains('SQLite')));
    expect(String.fromCharCodes(bytes), isNot(contains('Alpha')));
    expect(await BackupService.isJsonFile(file.path), isFalse);

    final other = FhirAntDb(NativeDatabase.memory());
    await other.initialize();
    await expectLater(
      BackupService.restoreFile(other, file.path, passphrase: 'wrong'),
      throwsA(isA<BackupDecryptionException>()),
    );
    await expectLater(
      BackupService.restoreFile(other, file.path),
      throwsA(isA<BackupPassphraseRequired>()),
    );
    await other.close();
  });

  test("a backup carries no row of this device's own tables", () async {
    // This device's private key signs it in to a receiving server; whoever
    // opens a copy must not be able to sign as it.
    await db.deviceIdentity(
      () => (clientId: 'urn:uuid:me', privateJwk: '{"d":"secret-part"}'),
    );
    await db.setAuditForwardingReceiver('https://main-server.example');
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );
    final copy = openCopy(file.path, 'correct horse');
    for (final table in FhirAntDb.deviceOnlyTables) {
      final rows = await copy
          .customSelect(
            "SELECT count(*) AS c FROM sqlite_master WHERE name = '$table'",
          )
          .getSingle();
      if (rows.read<int>('c') == 0) continue;
      final n = await copy
          .customSelect('SELECT count(*) AS c FROM "$table"')
          .getSingle();
      expect(n.read<int>('c'), 0, reason: table);
    }
    await copy.close();
  });

  test(
      'a restore leaves a signed note held here as signed (found by '
      'review, 2026-12-28)', () async {
    fhir.Resource note(String words) => fhir.Resource.fromJson({
          'resourceType': 'DocumentReference',
          'id': 'n1',
          'status': 'current',
          'docStatus': 'final',
          'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        });
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      await source.saveResource(note('Other words'));
      await source.saveResource(patient('p1', 'Alpha'));
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    await db.saveResource(note('As signed'));
    final result = await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
    );
    expect(result.failures.single, contains('not overwritten by a restore'));
    expect(await families(db), ['Alpha']);
    final held = await db.getResource(
      fhir.R4ResourceType.DocumentReference,
      'n1',
    ) as fhir.DocumentReference?;
    expect(
      utf8.decode(
        base64Decode(held!.content.first.attachment.data!.valueString!),
      ),
      'As signed',
    );
  });

  test(
      'a note signed here while the backup is being scanned is not written '
      'over (found by review, 2026-12-28)', () async {
    fhir.Resource note(String words) => fhir.Resource.fromJson({
          'resourceType': 'DocumentReference',
          'id': 'n1',
          'status': 'current',
          'docStatus': 'final',
          'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        });
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      await source.saveResource(note('Other words'));
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    // Nothing is held when the backup's rows are screened; the note is
    // signed here during the scan of its file, before the merge.
    final scanner = _SavingScanner(() => db.saveResource(note('As signed')));
    final result = await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
      scanner: scanner,
    );
    expect(scanner.scans, greaterThan(0));
    expect(result.failures.single, contains('not overwritten by a restore'));
    final held = await db.getResource(
      fhir.R4ResourceType.DocumentReference,
      'n1',
    ) as fhir.DocumentReference?;
    expect(
      utf8.decode(
        base64Decode(held!.content.first.attachment.data!.valueString!),
      ),
      'As signed',
    );
    expect(
      await db.getHistory(fhir.R4ResourceType.DocumentReference, 'n1'),
      hasLength(1),
    );
  });

  test(
      'a restore adds no past version to a signed note held here (found by '
      'review, 2026-12-28)', () async {
    fhir.Resource note(String docStatus, String words) =>
        fhir.Resource.fromJson({
          'resourceType': 'DocumentReference',
          'id': 'n1',
          'status': 'current',
          'docStatus': docStatus,
          if (docStatus != 'preliminary')
            'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        });
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      await source.saveResource(note('preliminary', 'A draft'));
      await source.saveResource(note('final', 'Other words'));
      // The draft dated far ahead: newest in any history it joins.
      await source.customStatement(
        'UPDATE resources_history SET last_updated = ? '
        "WHERE resource_type = 'DocumentReference' AND id = 'n1'",
        [DateTime.utc(2099).millisecondsSinceEpoch],
      );
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    await db.saveResource(note('final', 'As signed'));
    final result = await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
    );
    expect(result.failures, hasLength(2));
    final history =
        await db.getHistory(fhir.R4ResourceType.DocumentReference, 'n1');
    expect(history, hasLength(1));
    expect(
      (history.single.resource! as fhir.DocumentReference)
          .docStatus
          ?.valueString,
      'final',
    );
  });

  test(
      'a restore adds no delete to a signed note held here (found by '
      'review, 2026-12-28)', () async {
    final note = fhir.Resource.fromJson({
      'resourceType': 'DocumentReference',
      'id': 'n1',
      'status': 'current',
      'docStatus': 'final',
      'authenticator': {'reference': 'Practitioner/signer'},
      'content': [
        {
          'attachment': {
            'contentType': 'text/plain',
            'data': base64Encode(utf8.encode('As signed')),
          },
        },
      ],
    });
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      // Its history: two versions, then a delete at version 3.
      await source.saveResource(note);
      await source.saveResource(note);
      await source.deleteResource(fhir.R4ResourceType.DocumentReference, 'n1');
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    await db.saveResource(note);
    final result = await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
    );
    final history =
        await db.getHistory(fhir.R4ResourceType.DocumentReference, 'n1');
    expect(history.where((v) => v.deleted), isEmpty);
    // The one version it had: the backup's second, the same words under a
    // version id not held here, is not added, and the note is not written
    // again.
    expect(history, hasLength(1));
    // Reported: that second version and the delete. The first version,
    // held already, is left without a word.
    expect(result.failures, hasLength(2));
    expect(
      result.failures,
      contains(contains('a note held here keeps the history it has')),
    );
    expect(
      await db.getResource(fhir.R4ResourceType.DocumentReference, 'n1'),
      isNotNull,
    );
  });

  test(
      'a note held with the same content is not written again (third '
      'review, 2026-12-28)', () async {
    final note = fhir.Resource.fromJson({
      'resourceType': 'DocumentReference',
      'id': 'n1',
      'status': 'current',
      'docStatus': 'final',
      'authenticator': {'reference': 'Practitioner/signer'},
      'content': [
        {
          'attachment': {
            'contentType': 'text/plain',
            'data': base64Encode(utf8.encode('As signed')),
          },
        },
      ],
    });
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      await source.saveResource(note);
      await source.saveResource(patient('p1', 'Alpha'));
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    await db.saveResource(note);
    final result = await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
    );
    expect(result.failures, isEmpty);
    expect(await families(db), ['Alpha']);
    expect(
      await db.getHistory(fhir.R4ResourceType.DocumentReference, 'n1'),
      hasLength(1),
    );
  });

  // A held note of any state keeps the history it has (third review,
  // 2026-12-28: a backup's delete, and its later versions, one of them
  // signed, were added to the history of a held draft).
  for (final state in ['preliminary', 'entered-in-error']) {
    test('a restore adds no version and no delete to a held note ($state)',
        () async {
      fhir.Resource note(String docStatus, String words) =>
          fhir.Resource.fromJson({
            'resourceType': 'DocumentReference',
            'id': 'n1',
            if (docStatus == 'entered-in-error')
              'extension': [
                {
                  'url': 'http://hl7.org/fhir/StructureDefinition/'
                      'event-statusReason',
                  'valueCodeableConcept': {'text': 'Wrong patient'},
                },
              ],
            'status': docStatus == 'entered-in-error' ? docStatus : 'current',
            'docStatus': docStatus,
            if (docStatus != 'preliminary')
              'authenticator': {'reference': 'Practitioner/signer'},
            'content': [
              {
                'attachment': {
                  'contentType': 'text/plain',
                  'data': base64Encode(utf8.encode(words)),
                },
              },
            ],
          });
      final source = FhirAntDb(NativeDatabase.memory());
      await source.initialize();
      final File file;
      try {
        await source.saveResource(note('preliminary', 'Backup draft'));
        await source.saveResource(note('final', 'Backup signed'));
        await source.deleteResource(
          fhir.R4ResourceType.DocumentReference,
          'n1',
        );
        file = await BackupService.createFile(
          source,
          'correct horse',
          '${dir.path}/backup.sqlite',
        );
      } finally {
        await source.close();
      }
      await db.saveResource(note(state, 'Held here'));
      final result = await BackupService.restoreFile(
        db,
        file.path,
        passphrase: 'correct horse',
      );
      final history =
          await db.getHistory(fhir.R4ResourceType.DocumentReference, 'n1');
      expect(history, hasLength(1));
      expect(history.single.deleted, isFalse);
      expect(
        result.failures,
        containsAll([
          contains('a note held here keeps the history it has'),
          contains('keeps the versions it has'),
        ]),
      );
      final held = await db.getResource(
        fhir.R4ResourceType.DocumentReference,
        'n1',
      ) as fhir.DocumentReference?;
      expect(held!.docStatus?.valueString, state);
    });
  }

  test(
      'a note not held comes in only in the shape every note has (third '
      'review, 2026-12-28)', () async {
    Map<String, dynamic> note(String id, Map<String, dynamic> over) => {
          'resourceType': 'DocumentReference',
          'id': id,
          'status': 'current',
          'docStatus': 'final',
          'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode('Words')),
              },
            },
          ],
          ...over,
        }..removeWhere((_, v) => v == null);
    final source = FhirAntDb(NativeDatabase.memory());
    await source.initialize();
    final File file;
    try {
      for (final n in [
        note('good', {}),
        note('nosigner', {'authenticator': null}),
        note('noreason', {'docStatus': 'amended'}),
        note('half', {'status': 'entered-in-error'}),
      ]) {
        await source.saveResource(fhir.Resource.fromJson(n));
      }
      // A past version signed with no signer, under a current one in
      // shape.
      await source.saveResource(
        fhir.Resource.fromJson(note('past', {'authenticator': null})),
      );
      await source.saveResource(fhir.Resource.fromJson(note('past', {})));
      file = await BackupService.createFile(
        source,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    } finally {
      await source.close();
    }
    final result = await BackupService.restoreFile(
      db,
      file.path,
      passphrase: 'correct horse',
    );
    Future<bool> has(String id) async =>
        await db.getResource(fhir.R4ResourceType.DocumentReference, id) !=
            null ||
        (await db.getHistory(fhir.R4ResourceType.DocumentReference, id))
            .isNotEmpty;
    expect(await has('good'), isTrue);
    expect(
      await db.getHistory(fhir.R4ResourceType.DocumentReference, 'past'),
      hasLength(1),
    );
    expect(
      result.failures.where((f) => f.contains('DocumentReference/past')),
      hasLength(1),
    );
    for (final id in ['nosigner', 'noreason', 'half']) {
      expect(await has(id), isFalse, reason: id);
      expect(
        result.failures.where((f) => f.contains('DocumentReference/$id')),
        isNotEmpty,
        reason: id,
      );
    }
  });

  test(
      'a backup with a row stored under one record and holding another is '
      'not restored (third review, 2026-12-28)', () async {
    fhir.Resource note(String id, String docStatus, String words) =>
        fhir.Resource.fromJson({
          'resourceType': 'DocumentReference',
          'id': id,
          'status': 'current',
          'docStatus': docStatus,
          if (docStatus != 'preliminary')
            'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        });
    for (final table in ['resources_history', 'resources']) {
      final source = FhirAntDb(NativeDatabase.memory());
      await source.initialize();
      final File file;
      try {
        // Twice: the first version is then a row of the history table.
        await source.saveResource(note('other', 'preliminary', 'Forged'));
        await source.saveResource(note('other', 'preliminary', 'Forged 2'));
        // Stored as n1; the resource in the row still says "other".
        await source.customStatement(
          'UPDATE $table SET id = ? WHERE resource_type = ? AND id = ?',
          ['n1', 'DocumentReference', 'other'],
        );
        file = await BackupService.createFile(
          source,
          'correct horse',
          '${dir.path}/backup-$table.sqlite',
        );
      } finally {
        await source.close();
      }
      final target = FhirAntDb(NativeDatabase.memory());
      await target.initialize();
      try {
        await target.saveResource(note('n1', 'final', 'As signed'));
        await target.saveResource(patient('p0', 'Held'));
        await expectLater(
          BackupService.restoreFile(
            target,
            file.path,
            passphrase: 'correct horse',
          ),
          throwsA(isA<BackupDecryptionException>()),
          reason: table,
        );
        final history = await target.getHistory(
          fhir.R4ResourceType.DocumentReference,
          'n1',
        );
        expect(history, hasLength(1), reason: table);
        expect(
          await target.getResource(
            fhir.R4ResourceType.DocumentReference,
            'other',
          ),
          isNull,
          reason: table,
        );
      } finally {
        await target.close();
      }
    }
  });

  group('a backup made by hand (fourth review, 2026-12-29)', () {
    fhir.Resource note(String patient, String words) => fhir.Resource.fromJson({
          'resourceType': 'DocumentReference',
          'id': 'n1',
          'status': 'current',
          'docStatus': 'final',
          'subject': {'reference': 'Patient/$patient'},
          'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        });

    Future<List<String>> notesAbout(String patient) async => (await db.search(
          resourceType: fhir.R4ResourceType.DocumentReference,
          searchParameters: {
            'subject': ['Patient/$patient'],
          },
        ))
            .map((r) => r.id!.valueString!)
            .toList();

    // Grey 2026-12-29 (request_authorization.dart, staffRecordIdRefusal).
    test(
        'brings no version of a staff record kept under another id than '
        "its person's", () async {
      fhir.Resource staff(String id, String name) => fhir.Resource.fromJson({
            'resourceType': 'Practitioner',
            'id': id,
            'identifier': [
              {
                'system': 'urn:ietf:rfc:3986',
                'value': 'urn:uuid:00000000-0000-4000-8000-00000000000a',
              },
            ],
            'name': [
              {'text': name},
            ],
          });
      const own = '00000000-0000-4000-8000-00000000000a';
      final source = FhirAntDb(NativeDatabase.memory());
      await source.initialize();
      final File file;
      try {
        for (final id in ['elsewhere', own]) {
          await source.saveResource(staff(id, 'First'));
          await source.saveResource(staff(id, 'Second'));
        }
        file = await BackupService.createFile(
          source,
          'correct horse',
          '${dir.path}/backup.sqlite',
        );
      } finally {
        await source.close();
      }
      await BackupService.restoreFile(
        db,
        file.path,
        passphrase: 'correct horse',
      );
      expect(
        await db.getHistory(fhir.R4ResourceType.Practitioner, 'elsewhere'),
        isEmpty,
      );
      expect(
        await db.getHistory(fhir.R4ResourceType.Practitioner, own),
        hasLength(2),
      );
    });

    test('adds no search rows for a record it does not hold', () async {
      final source = FhirAntDb(NativeDatabase.memory());
      await source.initialize();
      final File file;
      try {
        // Its index rows say n1 is about p2; the record itself is gone.
        await source.saveResource(note('p2', 'Forged'));
        await source.saveResource(patient('p9', 'Avery'));
        for (final table in ['resources', 'resources_history']) {
          await source.customStatement(
            "DELETE FROM $table WHERE resource_type = 'DocumentReference'",
          );
        }
        file = await BackupService.createFile(
          source,
          'correct horse',
          '${dir.path}/backup.sqlite',
        );
      } finally {
        await source.close();
      }
      await db.saveResource(note('p1', 'As signed'));
      await BackupService.restoreFile(
        db,
        file.path,
        passphrase: 'correct horse',
      );
      expect(await families(db), ['Avery']);
      expect(await notesAbout('p1'), ['n1']);
      expect(await notesAbout('p2'), isEmpty);
    });

    test('the search rows of what a record contains come with it', () async {
      Future<int> containedRows(FhirAntDb d) async {
        var n = 0;
        for (final table in FhirDb.searchTableNames) {
          final row = await d
              .customSelect(
                'SELECT count(*) AS c FROM "$table" '
                "WHERE resource_type LIKE '#%'",
              )
              .getSingle();
          n += row.read<int>('c');
        }
        return n;
      }

      final source = FhirAntDb(NativeDatabase.memory());
      await source.initialize();
      final File file;
      final int inBackup;
      try {
        await source.saveResource(
          fhir.Resource.fromJson({
            'resourceType': 'MedicationRequest',
            'id': 'mr1',
            'status': 'active',
            'intent': 'order',
            'subject': {'reference': 'Patient/p1'},
            'medicationReference': {'reference': '#med'},
            'contained': [
              {
                'resourceType': 'Medication',
                'id': 'med',
                'code': {
                  'coding': [
                    {'system': 'http://example.org/meds', 'code': 'amox'},
                  ],
                },
              },
            ],
          }),
        );
        inBackup = await containedRows(source);
        file = await BackupService.createFile(
          source,
          'correct horse',
          '${dir.path}/backup.sqlite',
        );
      } finally {
        await source.close();
      }
      expect(inBackup, greaterThan(0));
      await BackupService.restoreFile(
        db,
        file.path,
        passphrase: 'correct horse',
      );
      expect(await containedRows(db), inBackup);
    });

    test('adds no history row marked neither kept nor deleted', () async {
      final source = FhirAntDb(NativeDatabase.memory());
      await source.initialize();
      final File file;
      try {
        await source.saveResource(note('p2', 'Forged'));
        await source.saveResource(note('p2', 'Forged again'));
        await source.customStatement('PRAGMA ignore_check_constraints = ON');
        await source.customStatement(
          'UPDATE resources_history SET deleted = 2, version_id = ? '
          "WHERE resource_type = 'DocumentReference'",
          ['77'],
        );
        await source.customStatement(
          "DELETE FROM resources WHERE resource_type = 'DocumentReference'",
        );
        file = await BackupService.createFile(
          source,
          'correct horse',
          '${dir.path}/backup.sqlite',
        );
      } finally {
        await source.close();
      }
      await db.saveResource(note('p1', 'As signed'));
      // What stops it: the store's own table takes 0 or 1 there and the
      // merge skips a row its table refuses (INSERT OR IGNORE).
      final table = await db
          .customSelect(
            "SELECT sql FROM sqlite_master WHERE name = 'resources_history'",
          )
          .getSingle();
      expect(
        table.read<String>('sql'),
        contains('CHECK ("deleted" IN (0, 1))'),
      );
      await BackupService.restoreFile(
        db,
        file.path,
        passphrase: 'correct horse',
      );
      final rows = await db
          .customSelect(
            'SELECT version_id FROM resources_history '
            "WHERE resource_type = 'DocumentReference' AND id = 'n1'",
          )
          .get();
      expect(rows, isEmpty);
      // The one version it had is its whole history.
      final history =
          await db.getHistory(fhir.R4ResourceType.DocumentReference, 'n1');
      expect(history, hasLength(1));
      expect(history.single.deleted, isFalse);
    });
  });

  test('a restore onto an empty device is the backup', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    await db.saveResource(patient('p2', 'Amber'));
    await db.deleteResource(fhir.R4ResourceType.Patient, 'p2');
    await db.createUser(username: 'grey', passwordHash: 'h', salt: 's');
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );

    final fresh = FhirAntDb(NativeDatabase.memory());
    await fresh.initialize();
    final result = await BackupService.restoreFile(
      fresh,
      file.path,
      passphrase: 'correct horse',
    );
    expect(result.saved, 1);
    expect(result.failures, isEmpty);
    expect(await families(fresh), ['Alpha']);
    expect(
      (await fresh.getHistory(fhir.R4ResourceType.Patient, 'p2'))
          .map((e) => e.deleted),
      [true, false],
    );
    expect((await fresh.getUserByUsername('grey'))?.username, 'grey');
    await fresh.close();
  });

  test("a backup taken mid-sync does not bring that sync's lease", () async {
    await db.saveResource(patient('p1', 'Alpha'));
    expect(
      await db.claimSyncLease(
        'running',
        'http://peer',
        staleAfter: const Duration(minutes: 2),
      ),
      isTrue,
    );
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );
    final fresh = FhirAntDb(NativeDatabase.memory());
    await fresh.initialize();
    await BackupService.restoreFile(
      fresh,
      file.path,
      passphrase: 'correct horse',
    );
    expect(await families(fresh), ['Alpha']);
    expect(await fresh.syncLease(), isNull);
    await fresh.close();
  });

  test(
      "a backup taken mid-re-index does not bring the indexer's lease "
      '(fhir_db 0.16)', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    const lease = SearchParameterIndexing.leaseTable;
    Future<int> leaseRows(FhirAntDb d) async =>
        (await d.customSelect('SELECT count(*) AS c FROM $lease').getSingle())
            .read<int>('c');
    late Map<String, Object?> held;
    final file = await db.searchParameterIndexing.exclusive((_) async {
      expect(await leaseRows(db), 1, reason: 'the backup must carry one');
      held = (await db.customSelect('SELECT * FROM $lease').getSingle()).data;
      return BackupService.createFile(
        db,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
    });
    final copy = openCopy(file.path, 'correct horse');
    // A backup no longer carries the rows of a device-only table; one
    // written before that change does, so the restore must still leave
    // it alone. The lease row goes back into the copy as such a backup
    // holds it.
    expect(await leaseRows(copy), 0);
    await copy.customStatement(
      'INSERT INTO $lease (${held.keys.join(', ')}) '
      'VALUES (${List.filled(held.length, '?').join(', ')})',
      held.values.toList(),
    );
    expect(await leaseRows(copy), 1, reason: 'the backup carries it');
    await copy.close();
    // A device in use: its store has saved, so it has the indexer's tables.
    final fresh = FhirAntDb(NativeDatabase.memory());
    await fresh.initialize();
    await fresh.saveResource(patient('p2', 'Amber'));
    await fresh.searchParameterIndexing.idle;
    expect(await leaseRows(fresh), 0);
    await BackupService.restoreFile(
      fresh,
      file.path,
      passphrase: 'correct horse',
    );
    expect(await families(fresh), ['Alpha', 'Amber']);
    expect(await leaseRows(fresh), 0);
    await fresh.close();
  });

  test(
      'onto a device with data: the backup wins on a resource, local '
      'accounts stay', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );

    final target = FhirAntDb(NativeDatabase.memory());
    await target.initialize();
    await target.saveResource(patient('p1', 'Anders'));
    await target.saveResource(patient('p3', 'Arne'));
    final localUser = await target.createUser(
      username: 'local',
      passwordHash: 'h',
      salt: 's',
    );
    expect(await target.restoreEncrypted(file.path, 'correct horse'), 1);
    // p1 is the backup's, index rows included: the search finds the backup
    // spelling and not the local one; p3 is untouched.
    expect(await families(target), ['Alpha', 'Arne']);
    expect(
      await target.search(
        resourceType: fhir.R4ResourceType.Patient,
        searchParameters: {
          'family': <String>['Anders'],
        },
      ),
      isEmpty,
    );
    expect((await target.getUserById(localUser))?.username, 'local');
    await target.close();
  });

  test(
      'a restore onto an empty device tells what watches the records '
      '(drift customStatement announces nothing; Scarab security '
      '2026-12-27)', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );
    final target = FhirAntDb(NativeDatabase.memory());
    await target.initialize();
    final seen = <String>{};
    final sub = target
        .tableUpdates(TableUpdateQuery.any())
        .listen((updates) => seen.addAll(updates.map((u) => u.table)));
    expect(await target.restoreEncrypted(file.path, 'correct horse'), 1);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await sub.cancel();
    expect(seen, containsAll(<String>['resources', 'resources_history']));
    await target.close();
  });

  test('a restore over a newer local version is a new version, history kept',
      () async {
    // REVIEW-2026-09-17 D1. The restore used to INSERT OR REPLACE: a local
    // v3 became the backup's v1, v3 was never moved to history, and the
    // next saves (v2, v3 again) upserted history over the local rows.
    await db.saveResource(patient('p1', 'Alpha'));
    final file = await BackupService.createFile(
      db,
      'correct horse',
      '${dir.path}/backup.sqlite',
    );

    final target = FhirAntDb(NativeDatabase.memory());
    await target.initialize();
    await target.saveResource(patient('p1', 'Local one'));
    await target.saveResource(patient('p1', 'Local two'));
    await target.saveResource(patient('p1', 'Local three'));

    expect(await target.restoreEncrypted(file.path, 'correct horse'), 1);

    final current = await target.getResource(fhir.R4ResourceType.Patient, 'p1');
    expect(
      (current! as fhir.Patient).name!.single.family!.valueString,
      'Alpha',
      reason: 'the backup wins on the resource',
    );
    expect(current.meta!.versionId!.valueString, '4');
    expect(
      (await target.getResourceHistory(fhir.R4ResourceType.Patient, 'p1'))
          .map((r) => r.meta!.versionId!.valueString),
      ['4', '3', '2', '1'],
      reason: 'nothing local is lost',
    );
    // And the next save counts on, over nothing.
    final next = await target.saveResource(patient('p1', 'After'));
    expect(next.meta!.versionId!.valueString, '5');
    expect(
      (await target.getResourceHistory(fhir.R4ResourceType.Patient, 'p1'))
          .map((r) => r.meta!.versionId!.valueString),
      ['5', '4', '3', '2', '1'],
    );
    await target.close();
  });

  for (final other in [99, 1]) {
    test('a backup from schema $other is refused before anything is read',
        () async {
      await db.saveResource(patient('p1', 'Alpha'));
      final file = await BackupService.createFile(
        db,
        'correct horse',
        '${dir.path}/backup.sqlite',
      );
      final copy = openCopy(file.path, 'correct horse');
      await copy.customStatement('PRAGMA user_version = $other');
      await copy.close();
      await expectLater(
        db.restoreEncrypted(file.path, 'correct horse'),
        throwsA(isA<BackupOtherSchema>()),
      );
    });
  }

  test('an encrypted backup that happens to start with "{" is not JSON',
      () async {
    // SQLCipher's file begins with a random 16-byte salt, so one backup in
    // 256 starts with 0x7B. The detector looked at that byte alone and the
    // restore then read the file as UTF-8 and threw a FileSystemException
    // instead of the wrong-passphrase answer (seen once in a suite run,
    // 2026-09-18). Built here deterministically: `{` and then bytes no
    // UTF-8 text contains.
    final file = File('${dir.path}/unlucky.sqlite')
      ..writeAsBytesSync([0x7B, ...List.filled(4095, 0xFF)]);
    expect(await BackupService.isJsonFile(file.path), isFalse);
    await expectLater(
      BackupService.restoreFile(db, file.path, passphrase: 'wrong'),
      throwsA(isA<BackupDecryptionException>()),
    );
  });

  test('a JSON file with a character cut by the 64-byte window is JSON',
      () async {
    // 62 ASCII bytes, then a two-byte character straddling byte 64.
    const json = '{"resourceType":"Bundle","type":"collection","id":"éééééé"}';
    final file = File('${dir.path}/cut.json')..writeAsStringSync(json);
    expect(utf8.encode(json).length, greaterThan(64));
    expect(await BackupService.isJsonFile(file.path), isTrue);
  });

  test(
      'a Bundle envelope restores through the same door; a plain Bundle '
      'is refused (HIPAA risk R10)', () async {
    await db.saveResource(patient('p1', 'Alpha'));
    final envelope = File('${dir.path}/backup.json')
      ..writeAsStringSync(await BackupService.create(db, 'correct horse'));
    expect(await BackupService.isJsonFile(envelope.path), isTrue);
    final fresh = FhirAntDb(NativeDatabase.memory());
    await fresh.initialize();
    final result = await BackupService.restoreFile(
      fresh,
      envelope.path,
      passphrase: 'correct horse',
    );
    expect(result.saved, 1);
    expect(await families(fresh), ['Alpha']);
    final plain = File('${dir.path}/plain.json')
      ..writeAsStringSync(
        jsonEncode((await BackupService.bundle(db)).toJson()),
      );
    await expectLater(
      BackupService.restoreFile(fresh, plain.path, passphrase: 'correct horse'),
      throwsA(isA<BackupNotEncrypted>()),
    );
    await fresh.close();
  });
}

/// A scanner that finds nothing, and runs [once] during its first scan.
class _SavingScanner implements FileScanner {
  _SavingScanner(this.once);

  final Future<void> Function() once;
  int scans = 0;

  @override
  Future<ScanResult> scan(Uint8List bytes) async {
    if (scans++ == 0) await once();
    return const ScanClean();
  }
}
