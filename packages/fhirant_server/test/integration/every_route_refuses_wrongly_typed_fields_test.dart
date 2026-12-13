@Timeout(Duration(minutes: 5))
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
      {'resourceType': 'Patient', 'id': 'nope'},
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
      },
      {
        'resourceType': 'ConceptMap',
        'id': 'nope',
        'url': 'http://example.org/cm',
        'status': 'active',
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
      for (final m
          in RegExp(r"\b(?:body|decoded|params|json)\['([a-z_A-Z]+)'\]")
              .allMatches(f.readAsStringSync())) {
        fields.add(m.group(1)!);
      }
    }
    // Control: the field list holds names known to be read.
    expect(fields, containsAll(['grant_type', 'refresh_token', 'username']));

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
      ('application/json', '[1,2]'),
      ('application/json', '"text"'),
      // Not JSON, so the OAuth handlers read it as a form; each escape is
      // either incomplete or decodes to bytes that are not UTF-8.
      ('application/x-www-form-urlencoded', 'token=%E9&grant_type=%'),
      ('application/x-www-form-urlencoded', 'refresh_token=%ZZ'),
    ];
    final serverFault = <String>[];
    final unauthorized = <String>[];
    final limited = <String>[];
    final notFound = <String>[];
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
          .replaceAll('<userId>', '99')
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
        final row = '$verb ${route.path} $contentType '
            '${body.length > 40 ? '${body.substring(0, 40)}…' : body}';
        if (response.statusCode >= 500) {
          serverFault.add('$row -> ${response.statusCode}');
        }
        if (response.statusCode == 401) unauthorized.add(row);
        if (response.statusCode == 429) limited.add(row);
        if (response.statusCode == 404) notFound.add(row);
      }
    }
    expect(serverFault, isEmpty, reason: serverFault.join('\n'));
    expect(unauthorized, isEmpty, reason: unauthorized.join('\n'));
    // Control: a 429 row measured the rate limit, not the route.
    expect(limited, isEmpty, reason: limited.join('\n'));
    // Control: the instance operations found their resource, so their rows
    // reached the body.
    expect(
      notFound.where((r) => r.contains(r'$meta') || r.contains(r'/<id>/$')),
      isEmpty,
    );
    expect(tried, greaterThan(300));
  });
}
