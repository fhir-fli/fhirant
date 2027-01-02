@Timeout(Duration(minutes: 15))
library;

import 'dart:convert';
import 'dart:io';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'wrongly_typed_fields.dart';

/// What the parts of this test (wrongly_typed_fields.dart, one file to a
/// part) cannot reach, and that every part has its file.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String adminToken;

  setUp(() async {
    (:db, :handler, :adminToken) = await typedFieldsServer();
  });

  tearDown(() => db.close());

  test('every part of the routes has its file, which runs that part', () {
    final name = RegExp(r'every_route_refuses_wrongly_typed_fields_(\d+)_test');
    final runs = [
      for (final f in Directory('test/integration').listSync())
        if (name.firstMatch(f.path) case final m?)
          if ((f as File)
              .readAsStringSync()
              .contains('typedFieldsPart(${m.group(1)})'))
            int.parse(m.group(1)!),
    ]..sort();
    expect(runs, [for (var i = 1; i <= typedFieldParts; i++) i]);
  });

  // Review of PR #173 found these behind other refusals, where the
  // every-route rows cannot reach them: each was a 500.
  test('well-typed fields with content the server cannot read are 4xx',
      () async {
    Future<int> post(String path, Object body) async {
      final r = await handler(
        Request(
          'POST',
          Uri.parse('http://localhost:8080$path'),
          headers: {
            'x-forwarded-for': '127.0.0.1',
            'authorization': 'Bearer $adminToken',
            'content-type': 'application/json',
          },
          body: Stream<List<int>>.value(utf8.encode(jsonEncode(body))),
        ),
      );
      return r.statusCode;
    }

    Map<String, dynamic> parameters(String name, String key, Object value) => {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': name, key: value},
          ],
        };

    Map<String, dynamic> forecast({
      Map<String, Object> assessmentDate = const {'valueDate': '2026-01-01'},
      String birthDate = '2025-01-01',
      String? occurrence,
    }) =>
        {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'assessmentDate', ...assessmentDate},
            {
              'name': 'patient',
              'resource': {
                'resourceType': 'Patient',
                'id': 'p1',
                'birthDate': birthDate,
              },
            },
            if (occurrence != null)
              {
                'name': 'immunization',
                'resource': {
                  'resourceType': 'Immunization',
                  'id': 'i1',
                  'status': 'completed',
                  'vaccineCode': {
                    'coding': [
                      {'system': 'http://hl7.org/fhir/sid/cvx', 'code': '08'},
                    ],
                  },
                  'patient': {'reference': 'Patient/p1'},
                  'occurrenceDateTime': occurrence,
                },
              },
          ],
        };

    final cases = <String, (String, Object)>{
      'elm not JSON': (
        r'/Library/$evaluate',
        parameters('elm', 'valueString', 'not json'),
      ),
      'elm a JSON array': (
        r'/Library/$evaluate',
        parameters('elm', 'valueString', '[1]'),
      ),
      'inline library status a number': (
        r'/Library/$evaluate',
        parameters('library', 'resource', {
          'resourceType': 'Library',
          'status': 5,
        }),
      ),
      'elm library a number': (
        r'/Library/$evaluate',
        parameters('elm', 'valueString', '{"library": 5}'),
      ),
      'forecast date not a date': (
        r'/$immds-forecast',
        {'patientId': 'nope', 'assessmentDate': 'abcdefgh'},
      ),
      'forecast date empty': (
        r'/$immds-forecast',
        {'patientId': 'nope', 'assessmentDate': ''},
      ),
      'forecast date month 13': (
        r'/$immds-forecast',
        {'patientId': 'nope', 'assessmentDate': '2025-13-45'},
      ),
      'forecast date not a day': (
        r'/$immds-forecast-who',
        {'patientId': 'nope', 'assessmentDate': '2025-02-30'},
      ),
      // With a Patient, so the refusal is the date's and not the missing
      // patient's (review of PR #173: without one this case passed with
      // the fix taken out).
      'forecast Parameters date month 13': (
        r'/$immds-forecast',
        forecast(assessmentDate: {'valueDate': '2025-13-45'}),
      ),
      'forecast Parameters date as a string': (
        r'/$immds-forecast',
        forecast(assessmentDate: {'valueString': '2025-06-01'}),
      ),
      'forecast Parameters date as a dateTime': (
        r'/$immds-forecast',
        forecast(assessmentDate: {'valueDateTime': '2020-01-01'}),
      ),
      'forecast inline birthDate month 13': (
        r'/$immds-forecast',
        forecast(birthDate: '2025-13-45'),
      ),
      'forecast inline birthDate not a day': (
        r'/$immds-forecast',
        forecast(birthDate: '2025-02-30'),
      ),
      'forecast dose date month 13': (
        r'/$immds-forecast',
        forecast(occurrence: '2025-13-45'),
      ),
      'elm an empty object': (
        r'/$cql',
        {'elm': '{}'},
      ),
      'elm library without identifier': (
        r'/Library/$evaluate',
        parameters('elm', 'valueString', '{"library": {}}'),
      ),
      'register role a number': (
        '/auth/register',
        {'username': 'abcdef', 'role': 5},
      ),
    };
    // Every case is sent and the misses listed together, so a failure
    // names each case that is not refused, not just the first.
    final notRefused = <String>[];
    for (final MapEntry(key: name, value: (path, body)) in cases.entries) {
      final status = await post(path, body);
      if (status < 400 || status > 499) notRefused.add('$name: $status');
    }
    expect(notRefused, isEmpty);
  });

  test('ELM as the translator writes it, and a valid forecast date, work',
      () async {
    Future<Response> post(String path, Object body) async => handler(
          Request(
            'POST',
            Uri.parse('http://localhost:8080$path'),
            headers: {
              'x-forwarded-for': '127.0.0.1',
              'authorization': 'Bearer $adminToken',
              'content-type': 'application/json',
            },
            body: Stream<List<int>>.value(utf8.encode(jsonEncode(body))),
          ),
        );
    // cql's test/test/exercises/Simple.json, reference translator 3.18.0:
    // `define TwoPlusTwo: 2 + 2`, wrapped as {"library": {...}}.
    final elm = File('test/fixtures/simple_elm.json').readAsStringSync();
    final bare = jsonEncode((jsonDecode(elm) as Map)['library']);
    for (final text in [elm, bare]) {
      final r = await post(r'/Library/$evaluate', {
        'resourceType': 'Parameters',
        'parameter': [
          {'name': 'elm', 'valueString': text},
        ],
      });
      final out = await r.readAsString();
      expect(r.statusCode, 200, reason: out);
      expect(out, contains('TwoPlusTwo'));
      expect(
        out,
        contains('{"name":"TwoPlusTwo","valueInteger":4}'),
      );
    }
    final forecast = await post(
      r'/$immds-forecast',
      {'patientId': 'nope', 'assessmentDate': '2025-06-01'},
    );
    expect(forecast.statusCode, 200, reason: await forecast.readAsString());
  });
}
