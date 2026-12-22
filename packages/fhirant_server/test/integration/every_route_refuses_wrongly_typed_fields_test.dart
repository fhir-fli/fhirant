@Timeout(Duration(minutes: 15))
library;

import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A body field of the wrong JSON type, or a form body whose percent
/// escapes are broken, is the client's mistake: 4xx, never 5xx.
///
/// Found by the server fuzz target (test/fuzz/server_request_fuzz.dart,
/// 2026-12-12): `POST /auth/logout` with a body that was neither JSON nor
/// a well-formed form was answered 500. The handlers read fields with
/// `body['x'] as String?`, which throws on a number, and fall back to
/// `Uri.splitQueryString`, which throws on an escape that is not UTF-8.
///
/// The field names are read from the handlers (every `body['…']` and
/// `decoded['…']` in lib/src), and the routes from the registrations, as in
/// every_route_is_guarded_test.dart, so a field or route added later is
/// covered. Every POST, PUT and PATCH route is sent each body.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String adminToken;

  setUp(() async {
    // Every row must reach its handler: at the default 600 requests a
    // minute, 793 of 1,265 rows were answered 429 and $cql, the forecasts,
    // $transform and $expand were never tested (review of PR #173).
    final server = await createTestServer(
      maxRequests: 1 << 30,
      authMaxRequests: 1 << 30,
    );
    db = server.db;
    handler = server.handler;
    adminToken = await issueTestToken(
      db,
      username: 'typed-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    // Instance routes are sent to id `nope`; these make them exist, so an
    // instance operation ($meta-add, $validate-code on a CodeSystem) reads
    // the body instead of answering 404 first.
    for (final json in <Map<String, dynamic>>[
      // A birthDate, so a forecast for it reads its body (review of PR #173).
      {'resourceType': 'Patient', 'id': 'nope', 'birthDate': '2024-01-01'},
      {
        'resourceType': 'CodeSystem',
        'id': 'nope',
        'url': 'http://example.org/cs',
        'status': 'active',
        'content': 'complete',
        'concept': [
          {'code': 'a'},
        ],
      },
      {
        'resourceType': 'ValueSet',
        'id': 'nope',
        'url': 'http://example.org/vs',
        'status': 'active',
        'compose': {
          'include': [
            {'system': 'http://example.org/cs'},
          ],
        },
      },
      {
        'resourceType': 'Library',
        'id': 'nope',
        'status': 'active',
        'type': {
          'coding': [
            {
              'system': 'http://terminology.hl7.org/CodeSystem/library-type',
              'code': 'logic-library',
            },
          ],
        },
        // CQL to evaluate, so Library/nope/$evaluate reads its body (with
        // no content it answered 422 first, review of PR #173).
        'content': [
          {
            'contentType': 'text/cql',
            'data': base64Encode(
              utf8.encode("library Nope version '1'\ndefine A: 1"),
            ),
          },
        ],
      },
      {
        'resourceType': 'ConceptMap',
        'id': 'nope',
        'url': 'http://example.org/cm',
        'status': 'active',
      },
      // The live-update operations read no body; a Subscription makes
      // theirs an answer about it, not a 404.
      {
        'resourceType': 'Subscription',
        'id': 'nope',
        'status': 'off',
        'reason': 'x',
        'criteria': 'Patient',
        'channel': {'type': 'rest-hook', 'endpoint': 'https://example.org'},
      },
    ]) {
      await db.saveResource(fhir.Resource.fromJson(json));
    }
  });

  tearDown(() => db.close());

  test('every route answers wrongly typed fields and broken forms with 4xx',
      () async {
    final source = File('lib/src/fhirant_server.dart').readAsStringSync();
    final routes = RegExp(
      r"\.\.(get|post|put|delete|patch|all|head|mount|add)\(\s*r?'([^']+)'",
      dotAll: true,
    ).allMatches(source).map(
          (m) => (verb: m.group(1)!.toUpperCase(), path: m.group(2)!),
        );
    final fields = <String>{};
    for (final f in Directory('lib/src').listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final text = f.readAsStringSync();
      for (final m in RegExp(
        r"\b\w*(?:body|Body|decoded|Decoded|params|Params|json|Json)\['([a-z_A-Z]+)'\]",
      ).allMatches(text)) {
        fields.add(m.group(1)!);
      }
      // Fields read through ClientFields (`f.string('elm')`): the pattern
      // above finds only 11 of their 30 names (counted by the review of
      // PR #173, 2026-12-13), so they are collected here.
      for (final m in RegExp(
        r"\.(?:string|integer|object)\(\s*'([a-z_A-Z]+)'",
      ).allMatches(text)) {
        fields.add(m.group(1)!);
      }
    }
    // Control: the field list holds names known to be read, each way.
    expect(
      fields,
      containsAll([
        'grant_type',
        'refresh_token',
        'username',
        'elm',
        'library',
        'bootstrap_token',
        'assessmentDate',
        'codeA',
        'map',
      ]),
    );

    final bodies = <(String, String)>[
      for (final value in <Object>[5, true, <Object>[], <String, Object>{}])
        ('application/json', jsonEncode({for (final f in fields) f: value})),
      // A Parameters resource whose every parameter carries a value of a
      // type the operation does not give it (parametersToMap hands the
      // handler whichever value[x] is present).
      for (final value in <String, Object>{
        'valueInteger': 5,
        'valueBoolean': true,
        'valueCoding': {'code': 5, 'system': true},
      }.entries)
        (
          'application/fhir+json',
          jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              for (final f in fields) {'name': f, value.key: value.value},
            ],
          }),
        ),
      // Wrong shapes inside a Parameters resource, which handlers walk as
      // JSON (review of PR #173: $cql and the forecasts answered these 500).
      for (final parameter in <Object>[
        5,
        [5],
        [
          {'name': 5},
        ],
        [
          {'name': 'patientId', 'valueString': 5},
        ],
        [
          {'name': 'patient', 'resource': 5},
        ],
        [
          {
            'name': 'p',
            'part': [
              {'name': 'q', 'valueBoolean': 'yes'},
            ],
          },
        ],
      ]) ...[
        (
          'application/fhir+json',
          jsonEncode({'resourceType': 'Parameters', 'parameter': parameter}),
        ),
        // $cql's `parameters` field holds a Parameters resource of its own.
        (
          'application/json',
          jsonEncode({
            'cql': 'define X: 1',
            'parameters': {
              'resourceType': 'Parameters',
              'parameter': parameter,
            },
          }),
        ),
      ],
      // One field wrong at a time, every other one a plain string: a
      // handler that refuses its first wrong field never reads the rest,
      // so a body with every field wrong tests only the first one read
      // (review of PR #173: `role` on /auth/register sat behind
      // `username`). The wrong field comes first, so the row names it.
      for (final f in fields) ...[
        (
          'application/json',
          jsonEncode({
            f: 5,
            for (final g in fields)
              if (g != f) g: 'abcdefgh',
          }),
        ),
        (
          'application/fhir+json',
          jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              {'name': f, 'valueInteger': 5},
              for (final g in fields)
                if (g != f) {'name': g, 'valueString': 'abcdefgh'},
            ],
          }),
        ),
      ],
      ('application/json', '[1,2]'),
      ('application/json', '"text"'),
      // Not JSON, so the OAuth handlers read it as a form; each escape is
      // either incomplete or decodes to bytes that are not UTF-8.
      ('application/x-www-form-urlencoded', 'token=%E9&grant_type=%'),
      ('application/x-www-form-urlencoded', 'refresh_token=%ZZ'),
    ];
    // A real account to aim the admin user routes at (they answered 404
    // for user 99, review of PR #173), not the admin the rows sign in as.
    final targetUser = await createTargetUser(db);
    final serverFault = <String>[];
    final unauthorized = <String>[];
    final limited = <String>[];
    final statuses = <String, Set<int>>{};
    var tried = 0;
    for (final route in routes) {
      final verb = route.verb == 'ALL' ? 'POST' : route.verb;
      if (verb != 'POST' && verb != 'PUT' && verb != 'PATCH') continue;
      final url = route.path
          .replaceAll('<resourceType>', 'Patient')
          .replaceAll('<compartmentType>', 'Patient')
          .replaceAll('<compartmentId>', 'nope')
          .replaceAll('<groupId>', 'nope')
          .replaceAll('<jobId>', 'nope')
          .replaceAll('<fileName>', 'nope.ndjson')
          .replaceAll('<userId>', '$targetUser')
          .replaceAll('<vid>', '999')
          .replaceAll('<clientId>', 'nope')
          .replaceAll('<id>', 'nope');
      for (final (contentType, body) in bodies) {
        tried++;
        // Logout would revoke the token every later row needs.
        final token = route.path == '/auth/logout'
            ? await issueTestToken(
                db,
                username: 'out-$tried',
                scopes: ['user/*.rs'],
              )
            : adminToken;
        final response = await handler(
          Request(
            verb,
            Uri.parse('http://localhost:8080$url'),
            headers: {
              'x-forwarded-for': '127.0.0.1',
              'authorization': 'Bearer $token',
              'content-type': contentType,
            },
            body: Stream<List<int>>.value(utf8.encode(body)),
          ),
        );
        // Read to the end: an unread $backup body kept its encrypted copy
        // of the store in the temporary folder, 180 copies, 4.4 GB, a run
        // (review of PR #173, 2026-12-13).
        await response.read().drain<void>();
        final row = '$verb ${route.path} $contentType '
            '${body.length > 40 ? '${body.substring(0, 40)}…' : body}';
        if (response.statusCode >= 500) {
          serverFault.add('$row -> ${response.statusCode}');
        }
        // /auth/login answers 401 to a wrong password by design, and the
        // one-wrong-field rows send username and password "abcdefgh".
        if (response.statusCode == 401 && route.path != '/auth/login') {
          unauthorized.add(row);
        }
        if (response.statusCode == 429) limited.add(row);
        (statuses['$verb ${route.path}'] ??= <int>{}).add(response.statusCode);
      }
    }
    expect(serverFault, isEmpty, reason: serverFault.join('\n'));
    expect(unauthorized, isEmpty, reason: unauthorized.join('\n'));
    // Control: a 429 row measured the rate limit, not the route.
    expect(limited, isEmpty, reason: limited.join('\n'));
    // Control: every instance route found its resource (seeded above) on
    // some row, so its rows reached the body. A 404 on some rows is an
    // operation's own answer ($lookup of a code the CodeSystem lacks); a
    // route answering only 404 never read a body.
    final onlyNotFound = [
      for (final MapEntry(:key, :value) in statuses.entries)
        if ((key.contains(r'$meta') ||
                key.contains(r'/<id>/$') ||
                key.contains('/<userId>/')) &&
            value.length == 1 &&
            value.single == 404)
          key,
    ];
    expect(onlyNotFound, isEmpty);
    expect(tried, greaterThan(5000));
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
