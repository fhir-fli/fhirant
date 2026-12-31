import 'dart:async';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir show Resource;
import 'package:fhir_r4/fhir_r4.dart' show Patient, R4ResourceType;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 42: the people a phone asks the main server to let it sync as
/// (Grey 2026-12-16: a person is made on the phone; joining a main server
/// makes their account there, which syncs once an administrator approves
/// it), who saved each version here, and the records a sync holds back.
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await db.putOAuthClient(
      'phone-1',
      name: 'Ward phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    await db.putOAuthClient(
      'phone-2',
      name: 'Clinic phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
  });

  tearDown(() => db.close());

  const amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
  const okello = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222';

  Future<User> approve(String person, String phone, {String role = 'nurse'}) =>
      db.approvePersonPhone(
        person,
        phone,
        passwordHash: 'unusable',
        salt: 'salt',
        role: role,
        vouchedBy: FhirAntDb.vouchedByNobodyKnown,
      );

  group('a phone asks for a person', () {
    test('the first ask waits; asking again changes nothing but the name',
        () async {
      expect(
        await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello'),
        PersonPhoneStatus.waiting,
      );
      expect(
        await db.askPersonOnPhone(amina, 'phone-1', 'Amina A. Okello'),
        PersonPhoneStatus.waiting,
      );
      final rows = await db.personPhones();
      expect(rows, hasLength(1));
      expect(rows.single.name, 'Amina A. Okello');
      expect(rows.single.username, isNull);
      expect(await db.getUserByPersonId(amina), isNull);
    });

    test('approval makes the account, with the name as its username', () async {
      await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello');
      final user = await approve(amina, 'phone-1');
      expect(user.username, 'Amina Okello');
      expect(user.personId, amina);
      expect(user.role, 'nurse');
      expect(user.active, isTrue);
      expect((await db.getUserByPersonId(amina))!.id, user.id);
      expect(
        (await db.personPhone(amina, 'phone-1'))!.status,
        PersonPhoneStatus.approved,
      );
      expect(
        await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello'),
        PersonPhoneStatus.approved,
      );
    });

    test(
        'a second phone for the same person waits for its own approval, '
        'then shares the one account', () async {
      await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello');
      final first = await approve(amina, 'phone-1');
      expect(
        await db.askPersonOnPhone(amina, 'phone-2', 'Amina Okello'),
        PersonPhoneStatus.waiting,
      );
      final second = await approve(amina, 'phone-2', role: 'clinician');
      expect(second.id, first.id);
      // The account was made once; a later approval does not change its
      // role.
      expect(second.role, 'nurse');
    });

    test('two people of one name get two usernames', () async {
      await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello');
      await db.askPersonOnPhone(okello, 'phone-1', 'Amina Okello');
      final a = await approve(amina, 'phone-1');
      final b = await approve(okello, 'phone-1');
      expect(a.username, 'Amina Okello');
      expect(b.username, 'Amina Okello 2');
    });

    test('a name shorter than a username may be still makes one', () async {
      await db.askPersonOnPhone(amina, 'phone-1', 'Al');
      final a = await approve(amina, 'phone-1');
      expect(a.username.length, greaterThanOrEqualTo(3));
      expect(a.username, startsWith('Al'));
    });

    test('a refused person stays refused when asked again', () async {
      await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello');
      await db.refusePersonPhone(amina, 'phone-1');
      expect(
        await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello'),
        PersonPhoneStatus.refused,
      );
      expect(await db.getUserByPersonId(amina), isNull);
    });

    test('approving someone no phone asked for is refused', () async {
      expect(() => approve(amina, 'phone-1'), throwsStateError);
    });

    test("removing a phone removes its people's asks, not their accounts",
        () async {
      await db.askPersonOnPhone(amina, 'phone-1', 'Amina Okello');
      await approve(amina, 'phone-1');
      await db.deleteOAuthClient('phone-1');
      expect(await db.personPhone(amina, 'phone-1'), isNull);
      expect(await db.getUserByPersonId(amina), isNotNull);
    });
  });

  group('who saved each version', () {
    Patient patient(String id) => Patient.fromJson({
          'resourceType': 'Patient',
          'id': id,
          'active': true,
        });

    test('a save inside a savedBy zone records the person; outside, nobody',
        () async {
      await runZoned(
        () => db.saveResource(patient('a')),
        zoneValues: {savedByZoneKey: amina},
      );
      await db.saveResource(patient('a'));
      await runZoned(
        () => db.saveResourceList([patient('b'), patient('c')]),
        zoneValues: {savedByZoneKey: okello},
      );
      final savers =
          await db.versionSavers(['Patient/a', 'Patient/b', 'Patient/c']);
      expect(savers['Patient/a'], {'1': amina});
      expect(savers['Patient/b'], {'1': okello});
      expect(savers['Patient/c'], {'1': okello});
    });

    test('a delete records the person against the delete version', () async {
      await runZoned(
        () => db.saveResource(patient('a')),
        zoneValues: {savedByZoneKey: amina},
      );
      await runZoned(
        () => db.deleteResource(R4ResourceType.Patient, 'a'),
        zoneValues: {savedByZoneKey: okello},
      );
      expect(await db.latestVersionId('Patient', 'a'), '2');
      expect(
        (await db.versionSavers(['Patient/a']))['Patient/a'],
        {'1': amina, '2': okello},
      );
    });

    test('List, Group and Endpoint are keyed by their FHIR names', () async {
      // Their enum members are FhirList, FhirGroup and FhirEndpoint; the
      // key is the resource type as FHIR writes it (Scarab security,
      // 2026-12-26: a List's versions recorded no saver).
      for (final type in const ['List', 'Group', 'Endpoint']) {
        final r = fhir.Resource.fromJson({
          'resourceType': type,
          'id': 'x',
          if (type == 'List') ...{'status': 'current', 'mode': 'working'},
          if (type == 'Group') ...{'type': 'person', 'actual': true},
          if (type == 'Endpoint') ...{
            'status': 'active',
            'connectionType': {'code': 'hl7-fhir-rest'},
            'payloadType': [
              {'text': 'any'},
            ],
            'address': 'https://example.org/fhir',
          },
        });
        await runZoned(
          () => db.saveResource(r),
          zoneValues: {savedByZoneKey: amina},
        );
        expect(await db.heldKeys([r]), {'$type/x'}, reason: type);
        await runZoned(
          () => db.deleteResource(R4ResourceType.fromString(type)!, 'x'),
          zoneValues: {savedByZoneKey: okello},
        );
        expect(
          (await db.versionSavers(['$type/x']))['$type/x'],
          {'1': amina, '2': okello},
          reason: type,
        );
      }
    });

    test('a failed save records nobody', () async {
      await db.saveResource(patient('a'));
      await expectLater(
        runZoned(
          () => db.saveResource(patient('a'), ifMatchVersion: '9'),
          zoneValues: {savedByZoneKey: amina},
        ),
        throwsA(anything),
      );
      expect(await db.versionSavers(['Patient/a']), isEmpty);
    });
  });

  test('the records a sync holds back are kept per peer and replaced whole',
      () async {
    expect(await db.syncWaiting('https://main'), isEmpty);
    await db.setSyncWaiting('https://main', {'Patient/a', 'Patient/b'});
    await db.setSyncWaiting('https://other', {'Patient/z'});
    await db.setSyncWaiting('https://main', {'Patient/b'});
    expect(await db.syncWaiting('https://main'), {'Patient/b'});
    expect(await db.syncWaiting('https://other'), {'Patient/z'});
  });
}
