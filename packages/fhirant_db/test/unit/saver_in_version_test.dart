import 'dart:async';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// On a main server or the cloud ([FhirAntDb.savesSaverInVersion]), who
/// saved each version is kept in the version itself, as its
/// `local-saved-by` extension, and not in the `version_savers` table (Grey
/// 2026-12-20): a restore of the records alone drops that table. A phone
/// keeps the table and carries no extension.
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() => db.close());

  const amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
  const forged = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222';

  fhir.Patient patient(String id, [String? gender]) => fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': id,
        if (gender != null) 'gender': gender,
      });

  Future<T> asAmina<T>(Future<T> Function() f) =>
      runZoned(f, zoneValues: {savedByZoneKey: amina});

  /// Oldest first (getHistory answers newest first).
  Future<List<HistoryEntry>> history(String id) async =>
      (await db.getHistory(fhir.R4ResourceType.Patient, id))
        ..sort(
          (a, b) => int.parse(a.versionId).compareTo(int.parse(b.versionId)),
        );

  /// A version's meta: a tombstone's own, else its resource's.
  Map<String, dynamic>? metaOf(HistoryEntry e) => e.deleted
      ? e.meta
      : e.resource?.toJson()['meta'] as Map<String, dynamic>?;

  Future<int> tableRows() async => (await db
          .customSelect('SELECT COUNT(*) AS n FROM version_savers')
          .getSingle())
      .read<int>('n');

  String? savedByIn(Map<String, dynamic>? meta) => localSavedByOf(
        {'meta': meta},
      );

  group('on a server', () {
    setUp(() => db.savesSaverInVersion = true);

    test('a save, a second save and a delete each carry who saved them',
        () async {
      await asAmina(() => db.saveResource(patient('p1', 'male')));
      await asAmina(() => db.saveResource(patient('p1', 'female')));
      await asAmina(
        () => db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
      );
      final h = await history('p1');
      expect(h, hasLength(3));
      for (final e in h) {
        expect(savedByIn(metaOf(e)), amina, reason: 'version ${e.versionId}');
      }
      expect(h.last.deleted, isTrue);
      expect(await tableRows(), 0);
      // Who saved each version, as the versions say.
      expect(await db.versionSavers(['Patient/p1', 'Patient/none']), {
        'Patient/p1': {'1': amina, '2': amina, '3': amina},
      });
    });

    test('a list saved together carries who saved each', () async {
      await asAmina(
        () => db.saveResourceList([patient('p1'), patient('p2')]),
      );
      for (final id in ['p1', 'p2']) {
        expect(savedByIn(metaOf((await history(id)).single)), amina);
      }
      expect(await tableRows(), 0);
    });

    test('a saved-by a client sends is replaced by who saved it', () async {
      final sent = fhir.Patient.fromJson(
        withLocalSave(
          patient('p1').toJson(),
          '2026-12-19T10:05:00.000Z',
          savedBy: forged,
        ),
      );
      await asAmina(() => db.saveResource(sent));
      final meta = metaOf((await history('p1')).single);
      expect(savedByIn(meta), amina);
      expect(localSaveOf({'meta': meta}), isNull, reason: 'no saved-at');
      // With nobody signed in, it is dropped, not kept.
      await db.saveResource(sent);
      expect(savedByIn(metaOf((await history('p1')).last)), isNull);
    });

    test("a sync's own write keeps the stamp it carries", () async {
      final sent = fhir.Patient.fromJson(
        withLocalSave(
          patient('p1').toJson(),
          '2026-12-19T10:05:00.000Z',
          savedBy: forged,
        ),
      );
      await runZoned(
        () => asAmina(() => db.saveResource(sent)),
        zoneValues: {keepLocalSaveZoneKey: true},
      );
      final meta = metaOf((await history('p1')).single);
      expect(localSaveOf({'meta': meta})?.savedBy, forged);
      expect(await tableRows(), 0);
    });

    test(
        'a bulk load (the access log, the specification, sample data) '
        'stamps nobody, whoever\'s zone it runs in (review 2026-12-20: the '
        "access log's batch, flushed in one person's zone, was stamped as "
        'theirs)', () async {
      await asAmina(() => db.saveResources([patient('p1'), patient('p2')]));
      for (final id in ['p1', 'p2']) {
        expect(savedByIn(metaOf((await history(id)).single)), isNull);
      }
    });

    test('a save with nobody signed in carries no saver', () async {
      await db.saveResource(patient('p1'));
      expect(savedByIn(metaOf((await history('p1')).single)), isNull);
      expect(await db.versionSavers(['Patient/p1']), isEmpty);
    });
  });

  test('on a phone: the table, and no extension', () async {
    expect(db.savesSaverInVersion, isFalse);
    await asAmina(() => db.saveResource(patient('p1', 'male')));
    await asAmina(
      () => db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
    );
    for (final e in await history('p1')) {
      expect(hasLocalSave({'meta': metaOf(e)}), isFalse);
    }
    expect(
      (await db.versionSavers(['Patient/p1']))['Patient/p1']?.values.toSet(),
      {amina},
    );
  });
}
