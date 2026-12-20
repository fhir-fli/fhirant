import 'dart:async';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// The local-save extensions (lib/db/local_save.dart) are kept only on a
/// sync's own writes; every other save drops them (Grey 2026-12-19).
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() => db.close());

  const at = '2026-12-19T10:05:00.000Z';
  const by = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
  final other = {'url': 'http://example.org/other', 'valueString': 'kept'};

  fhir.Patient patient(String id) => fhir.Patient.fromJson(
        withLocalSave(
          {
            'resourceType': 'Patient',
            'id': id,
            'meta': {
              'extension': [other],
            },
          },
          at,
          savedBy: by,
        ),
      );

  Future<Map<String, dynamic>> stored(String id) async =>
      (await db.getResource(fhir.R4ResourceType.Patient, id))!.toJson();

  Future<T> asSync<T>(Future<T> Function() f) =>
      runZoned(f, zoneValues: {keepLocalSaveZoneKey: true});

  test('saveResource drops them, keeping any other meta extension', () async {
    await db.saveResource(patient('a'));
    final json = await stored('a');
    expect(localSaveOf(json), isNull);
    expect((json['meta'] as Map)['extension'], [other]);
  });

  test('saveResources and saveResourceList drop them', () async {
    await db.saveResources([patient('b')]);
    await db.saveResourceList([patient('c')]);
    expect(localSaveOf(await stored('b')), isNull);
    expect(localSaveOf(await stored('c')), isNull);
  });

  test('a sync keeps them', () async {
    await asSync(() => db.saveResource(patient('d')));
    expect(
      localSaveOf(await stored('d')),
      (savedAt: at, savedBy: by, clockAhead: false),
    );
  });

  test('a delete keeps tombstone meta only from a sync', () async {
    await db.saveResource(patient('e'));
    await db.saveResource(patient('f'));
    final meta = {'extension': localSaveExtensions(at, savedBy: by)};
    await db.deleteResource(
      fhir.R4ResourceType.Patient,
      'e',
      tombstoneMeta: meta,
    );
    await asSync(
      () => db.deleteResource(
        fhir.R4ResourceType.Patient,
        'f',
        tombstoneMeta: meta,
      ),
    );
    final e = (await db.getHistory(fhir.R4ResourceType.Patient, 'e')).first;
    final f = (await db.getHistory(fhir.R4ResourceType.Patient, 'f')).first;
    expect(localSaveOf({'meta': e.meta}), isNull);
    expect(
      localSaveOf({'meta': f.meta}),
      (savedAt: at, savedBy: by, clockAhead: false),
    );
  });

  test('withoutLocalSave drops an emptied meta, keeps the rest', () {
    expect(
      withoutLocalSave(withLocalSave({'resourceType': 'Patient'}, at)),
      {'resourceType': 'Patient'},
    );
    final json = {
      'resourceType': 'Patient',
      'meta': {'versionId': '2'},
    };
    expect(withoutLocalSave(json), same(json));
  });

  test('a version kept as sent carries the copy mark; no other does', () {
    final copy = withLocalSave(
      {'resourceType': 'Patient'},
      at,
      savedBy: by,
      sentCopy: true,
    );
    expect(isSentCopy(copy), isTrue);
    expect(localSaveOf(copy), (savedAt: at, savedBy: by, clockAhead: false));
    expect(isSentCopy(withLocalSave({'resourceType': 'Patient'}, at)), isFalse);
    // Stamping again replaces the mark with the new one.
    expect(isSentCopy(withLocalSave(copy, at)), isFalse);
    expect(isSentCopy(withoutLocalSave(copy)), isFalse);
  });

  test('a tombstone kept as sent carries the copy mark in its meta', () {
    expect(
      isSentCopyMeta({
        'extension': localSaveExtensions(at, sentCopy: true),
      }),
      isTrue,
    );
    expect(isSentCopyMeta({'extension': localSaveExtensions(at)}), isFalse);
    expect(isSentCopyMeta(null), isFalse);
  });

  test('a save time ahead of the storing clock keeps its time, marked', () {
    final json = withLocalSave(
      {'resourceType': 'Patient'},
      at,
      savedBy: by,
      clockAhead: true,
    );
    expect(localSaveOf(json), (savedAt: at, savedBy: by, clockAhead: true));
    // Stamping again without it drops the mark; the copy mark is apart.
    expect(localSaveOf(withLocalSave(json, at))?.clockAhead, isFalse);
    expect(isSentCopy(json), isFalse);
    // A phone never carries it: removed with the rest.
    expect(withoutLocalSave(json), {'resourceType': 'Patient'});
    expect(
      localSaveOf({
        'meta': {'extension': localSaveExtensions(at, clockAhead: true)},
      })?.clockAhead,
      isTrue,
    );
  });
}
