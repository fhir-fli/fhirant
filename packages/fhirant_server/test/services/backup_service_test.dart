// Markup split across string literals: no space belongs between them.
// ignore_for_file: missing_whitespace_between_adjacent_strings

import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:test/test.dart';

/// The export and restore the app runs, without HTTP.
///
/// This is the device-to-device path: the at-rest key is sealed in platform
/// secure storage and cannot travel with the data, so a passphrase-wrapped
/// export is the only way a record survives the phone holding it. These run
/// against a real database because the thing worth proving is that the
/// records come back, not that a method was called.
void main() {
  late FhirAntDb db;

  setUp(() {
    db = FhirAntDb(NativeDatabase.memory());
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> seed() async {
    await db.saveResource(
      fhir.Patient(
        id: 'pat-1'.toFhirId,
        name: [fhir.HumanName(family: 'Okello'.toFhirString)],
      ),
    );
    await db.saveResource(
      fhir.Observation(
        id: 'obs-1'.toFhirId,
        status: fhir.ObservationStatus.final_,
        code: fhir.CodeableConcept(text: 'weight'.toFhirString),
        subject: fhir.Reference(reference: 'Patient/pat-1'.toFhirString),
      ),
    );
  }

  test('an export restores onto an empty device', () async {
    // The whole point: the phone died, this is the replacement.
    await seed();
    final envelope = await BackupService.create(db, 'correct horse battery');

    final replacement = FhirAntDb(NativeDatabase.memory());
    final result = await BackupService.restore(
      replacement,
      envelope,
      passphrase: 'correct horse battery',
    );

    expect(result.saved, equals(2));
    expect(result.failed, isZero);
    final patient =
        await replacement.getResource(fhir.R4ResourceType.Patient, 'pat-1');
    expect(patient, isNotNull);
    expect(
      (patient! as fhir.Patient).name?.first.family?.valueString,
      equals('Okello'),
    );
    await replacement.close();
  });

  test(
      'on a server, who saved each record comes back with it, not who ran '
      'the restore; a phone keeps none (review 2026-12-20)', () async {
    const amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
    const admin = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222';
    db.savesSaverInVersion = true;
    await runZoned(seed, zoneValues: {savedByZoneKey: amina});
    final envelope = await BackupService.create(db, 'correct horse battery');
    for (final server in [true, false]) {
      final replacement = FhirAntDb(NativeDatabase.memory())
        ..savesSaverInVersion = server;
      try {
        await runZoned(
          () => BackupService.restore(
            replacement,
            envelope,
            passphrase: 'correct horse battery',
          ),
          zoneValues: {savedByZoneKey: admin},
        );
        final patient = (await replacement.getResource(
          fhir.R4ResourceType.Patient,
          'pat-1',
        ))!
            .toJson();
        expect(
          localSavedByOf(patient),
          server ? amina : isNull,
          reason: server ? 'server' : 'phone',
        );
        if (!server) expect(hasLocalSave(patient), isFalse);
      } finally {
        await replacement.close();
      }
    }
  });

  test('the exported file carries no readable patient data', () async {
    // It is expected to sit on removable media.
    await seed();
    final envelope = await BackupService.create(db, 'correct horse battery');
    expect(envelope, isNot(contains('Okello')));
    expect(envelope, isNot(contains('pat-1')));
    expect(envelope, isNot(contains('correct horse battery')));
  });

  test('a wrong passphrase does not open it', () async {
    await seed();
    final envelope = await BackupService.create(db, 'correct horse battery');
    final replacement = FhirAntDb(NativeDatabase.memory());
    await expectLater(
      BackupService.restore(
        replacement,
        envelope,
        passphrase: 'correct horse battery staple',
      ),
      throwsA(isA<BackupDecryptionException>()),
    );
    await replacement.close();
  });

  test('an encrypted file with no passphrase is refused, not guessed at',
      () async {
    await seed();
    final envelope = await BackupService.create(db, 'correct horse battery');
    await expectLater(
      BackupService.restore(db, envelope),
      throwsA(isA<BackupPassphraseRequired>()),
    );
  });

  test('an export cannot be made without a passphrase', () async {
    // An unencrypted export would undo the at-rest protection at the exact
    // moment the record is most exposed.
    await seed();
    await expectLater(
      BackupService.create(db, ''),
      throwsA(isA<BackupPassphraseRequired>()),
    );
  });

  test('a plain FHIR Bundle is refused, with or without a passphrase',
      () async {
    // HIPAA risk R10 (hipaa-program 02-risk-analysis.md, plan row 9):
    // "refuse unencrypted restore". This used to restore.
    final bundle = jsonEncode(
      fhir.Bundle(
        type: fhir.BundleType.collection,
        entry: [
          fhir.BundleEntry(
            resource: fhir.Patient(id: 'imported'.toFhirId),
          ),
        ],
      ).toJson(),
    );
    for (final passphrase in [null, 'correct horse battery']) {
      await expectLater(
        BackupService.restore(db, bundle, passphrase: passphrase),
        throwsA(isA<BackupNotEncrypted>()),
      );
    }
    expect(
      await db.getResource(fhir.R4ResourceType.Patient, 'imported'),
      isNull,
    );
  });

  test('a backup whose content is not FHIR is reported, not swallowed',
      () async {
    for (final content in ['{"resourceType":"Patient"}', 'not json at all']) {
      await expectLater(
        BackupService.restore(
          db,
          BackupCrypto.encrypt(content, 'correct horse battery'),
          passphrase: 'correct horse battery',
        ),
        throwsA(isA<FormatException>()),
      );
    }
  });

  test('an empty database exports and restores to nothing', () async {
    final envelope = await BackupService.create(db, 'correct horse battery');
    final replacement = FhirAntDb(NativeDatabase.memory());
    final result = await BackupService.restore(
      replacement,
      envelope,
      passphrase: 'correct horse battery',
    );
    expect(result.saved, isZero);
    expect(result.failed, isZero);
    await replacement.close();
  });

  test('a restore reports what it could not take rather than aborting',
      () async {
    // One bad entry must not turn into no record at all.
    final bundle = jsonEncode({
      'resourceType': 'Bundle',
      'type': 'collection',
      'entry': [
        {
          'resource': {'resourceType': 'Patient', 'id': 'good-1'},
        },
        <String, dynamic>{},
        {
          'resource': {'resourceType': 'Patient', 'id': 'good-2'},
        },
      ],
    });
    final result = await BackupService.restore(
      db,
      BackupCrypto.encrypt(bundle, 'correct horse battery'),
      passphrase: 'correct horse battery',
    );
    expect(result.saved, equals(2));
    expect(result.failed, equals(1));
    expect(result.failures.single, contains('no resource'));
    for (final id in ['good-1', 'good-2']) {
      expect(
        await db.getResource(fhir.R4ResourceType.Patient, id),
        isNotNull,
        reason: 'a sibling entry failing must not discard $id',
      );
    }
  });

  test('a restore with no scanner still holds narratives to the rules',
      () async {
    // Review 2026-12-26: the phone's restore passes no scanner, and the
    // narrative and file-type rules used to run only with one.
    final bundle = jsonEncode({
      'resourceType': 'Bundle',
      'type': 'collection',
      'entry': [
        {
          'resource': {
            'resourceType': 'Observation',
            'id': 'tracked',
            'status': 'final',
            'code': {'text': 'BP'},
            'text': {
              'status': 'additional',
              'div': '<div xmlns="http://www.w3.org/1999/xhtml">'
                  '<img src="https://tracker.example/p.gif" alt="x"/></div>',
            },
          },
        },
        {
          'resource': {'resourceType': 'Patient', 'id': 'kept'},
        },
      ],
    });
    final result = await BackupService.restore(
      db,
      BackupCrypto.encrypt(bundle, 'correct horse battery'),
      passphrase: 'correct horse battery',
    );
    expect(result.saved, 1);
    expect(result.failures.single, contains('outside the resource'));
    expect(
      await db.getResource(fhir.R4ResourceType.Observation, 'tracked'),
      isNull,
    );
  });

  group('a signed note held here', () {
    Map<String, dynamic> note(String id, String docStatus, String text) => {
          'resourceType': 'DocumentReference',
          'id': id,
          'status': 'current',
          'docStatus': docStatus,
          'subject': {'reference': 'Patient/pat-1'},
          if (docStatus != 'preliminary')
            'authenticator': {'reference': 'Practitioner/signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(text)),
              },
            },
          ],
        };

    Future<BackupRestoreResult> restore(List<Map<String, dynamic>> notes) =>
        BackupService.restore(
          db,
          BackupCrypto.encrypt(
            jsonEncode({
              'resourceType': 'Bundle',
              'type': 'collection',
              'entry': [
                for (final n in notes) {'resource': n},
              ],
            }),
            'correct horse battery',
          ),
          passphrase: 'correct horse battery',
        );

    String? textOf(fhir.Resource? r) => utf8.decode(
          base64Decode(
            (r! as fhir.DocumentReference)
                .content
                .first
                .attachment
                .data!
                .valueString!,
          ),
        );

    setUp(() async {
      for (final n in [
        note('signed', 'final', 'Seen on rounds.'),
        note('draft', 'preliminary', 'Started.'),
      ]) {
        await db.saveResource(fhir.Resource.fromJson(n));
      }
    });

    // Grey 2026-12-29 (request_authorization.dart, staffRecordIdRefusal).
    test("a staff record comes in only at its person's id", () async {
      const person = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
      Map<String, dynamic> staff(String id) => {
            'resourceType': 'Practitioner',
            'id': id,
            'identifier': [
              {'system': 'urn:ietf:rfc:3986', 'value': person},
            ],
          };
      final refused = await restore([staff('elsewhere')]);
      expect(refused.saved, 0);
      expect(refused.failures.single, contains('has that id as its own'));
      expect(
        await db.getResource(fhir.R4ResourceType.Practitioner, 'elsewhere'),
        isNull,
      );
      final taken =
          await restore([staff('00000000-0000-4000-8000-00000000000a')]);
      expect(taken.failures, isEmpty);
      expect(taken.saved, 1);
    });

    test('is not overwritten by a restore with other content', () async {
      final result =
          await restore([note('signed', 'final', 'Something else.')]);
      expect(result.saved, 0);
      expect(result.failures.single, contains('not overwritten by a restore'));
      expect(
        textOf(
          await db.getResource(fhir.R4ResourceType.DocumentReference, 'signed'),
        ),
        'Seen on rounds.',
      );
    });

    test('brought by one entry of a backup, is held by the next', () async {
      final result = await restore([
        note('fresh', 'final', 'First.'),
        note('fresh', 'final', 'Second.'),
      ]);
      expect(result.saved, 1);
      expect(result.failures.single, contains('not overwritten by a restore'));
      expect(
        textOf(
          await db.getResource(fhir.R4ResourceType.DocumentReference, 'fresh'),
        ),
        'First.',
      );
    });

    // Review 2026-12-28: a restore, an administrator's act, wrote other
    // words into a colleague's draft and signed it.
    test('a draft held here is not written over either, signed or not',
        () async {
      for (final docStatus in ['preliminary', 'final']) {
        final result =
            await restore([note('draft', docStatus, 'Someone else wrote.')]);
        expect(result.saved, 0, reason: docStatus);
        expect(
          result.failures.single,
          contains('not overwritten by a restore'),
          reason: docStatus,
        );
        final held = await db.getResource(
          fhir.R4ResourceType.DocumentReference,
          'draft',
        );
        expect(textOf(held), 'Started.', reason: docStatus);
        expect(
          (held! as fhir.DocumentReference).docStatus?.valueString,
          'preliminary',
          reason: docStatus,
        );
      }
    });

    // Third review, 2026-12-28.
    test('held with the same content, it is not written again', () async {
      final result =
          await restore([note('signed', 'final', 'Seen on rounds.')]);
      expect(result.failures, isEmpty);
      expect(
        await db.getHistory(fhir.R4ResourceType.DocumentReference, 'signed'),
        hasLength(1),
      );
    });

    test('a note not held comes in only in the shape every note has', () async {
      Map<String, dynamic> reason(String text) => {
            'extension': [
              {
                'url': 'http://hl7.org/fhir/StructureDefinition/'
                    'event-statusReason',
                'valueCodeableConcept': {'text': text},
              },
            ],
          };
      final good = [
        {...note('g1', 'amended', 'x'), ...reason('Typo')},
        {
          ...note('g2', 'entered-in-error', 'x'),
          'status': 'entered-in-error',
          ...reason('Wrong patient'),
        },
      ];
      final bad = [
        note('b1', 'final', 'x')..remove('authenticator'),
        {
          ...note('b2', 'final', 'x'),
          'content': [
            {
              'attachment': {'contentType': 'text/plain', 'url': 'Binary/w'},
            },
          ],
        },
        note('b3', 'amended', 'x'),
        {...note('b4', 'entered-in-error', 'x'), 'status': 'entered-in-error'},
        {...note('b5', 'final', 'x'), 'status': 'entered-in-error'},
      ];
      final result = await restore([...good, ...bad]);
      expect(result.saved, good.length);
      expect(result.failures, hasLength(bad.length));
      for (final n in bad) {
        expect(
          await db.getResource(
            fhir.R4ResourceType.DocumentReference,
            n['id']! as String,
          ),
          isNull,
          reason: '${n['id']}',
        );
      }
    });

    test('restores with the same content, and one not held restores', () async {
      final result = await restore([
        note('signed', 'final', 'Seen on rounds.'),
        note('draft', 'preliminary', 'Started.'),
        note('new', 'final', 'Not held here.'),
      ]);
      expect(result.failures, isEmpty);
      expect(result.saved, 3);
      expect(
        textOf(
          await db.getResource(fhir.R4ResourceType.DocumentReference, 'new'),
        ),
        'Not held here.',
      );
    });
  });

  test('two exports of the same data differ', () async {
    // Fresh salt and nonce per export: identical ciphertext would leak that
    // nothing changed between two backups.
    await seed();
    final first = await BackupService.create(db, 'correct horse battery');
    final second = await BackupService.create(db, 'correct horse battery');
    expect(first, isNot(equals(second)));
  });
}
