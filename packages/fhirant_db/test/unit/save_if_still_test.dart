import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// `saveResourceIfStill`: a save that writes only if the record is as the
/// caller judged it (review 2026-12-28).
void main() {
  late FhirAntDb db;

  fhir.Patient patient(String family) => fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'p',
        'name': [
          {'family': family},
        ],
      });

  Future<String?> family() async => ((await db.getResource(
        fhir.R4ResourceType.Patient,
        'p',
      ))! as fhir.Patient)
          .name!
          .single
          .family!
          .valueString;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() async => db.close());

  test('writes a record never held when none was judged', () async {
    await db.saveResourceIfStill(patient('A'), judged: null);
    expect(await family(), 'A');
  });

  test('writes nothing over a record made since none was judged', () async {
    await db.saveResource(patient('A'));
    await expectLater(
      db.saveResourceIfStill(patient('B'), judged: null),
      throwsA(
        isA<ChangedMeanwhile>()
            .having((e) => e.judged, 'judged', isNull)
            .having((e) => e.now, 'now', '1'),
      ),
    );
    expect(await family(), 'A');
    expect(await db.latestVersionId('Patient', 'p'), '1');
  });

  test('writes over the version judged, and not over a later one', () async {
    await db.saveResource(patient('A'));
    await db.saveResourceIfStill(patient('B'), judged: '1');
    expect(await family(), 'B');
    await expectLater(
      db.saveResourceIfStill(patient('C'), judged: '1'),
      throwsA(isA<ChangedMeanwhile>()),
    );
    expect(await family(), 'B');
  });

  test('a delete since the judging counts as a change', () async {
    await db.saveResource(patient('A'));
    await db.deleteResource(fhir.R4ResourceType.Patient, 'p');
    await expectLater(
      db.saveResourceIfStill(patient('B'), judged: '1'),
      throwsA(isA<ChangedMeanwhile>().having((e) => e.now, 'now', '2')),
    );
    // Judged as deleted, it is written again.
    await db.saveResourceIfStill(patient('B'), judged: '2');
    expect(await family(), 'B');
  });

  test('a delete goes through only on the version judged', () async {
    await db.saveResource(patient('A'));
    await db.saveResource(patient('B'));
    await expectLater(
      db.deleteResourceIfStill(fhir.R4ResourceType.Patient, 'p', judged: '1'),
      throwsA(
        isA<ChangedMeanwhile>()
            .having((e) => e.judged, 'judged', '1')
            .having((e) => e.now, 'now', '2'),
      ),
    );
    expect(await family(), 'B');
    expect(await db.latestVersionId('Patient', 'p'), '2');
    expect(
      await db.deleteResourceIfStill(
        fhir.R4ResourceType.Patient,
        'p',
        judged: '2',
      ),
      isTrue,
    );
    expect(await db.getResource(fhir.R4ResourceType.Patient, 'p'), isNull);
  });

  test('the If-Match version is still checked', () async {
    await db.saveResource(patient('A'));
    await expectLater(
      db.saveResourceIfStill(patient('B'), judged: '1', ifMatchVersion: '7'),
      throwsA(isA<VersionConflict>()),
    );
    expect(await family(), 'A');
  });
}
