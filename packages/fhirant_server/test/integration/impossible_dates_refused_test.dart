// A resource whose date is not a real date is refused, not stored cut short.
//
// fhir_r4 0.15.0 read birthDate "2025-13-45" as "2025", "2025-1-01" as
// "2025" and "2025-03-07junk" as "2025-03-07", so POST and PUT /Patient
// stored them (201), and a forecast read a dose whose
// Immunization.expirationDate was "2025-13-45" (review 7 of PR #173).
// "2025-02-30" and "2025-06-31" were caught only by an assert: `dart test`
// runs with asserts on, so those rows pass on 0.15.0 too, and guard the
// compiled server (asserts off), where 0.15.0 stored them. fhir_r4 0.16.0
// refuses a date that is not whole in every build. R4B
// profiles-types.json 4.3.0, date and dateTime: "Dates SHALL be valid
// dates."
import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

void main() {
  late FhirAntDb testDb;
  late Handler handler;
  late String authToken;

  setUp(() async {
    final server = await createTestServer();
    testDb = server.db;
    handler = server.handler;
    authToken = await issueTestToken(testDb);
  });

  tearDown(() async {
    await testDb.close();
  });

  Future<int> send(String method, String path, Object body) async {
    final response = await handler(
      testRequest(
        method,
        path,
        body: jsonEncode(body),
        headers: {'content-type': 'application/fhir+json'},
        authToken: authToken,
      ),
    );
    await response.read().drain<void>();
    return response.statusCode;
  }

  Map<String, Object> patient(String birthDate) => {
        'resourceType': 'Patient',
        'id': 'dates-1',
        'birthDate': birthDate,
      };

  test('a Patient with an impossible birthDate is refused', () async {
    final notRefused = <String>[];
    for (final birthDate in [
      '2025-13-45',
      '2025-02-30',
      '2025-06-31',
      '2025-1-01',
      '2025-03-07junk',
    ]) {
      for (final (method, path) in [
        ('POST', '/Patient'),
        ('PUT', '/Patient/dates-1'),
      ]) {
        final status = await send(method, path, patient(birthDate));
        if (status != 400) notRefused.add('$method $birthDate: $status');
      }
    }
    expect(notRefused, isEmpty, reason: notRefused.join('\n'));
  });

  Map<String, Object> observation(String effective) => {
        'resourceType': 'Observation',
        'status': 'final',
        'code': {'text': 'weight'},
        'effectiveDateTime': effective,
      };

  test('a dateTime whose offset is cut short is refused', () async {
    expect(
      await send(
        'POST',
        '/Observation',
        observation('2025-03-07T10:30:00+05'),
      ),
      400,
    );
    // The same request with a whole offset is stored, so the 400 is the date.
    expect(
      await send(
        'POST',
        '/Observation',
        observation('2025-03-07T10:30:00+05:00'),
      ),
      201,
    );
  });

  Map<String, Object> forecast(String expirationDate) => {
        'resourceType': 'Parameters',
        'parameter': [
          {'name': 'assessmentDate', 'valueDate': '2026-01-01'},
          {
            'name': 'patient',
            'resource': {
              'resourceType': 'Patient',
              'id': 'p1',
              'birthDate': '2024-01-01',
            },
          },
          {
            'name': 'immunization',
            'resource': {
              'resourceType': 'Immunization',
              'id': 'i1',
              'status': 'completed',
              'vaccineCode': {
                'coding': [
                  {'system': 'http://hl7.org/fhir/sid/cvx', 'code': '03'},
                ],
              },
              'patient': {'reference': 'Patient/p1'},
              'occurrenceDateTime': '2025-02-01',
              'expirationDate': expirationDate,
            },
          },
        ],
      };

  test('a forecast refuses an impossible date on a dose', () async {
    expect(
      await send('POST', r'/$immds-forecast', forecast('2025-13-45')),
      400,
    );
    // The same request with a real date is answered, so the 400 is the date.
    expect(
      await send('POST', r'/$immds-forecast', forecast('2025-12-31')),
      200,
    );
  });

  test('control: real dates are stored', () async {
    for (final birthDate in ['2024-02-29', '2025-03']) {
      for (final (method, path) in [
        ('POST', '/Patient'),
        ('PUT', '/Patient/dates-1'),
      ]) {
        final status = await send(method, path, patient(birthDate));
        expect(status, anyOf(200, 201), reason: '$method $birthDate');
      }
    }
  });
}
