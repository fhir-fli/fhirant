import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/bundle_handler.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// A sync's write to a record it read as not held is refused (412) when
/// the record is held by then ([syncExpectAbsentKey]; review 2026-12-30:
/// with no version for `If-Match` to name, a record made in between was
/// written over).
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() => db.close());

  Map<String, dynamic> patient(String gender) =>
      {'resourceType': 'Patient', 'id': 'p1', 'gender': gender};

  Future<Response> write(
    Map<String, dynamic>? json, {
    Set<int>? expectAbsent,
    bool bySync = true,
  }) =>
      bundleHandler(
        Request(
          'POST',
          Uri.parse('http://localhost/'),
          body: jsonEncode({
            'resourceType': 'Bundle',
            'type': 'history',
            'entry': [
              {
                if (json != null) 'resource': json,
                'request': {
                  'method': json == null ? 'DELETE' : 'PUT',
                  'url': 'Patient/p1',
                },
              },
            ],
          }),
          context: {
            if (bySync) syncWrittenHookKey: (List<WrittenVersion> _) async {},
            if (expectAbsent != null) syncExpectAbsentKey: expectAbsent,
          },
        ),
        db,
      );

  Future<String?> gender() async =>
      (await db.getResource(fhir.R4ResourceType.Patient, 'p1'))
          ?.toJson()['gender'] as String?;

  test('a record held by now is not written over, nor deleted', () async {
    await db.saveResource(fhir.Resource.fromJson(patient('female')));
    for (final json in [patient('male'), null]) {
      final response = await write(json, expectAbsent: {0});
      expect(response.statusCode, 412);
      expect(await response.readAsString(), contains('is held now'));
      expect(await gender(), 'female');
    }
    expect(
      await db.getResourceHistory(fhir.R4ResourceType.Patient, 'p1'),
      hasLength(1),
    );
  });

  test('a record not held, or deleted, is written', () async {
    expect(
      (await write(patient('male'), expectAbsent: {0})).statusCode,
      inInclusiveRange(200, 299),
    );
    expect(await gender(), 'male');
    await db.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    expect(
      (await write(patient('other'), expectAbsent: {0})).statusCode,
      inInclusiveRange(200, 299),
    );
    expect(await gender(), 'other');
  });

  test('an entry the sync did not mark is written as before', () async {
    await db.saveResource(fhir.Resource.fromJson(patient('female')));
    expect(
      (await write(patient('male'), expectAbsent: {1})).statusCode,
      inInclusiveRange(200, 299),
    );
    expect(await gender(), 'male');
  });

  test('the mark means nothing on a request that is no sync', () async {
    await db.saveResource(fhir.Resource.fromJson(patient('female')));
    expect(
      (await write(patient('male'), expectAbsent: {0}, bySync: false))
          .statusCode,
      inInclusiveRange(200, 299),
    );
    expect(await gender(), 'male');
  });
}
