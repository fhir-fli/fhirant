import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// A restore and the people phones sync as (Grey 2026-12-16: one account
/// per person, approved per phone). Run here, not in fhirant_db: this
/// package's build has the cipher a backup needs (sqlite3mc).
void main() {
  const amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
  const phone = 'urn:uuid:aaaaaaaa-0000-4000-8000-000000000001';
  late Directory dir;
  late FhirAntDb from;
  late FhirAntDb to;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('restore_people');
    from = FhirAntDb(NativeDatabase.memory());
    await from.initialize();
    to = FhirAntDb(NativeDatabase.memory());
    await to.initialize();
    await from.putOAuthClient(
      phone,
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    await from.askPersonOnPhone(amina, phone, 'Amina Okello');
    await from.approvePersonPhone(
      amina,
      phone,
      passwordHash: 'x',
      salt: 'y',
      vouchedBy: FhirAntDb.vouchedByNobodyKnown,
    );
    await runZoned(
      () => from.saveResource(
        fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p1'}),
      ),
      zoneValues: {savedByZoneKey: amina},
    );
    await from.setSyncWaiting('https://main', {'Patient/p1'});
  });
  tearDown(() async {
    await from.close();
    await to.close();
    dir.deleteSync(recursive: true);
  });

  Future<String> backup() async {
    final path = '${dir.path}/b.sqlite';
    await from.copyEncrypted(path, 'correct horse');
    return path;
  }

  test(
      'a restore without the server state brings no approval, saver or '
      'waiting list with the records', () async {
    await to.restoreEncrypted(
      await backup(),
      'correct horse',
      withServerState: false,
    );
    expect(await to.getResource(fhir.R4ResourceType.Patient, 'p1'), isNotNull);
    expect(await to.personPhone(amina, phone), isNull);
    expect(await to.versionSavers(['Patient/p1']), isEmpty);
    expect(await to.syncWaiting('https://main'), isEmpty);
  });

  test(
      "on a server, who saved each version is in it, so a restore of the "
      'records alone keeps it (Grey 2026-12-20)', () async {
    final server = FhirAntDb(NativeDatabase.memory())
      ..savesSaverInVersion = true;
    await server.initialize();
    final restored = FhirAntDb(NativeDatabase.memory())
      ..savesSaverInVersion = true;
    await restored.initialize();
    try {
      await runZoned(
        () async {
          await server.saveResource(
            fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p1'}),
          );
          await server.deleteResource(fhir.R4ResourceType.Patient, 'p1');
        },
        zoneValues: {savedByZoneKey: amina},
      );
      final path = '${dir.path}/server.sqlite';
      await server.copyEncrypted(path, 'correct horse');
      await restored.restoreEncrypted(
        path,
        'correct horse',
        withServerState: false,
      );
      expect(await restored.versionSavers(['Patient/p1']), {
        'Patient/p1': {'1': amina, '2': amina},
      });
    } finally {
      await server.close();
      await restored.close();
    }
  });

  test('a restore with the server state brings all three', () async {
    await to.restoreEncrypted(await backup(), 'correct horse');
    expect(
      (await to.personPhone(amina, phone))?.status,
      PersonPhoneStatus.approved,
    );
    expect(await to.versionSavers(['Patient/p1']), {
      'Patient/p1': {'1': amina},
    });
    expect(await to.syncWaiting('https://main'), {'Patient/p1'});
  });

  test('a restored account keeps whether it may add people', () async {
    await from.setCanAddPeople((await from.getUserByPersonId(amina))!.id, true);
    await to.restoreEncrypted(await backup(), 'correct horse');
    expect((await to.getUserByPersonId(amina))!.canAddPeople, isTrue);
  });

  test(
      "a backup's account for a person who has one here is left out, and "
      'the rest of the restore goes on', () async {
    await to.putOAuthClient(
      phone,
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    await to.askPersonOnPhone(amina, phone, 'Amina O.');
    await to.approvePersonPhone(
      amina,
      phone,
      passwordHash: 'x',
      salt: 'y',
      role: 'readonly',
      vouchedBy: FhirAntDb.vouchedByNobodyKnown,
    );
    await to.restoreEncrypted(await backup(), 'correct horse');
    final here = (await to.getUserByPersonId(amina))!;
    expect(here.username, 'Amina O.');
    expect(here.role, 'readonly');
    expect(await to.getResource(fhir.R4ResourceType.Patient, 'p1'), isNotNull);
  });

  test(
      "a backup's approved person whose account is left out (its name is "
      'taken here) is asked about again, not approved with no account',
      () async {
    const other = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222';
    await to.putOAuthClient(
      phone,
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    await to.askPersonOnPhone(other, phone, 'Amina Okello');
    await to.approvePersonPhone(
      other,
      phone,
      passwordHash: 'x',
      salt: 'y',
      vouchedBy: FhirAntDb.vouchedByNobodyKnown,
    );
    await to.restoreEncrypted(await backup(), 'correct horse');
    expect(await to.getUserByPersonId(amina), isNull);
    expect(
      (await to.personPhone(amina, phone))?.status,
      PersonPhoneStatus.waiting,
    );
    expect(
      (await to.personPhone(other, phone))?.status,
      PersonPhoneStatus.approved,
    );
  });
}
