import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/bundle_handler.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// A sync between our servers keeps a delete of a record deleted already
/// as a second tombstone (FhirAntDb.addTombstoneOverDelete), and the
/// access log names the patient the record was about (review
/// 2026-12-20: it named none).
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.saveResource(
      fhir.Observation.fromJson({
        'resourceType': 'Observation',
        'id': 'o1',
        'status': 'final',
        'code': {'text': 'weight'},
        'subject': {'reference': 'Patient/p9'},
      }),
    );
    await db.deleteResource(fhir.R4ResourceType.Observation, 'o1');
  });

  tearDown(() => db.close());

  Future<Response> deleteAgain({required bool overDelete}) => bundleHandler(
        Request(
          'POST',
          Uri.parse('http://localhost/'),
          body: jsonEncode({
            'resourceType': 'Bundle',
            'type': 'history',
            'entry': [
              {
                'request': {'method': 'DELETE', 'url': 'Observation/o1'},
              },
            ],
          }),
          context: {
            syncWrittenHookKey: (List<WrittenVersion> _) async {},
            if (overDelete) syncTombstoneOverDeleteKey: {0},
          },
        ),
        db,
      );

  Future<List<bool>> deletes() async => [
        for (final e
            in await db.getHistory(fhir.R4ResourceType.Observation, 'o1'))
          e.deleted,
      ];

  test(
      'a sync between servers writes the second tombstone and logs the '
      "record's patient", () async {
    final response = await deleteAgain(overDelete: true);
    expect(response.statusCode, inInclusiveRange(200, 299));
    expect(await deletes(), [true, true, false]);
    final entries = response.context['audit_entries']! as List;
    expect((entries.single as Map)['patient'], 'Patient/p9');
  });

  for (final (name, json) in [
    (
      'Task.for',
      {
        'resourceType': 'Task',
        'id': 't1',
        'status': 'requested',
        'intent': 'order',
        'for': {'reference': 'Patient/p9'},
      },
    ),
    (
      'Coverage.beneficiary',
      {
        'resourceType': 'Coverage',
        'id': 'c1',
        'status': 'active',
        'beneficiary': {'reference': 'Patient/p9'},
        'payor': [
          {'reference': 'Organization/o'},
        ],
      },
    ),
    (
      'an absolute subject reference',
      {
        'resourceType': 'Observation',
        'id': 'o2',
        'status': 'final',
        'code': {'text': 'weight'},
        'subject': {'reference': 'https://ground.example/fhir/Patient/p9'},
      },
    ),
  ]) {
    test("the access log names the patient of $name, as subjectOfCare does",
        () async {
      final resource = fhir.Resource.fromJson(json);
      await db.saveResource(resource);
      final type =
          fhir.R4ResourceType.fromString(json['resourceType']! as String)!;
      final id = json['id']! as String;
      expect(await db.subjectOfCare(type.name, id), 'p9');
      await db.deleteResource(type, id);
      final response = await bundleHandler(
        Request(
          'POST',
          Uri.parse('http://localhost/'),
          body: jsonEncode({
            'resourceType': 'Bundle',
            'type': 'history',
            'entry': [
              {
                'request': {'method': 'DELETE', 'url': '${type.name}/$id'},
              },
            ],
          }),
          context: {
            syncWrittenHookKey: (List<WrittenVersion> _) async {},
            syncTombstoneOverDeleteKey: {0},
          },
        ),
        db,
      );
      expect(response.statusCode, inInclusiveRange(200, 299));
      final entries = response.context['audit_entries']! as List;
      expect((entries.single as Map)['patient'], 'Patient/p9');
    });
  }

  test('without the key (a phone, a person) nothing is written', () async {
    await deleteAgain(overDelete: false);
    expect(await deletes(), [true, false]);
  });

  test(
      'a record made again since the sync read it deleted is not deleted: '
      'refused, so the sync reads again', () async {
    await db.saveResource(
      fhir.Observation.fromJson({
        'resourceType': 'Observation',
        'id': 'o1',
        'status': 'final',
        'code': {'text': 'height'},
        'subject': {'reference': 'Patient/p9'},
      }),
    );
    final response = await deleteAgain(overDelete: true);
    expect(response.statusCode, isNot(inInclusiveRange(200, 299)));
    expect(
      await db.getResource(fhir.R4ResourceType.Observation, 'o1'),
      isNotNull,
    );
  });
}
