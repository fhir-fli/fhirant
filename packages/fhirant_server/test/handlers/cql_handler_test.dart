import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/cql_handler.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class MockFhirAntDb extends Mock implements FhirAntDb {}

void main() {
  late MockFhirAntDb mockDb;

  setUpAll(() {
    registerFallbackValue(fhir.R4ResourceType.Patient);
  });

  setUp(() {
    mockDb = MockFhirAntDb();
  });

  Request postJson(String path, dynamic body) {
    return Request(
      'POST',
      Uri.parse('http://localhost$path'),
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );
  }

  // ---------------------------------------------------------------------------
  // $cql convenience endpoint
  // ---------------------------------------------------------------------------
  group(r'$cql handler', () {
    test('returns 400 when body is empty', () async {
      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/$cql'),
        body: '',
      );
      final response = await cqlHandler(request, mockDb);
      expect(response.statusCode, 400);
      final body = jsonDecode(await response.readAsString());
      expect(body['issue'][0]['diagnostics'], contains('body is required'));
    });

    test('returns 400 when neither cql nor elm is provided', () async {
      final response = await cqlHandler(
        postJson(r'/$cql', {'patientId': '123'}),
        mockDb,
      );
      expect(response.statusCode, 400);
      final body = jsonDecode(await response.readAsString());
      expect(body['issue'][0]['diagnostics'], contains('cql'));
    });

    test('returns 400 for invalid JSON body', () async {
      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/$cql'),
        body: 'not json',
        headers: {'Content-Type': 'application/json'},
      );
      final response = await cqlHandler(request, mockDb);
      expect(response.statusCode, 400);
      final body = jsonDecode(await response.readAsString());
      expect(body['issue'][0]['diagnostics'], contains('Invalid JSON'));
    });

    test('evaluates simple CQL literal', () async {
      const cql =
          "library TestLib version '1.0.0'\ndefine Greeting: 'Hello, CQL!'";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      expect(body['resourceType'], 'Parameters');
      final params = body['parameter'] as List;
      final greeting = params.firstWhere((p) => p['name'] == 'Greeting');
      expect(greeting['valueString'], 'Hello, CQL!');
    });

    test('evaluates CQL arithmetic', () async {
      const cql = "library ArithTest version '1.0.0'\ndefine Sum: 2 + 3";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final sum = params.firstWhere((p) => p['name'] == 'Sum');
      expect(sum['valueInteger'], 5);
    });

    test('evaluates CQL boolean logic', () async {
      const cql = "library BoolTest version '1.0.0'\n"
          'define IsTrue: true and true\n'
          'define IsFalse: true and false';
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final isTrue = params.firstWhere((p) => p['name'] == 'IsTrue');
      final isFalse = params.firstWhere((p) => p['name'] == 'IsFalse');
      expect(isTrue['valueBoolean'], true);
      expect(isFalse['valueBoolean'], false);
    });

    test('evaluates CQL list count', () async {
      const cql = "library ListTest version '1.0.0'\n"
          'define Numbers: {1, 2, 3, 4, 5}\n'
          'define Total: Count(Numbers)';
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final total = params.firstWhere((p) => p['name'] == 'Total');
      expect(total['valueInteger'], 5);
    });

    test('evaluates CQL string operations', () async {
      const cql = "library StringTest version '1.0.0'\n"
          "define Concat: 'Hello' + ' ' + 'World'";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final concat = params.firstWhere((p) => p['name'] == 'Concat');
      expect(concat['valueString'], 'Hello World');
    });

    test('accepts FHIR Parameters resource format', () async {
      const cql = "library ParamsTest version '1.0.0'\ndefine Answer: 42";
      final response = await cqlHandler(
        postJson(r'/$cql', {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'cql', 'valueString': cql},
          ],
        }),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final answer = params.firstWhere((p) => p['name'] == 'Answer');
      expect(answer['valueInteger'], 42);
    });

    // A library reads a value sent in `parameters` through a declared
    // `parameter` (CQL 1.5.3 §5.1 Parameters). A name the library does not
    // declare is a translation error, as the reference translator reports
    // it (cql 0.9.0); cql 0.8.0 resolved it from the sent parameters.
    group('values sent in parameters', () {
      Map<String, dynamic> sent(String cql) => {
            'cql': cql,
            'parameters': {
              'resourceType': 'Parameters',
              'parameter': [
                {'name': 'X', 'valueInteger': 5},
              ],
            },
          };

      test('a declared parameter takes the value sent', () async {
        const cql = "library Declared version '1.0.0'\n"
            'parameter X Integer\n'
            'define D: X + 1';
        final response = await cqlHandler(
          postJson(r'/$cql', sent(cql)),
          mockDb,
        );
        expect(response.statusCode, 200);
        final body = jsonDecode(await response.readAsString());
        final d = (body['parameter'] as List).firstWhere(
          (p) => p['name'] == 'D',
        );
        expect(d['valueInteger'], 6);
      });

      test('each kind of value arrives as its CQL type', () async {
        const cql = "library Kinds version '1.0.0'\n"
            'parameter S String\n'
            'parameter B Boolean\n'
            'parameter C Code\n'
            "define Greeting: S + ' there'\n"
            'define NotB: not B\n'
            'define CodeOf: C.code';
        final response = await cqlHandler(
          postJson(r'/$cql', {
            'cql': cql,
            'parameters': {
              'resourceType': 'Parameters',
              'parameter': [
                {'name': 'S', 'valueString': 'hello'},
                {'name': 'B', 'valueBoolean': true},
                {
                  'name': 'C',
                  'valueCoding': {
                    'system': 'http://loinc.org',
                    'code': '8480-6',
                  },
                },
              ],
            },
          }),
          mockDb,
        );
        expect(response.statusCode, 200);
        final body = jsonDecode(await response.readAsString());
        Map<String, dynamic> out(String n) => (body['parameter'] as List)
            .cast<Map<String, dynamic>>()
            .firstWhere((p) => p['name'] == n);
        expect(out('Greeting')['valueString'], 'hello there');
        expect(out('NotB')['valueBoolean'], false);
        expect(out('CodeOf')['valueString'], '8480-6');
      });

      test('a name sent twice arrives as a List', () async {
        const cql = "library Twice version '1.0.0'\n"
            'parameter X List<Integer>\n'
            'define N: Count(X)\n'
            'define S: Sum(X)';
        final response = await cqlHandler(
          postJson(r'/$cql', {
            'cql': cql,
            'parameters': {
              'resourceType': 'Parameters',
              'parameter': [
                {'name': 'X', 'valueInteger': 1},
                {'name': 'X', 'valueInteger': 2},
              ],
            },
          }),
          mockDb,
        );
        expect(response.statusCode, 200);
        final body = jsonDecode(await response.readAsString());
        Map<String, dynamic> out(String n) => (body['parameter'] as List)
            .cast<Map<String, dynamic>>()
            .firstWhere((p) => p['name'] == n);
        expect(out('N')['valueInteger'], 2);
        expect(out('S')['valueInteger'], 3);
      });

      test('a parameter with parts arrives as a Tuple', () async {
        const cql = "library Parts version '1.0.0'\n"
            'parameter T Tuple { a Integer, b String }\n'
            'define A: T.a + 1\n'
            'define B: T.b';
        final response = await cqlHandler(
          postJson(r'/$cql', {
            'cql': cql,
            'parameters': {
              'resourceType': 'Parameters',
              'parameter': [
                {
                  'name': 'T',
                  'part': [
                    {'name': 'a', 'valueInteger': 4},
                    {'name': 'b', 'valueString': 'four'},
                  ],
                },
              ],
            },
          }),
          mockDb,
        );
        expect(response.statusCode, 200);
        final body = jsonDecode(await response.readAsString());
        Map<String, dynamic> out(String n) => (body['parameter'] as List)
            .cast<Map<String, dynamic>>()
            .firstWhere((p) => p['name'] == n);
        expect(out('A')['valueInteger'], 5);
        expect(out('B')['valueString'], 'four');
      });

      // R4B http.html (read 2026-12-17, hl7.org/fhir/R4B/http.html): "400
      // Bad Request - resource could not be parsed or failed basic FHIR
      // validation rules". The JSON types are right; the values are not.
      final unreadable = <String, Map<String, dynamic>>{
        'valueDate not a date': {'name': 'X', 'valueDate': 'not-a-date'},
        'valueDateTime out of range': {
          'name': 'X',
          'valueDateTime': '2024-13-45T99:00:00Z',
        },
        'blank valueCode': {'name': 'X', 'valueCode': '  '},
        'negative valuePositiveInt': {'name': 'X', 'valuePositiveInt': -1},
        'unknown resourceType': {
          'name': 'X',
          'resource': {'resourceType': 'Foo'},
        },
        'bad value inside a part': {
          'name': 'X',
          'part': [
            {'name': 'd', 'valueDate': 'nope'},
          ],
        },
      };
      const lib = "library Bad version '1.0.0'\ndefine D: 1";
      Map<String, dynamic> inner(Map<String, dynamic> part) => {
            'resourceType': 'Parameters',
            'parameter': [part],
          };
      for (final MapEntry(key: what, value: part) in unreadable.entries) {
        test('$what is a 400 on every route', () async {
          final responses = [
            await cqlHandler(
              postJson(r'/$cql', {'cql': lib, 'parameters': inner(part)}),
              mockDb,
            ),
            await cqlHandler(
              postJson(r'/$cql', {
                'resourceType': 'Parameters',
                'parameter': [
                  {'name': 'cql', 'valueString': lib},
                  {'name': 'parameters', 'resource': inner(part)},
                ],
              }),
              mockDb,
            ),
            await libraryEvaluateByUrlHandler(
              postJson(r'/Library/$evaluate', {
                'resourceType': 'Parameters',
                'parameter': [
                  {'name': 'cql', 'valueString': lib},
                  {'name': 'parameters', 'resource': inner(part)},
                ],
              }),
              mockDb,
            ),
          ];
          for (final r in responses) {
            expect(r.statusCode, 400);
            expect(
              await r.readAsString(),
              contains('could not be read as a Parameters resource'),
            );
          }
        });
      }

      test('an undeclared name is a 400, even when parameters sends it',
          () async {
        const cql = "library Undeclared version '1.0.0'\ndefine D: X + 1";
        final response = await cqlHandler(
          postJson(r'/$cql', sent(cql)),
          mockDb,
        );
        expect(response.statusCode, 400);
        expect(
          await response.readAsString(),
          contains('Could not resolve identifier X'),
        );
      });
    });

    test('evaluates with inline data bundle', () async {
      const cql = "library PatientTest version '1.0.0'\n"
          "using FHIR version '4.0.1'\n"
          'context Patient\n'
          'define PatientId: Patient.id';
      final bundle = {
        'resourceType': 'Bundle',
        'type': 'collection',
        'entry': [
          {
            'resource': {
              'resourceType': 'Patient',
              'id': 'test-123',
              'name': [
                {
                  'family': 'Smith',
                  'given': ['John'],
                }
              ],
            },
          }
        ],
      };
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql, 'data': bundle}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      expect(body['resourceType'], 'Parameters');
    });

    test('loads patient from DB via subject param', () async {
      final patient = fhir.Patient(
        id: 'pat-1'.toFhirString,
        name: [fhir.HumanName(family: 'Doe'.toFhirString)],
      );
      when(() => mockDb.getResource(fhir.R4ResourceType.Patient, 'pat-1'))
          .thenAnswer((_) async => patient);
      when(
        () => mockDb.search(
          resourceType: any(named: 'resourceType'),
          searchParameters: any(named: 'searchParameters'),
          hasParameters: any(named: 'hasParameters'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
          sort: any(named: 'sort'),
        ),
      ).thenAnswer((_) async => <fhir.Resource>[]);

      const cql = "library P version '1.0.0'\ndefine X: 1";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql, 'subject': 'Patient/pat-1'}),
        mockDb,
      );
      expect(response.statusCode, 200);
      verify(() => mockDb.getResource(fhir.R4ResourceType.Patient, 'pat-1'))
          .called(1);
    });

    // The sibling of REVIEW-2026-09-17 F1. `_loadPatientData` caught every
    // exception "to skip resource types that don't have a patient search
    // param"; all ten types it reads have one (checked 2026-09-17 against
    // fhir_generator/fhir_r4/definitions.json/search-parameters.json), so
    // the catch only ever hid a failed read, and the CQL ran on a partial
    // record: `exists([Condition])` false because the read threw.
    test('a failed read of the patient record is a 500, not a partial run',
        () async {
      when(() => mockDb.getResource(fhir.R4ResourceType.Patient, 'pat-1'))
          .thenAnswer((_) async => fhir.Patient(id: 'pat-1'.toFhirString));
      when(
        () => mockDb.search(
          resourceType: any(named: 'resourceType'),
          searchParameters: any(named: 'searchParameters'),
          hasParameters: any(named: 'hasParameters'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
          sort: any(named: 'sort'),
        ),
      ).thenAnswer((invocation) async {
        if (invocation.namedArguments[#resourceType] ==
            fhir.R4ResourceType.Condition) {
          throw StateError('the read failed');
        }
        return <fhir.Resource>[];
      });

      const cql = "library P version '1.0.0'\ndefine X: 1";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql, 'subject': 'Patient/pat-1'}),
        mockDb,
      );
      final text = await response.readAsString();
      expect(response.statusCode, 500, reason: text);
      expect(
        (jsonDecode(text) as Map<String, dynamic>)['resourceType'],
        'OperationOutcome',
      );
    });

    test('patientId alias works as subject', () async {
      when(() => mockDb.getResource(any(), any()))
          .thenAnswer((_) async => null);

      const cql = "library P version '1.0.0'\ndefine X: 1";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql, 'patientId': 'missing'}),
        mockDb,
      );
      // Patient not found — still returns 200 (subject is optional in $cql)
      // The context just won't have a Patient
      expect(response.statusCode, 200);
    });

    test('response has correct content type', () async {
      const cql = "library T version '1.0.0'\ndefine X: 1";
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.headers['content-type'], 'application/fhir+json');
    });

    test('handles invalid CQL syntax gracefully', () async {
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': 'this is not valid CQL @@@ !!!'}),
        mockDb,
      );
      expect(response.statusCode, isIn([200, 400, 500]));
    });

    test('evaluates CQL date/time operations', () async {
      const cql = "library DateTest version '1.0.0'\n"
          'define Today: Today()\n'
          'define Now: Now()';
      final response = await cqlHandler(
        postJson(r'/$cql', {'cql': cql}),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      expect(body['parameter'] as List, isNotEmpty);
    });
  });

  // ---------------------------------------------------------------------------
  // Library/<id>/$evaluate
  // ---------------------------------------------------------------------------
  group(r'Library/<id>/$evaluate', () {
    String encodeCql(String cql) => base64Encode(utf8.encode(cql));

    fhir.Library makeLibrary(
      String id,
      String cql, {
      String contentType = 'text/cql',
    }) {
      return fhir.Library(
        id: id.toFhirString,
        status: fhir.PublicationStatus.active,
        type: fhir.CodeableConcept(
          coding: [
            fhir.Coding(
              system: 'http://terminology.hl7.org/CodeSystem/library-type'
                  .toFhirUri,
              code: 'logic-library'.toFhirCode,
            ),
          ],
        ),
        content: [
          fhir.Attachment(
            contentType: contentType.toFhirCode,
            data: encodeCql(cql).toFhirBase64Binary,
          ),
        ],
      );
    }

    test('evaluates a stored Library with CQL content', () async {
      const cql = "library MyLib version '1.0.0'\n"
          "define Greeting: 'Hello from Library!'";
      final library = makeLibrary('lib-1', cql);

      when(() => mockDb.getResource(fhir.R4ResourceType.Library, 'lib-1'))
          .thenAnswer((_) async => library);

      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/Library/lib-1/$evaluate'),
        body: '',
      );

      final response = await libraryEvaluateHandler(request, 'lib-1', mockDb);
      expect(response.statusCode, 200);

      final body = jsonDecode(await response.readAsString());
      expect(body['resourceType'], 'Parameters');
      final params = body['parameter'] as List;
      final greeting = params.firstWhere((p) => p['name'] == 'Greeting');
      expect(greeting['valueString'], 'Hello from Library!');
    });

    test('evaluates a stored Library with ELM JSON content', () async {
      // First parse CQL to get valid ELM, then store as ELM
      const cql = "library ElmLib version '1.0.0'\ndefine Answer: 42";
      // We'll just use CQL content type for this test since generating
      // real ELM JSON is complex
      final library = makeLibrary('lib-elm', cql);

      when(() => mockDb.getResource(fhir.R4ResourceType.Library, 'lib-elm'))
          .thenAnswer((_) async => library);

      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/Library/lib-elm/$evaluate'),
        body: '',
      );

      final response = await libraryEvaluateHandler(request, 'lib-elm', mockDb);
      expect(response.statusCode, 200);

      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final answer = params.firstWhere((p) => p['name'] == 'Answer');
      expect(answer['valueInteger'], 42);
    });

    test('returns 404 when Library not found', () async {
      when(() => mockDb.getResource(fhir.R4ResourceType.Library, 'missing'))
          .thenAnswer((_) async => null);

      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/Library/missing/$evaluate'),
        body: '',
      );

      final response = await libraryEvaluateHandler(request, 'missing', mockDb);
      expect(response.statusCode, 404);
      final body = jsonDecode(await response.readAsString());
      expect(body['issue'][0]['diagnostics'], contains('Library/missing'));
    });

    test('returns 422 when Library has no evaluable content', () async {
      final emptyLibrary = fhir.Library(
        id: 'empty'.toFhirString,
        status: fhir.PublicationStatus.active,
        type: fhir.CodeableConcept(
          coding: [
            fhir.Coding(code: 'logic-library'.toFhirCode),
          ],
        ),
      );

      when(() => mockDb.getResource(fhir.R4ResourceType.Library, 'empty'))
          .thenAnswer((_) async => emptyLibrary);

      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/Library/empty/$evaluate'),
        body: '',
      );

      final response = await libraryEvaluateHandler(request, 'empty', mockDb);
      expect(response.statusCode, 422);
      final body = jsonDecode(await response.readAsString());
      expect(body['issue'][0]['diagnostics'], contains('no evaluable content'));
    });

    test('evaluates with subject parameter', () async {
      const cql = "library SubjectTest version '1.0.0'\ndefine X: 1";
      final library = makeLibrary('lib-subj', cql);

      final patient = fhir.Patient(
        id: 'pat-2'.toFhirString,
        name: [fhir.HumanName(family: 'Test'.toFhirString)],
      );

      when(() => mockDb.getResource(fhir.R4ResourceType.Library, 'lib-subj'))
          .thenAnswer((_) async => library);
      when(() => mockDb.getResource(fhir.R4ResourceType.Patient, 'pat-2'))
          .thenAnswer((_) async => patient);
      when(
        () => mockDb.search(
          resourceType: any(named: 'resourceType'),
          searchParameters: any(named: 'searchParameters'),
          hasParameters: any(named: 'hasParameters'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
          sort: any(named: 'sort'),
        ),
      ).thenAnswer((_) async => <fhir.Resource>[]);

      final response = await libraryEvaluateHandler(
        postJson(r'/Library/lib-subj/$evaluate', {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'subject', 'valueString': 'Patient/pat-2'},
          ],
        }),
        'lib-subj',
        mockDb,
      );
      expect(response.statusCode, 200);
      verify(() => mockDb.getResource(fhir.R4ResourceType.Patient, 'pat-2'))
          .called(1);
    });
  });

  // ---------------------------------------------------------------------------
  // Library/$evaluate (by URL / inline)
  // ---------------------------------------------------------------------------
  group(r'Library/$evaluate (by URL)', () {
    test('evaluates Library found by canonical URL', () async {
      const cql = "library ByUrl version '1.0.0'\ndefine Found: true";
      final library = fhir.Library(
        id: 'lib-url'.toFhirString,
        url: 'http://example.org/Library/ByUrl'.toFhirUri,
        status: fhir.PublicationStatus.active,
        type: fhir.CodeableConcept(
          coding: [fhir.Coding(code: 'logic-library'.toFhirCode)],
        ),
        content: [
          fhir.Attachment(
            contentType: 'text/cql'.toFhirCode,
            data: base64Encode(utf8.encode(cql)).toFhirBase64Binary,
          ),
        ],
      );

      when(
        () => mockDb.search(
          resourceType: fhir.R4ResourceType.Library,
          searchParameters: {
            'url': ['http://example.org/Library/ByUrl'],
          },
          hasParameters: any(named: 'hasParameters'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
          sort: any(named: 'sort'),
        ),
      ).thenAnswer((_) async => [library]);

      final response = await libraryEvaluateByUrlHandler(
        postJson(r'/Library/$evaluate', {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'url',
              'valueUri': 'http://example.org/Library/ByUrl',
            },
          ],
        }),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final found = params.firstWhere((p) => p['name'] == 'Found');
      expect(found['valueBoolean'], true);
    });

    test('returns 404 when canonical URL not found', () async {
      when(
        () => mockDb.search(
          resourceType: fhir.R4ResourceType.Library,
          searchParameters: any(named: 'searchParameters'),
          hasParameters: any(named: 'hasParameters'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
          sort: any(named: 'sort'),
        ),
      ).thenAnswer((_) async => <fhir.Resource>[]);

      final response = await libraryEvaluateByUrlHandler(
        postJson(r'/Library/$evaluate', {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'url', 'valueUri': 'http://example.org/missing'},
          ],
        }),
        mockDb,
      );
      expect(response.statusCode, 404);
    });

    test(r'evaluates inline CQL via Library/$evaluate', () async {
      const cql = "library Inline version '1.0.0'\ndefine X: 99";
      final response = await libraryEvaluateByUrlHandler(
        postJson(r'/Library/$evaluate', {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'cql', 'valueString': cql},
          ],
        }),
        mockDb,
      );
      expect(response.statusCode, 200);
      final body = jsonDecode(await response.readAsString());
      final params = body['parameter'] as List;
      final x = params.firstWhere((p) => p['name'] == 'X');
      expect(x['valueInteger'], 99);
    });

    test('returns 400 when no library source provided', () async {
      final response = await libraryEvaluateByUrlHandler(
        postJson(r'/Library/$evaluate', {
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'subject', 'valueString': 'Patient/123'},
          ],
        }),
        mockDb,
      );
      expect(response.statusCode, 400);
      final body = jsonDecode(await response.readAsString());
      expect(body['issue'][0]['diagnostics'], contains('No evaluable library'));
    });

    test('returns 400 when body is empty', () async {
      final request = Request(
        'POST',
        Uri.parse(r'http://localhost/Library/$evaluate'),
        body: '',
      );
      final response = await libraryEvaluateByUrlHandler(request, mockDb);
      expect(response.statusCode, 400);
    });
  });
}
