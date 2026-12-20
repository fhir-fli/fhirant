import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A Bundle entry refused carries the issue code the REST route answers
/// for the same refusal. R4B operationoutcome-definitions.html (read
/// 2026-12-19), issue.code: "The system that creates an OperationOutcome
/// SHALL choose the most applicable code from the IssueType value set".
/// Every entry refusal was `exception`, "An unexpected internal error has
/// occurred" (codesystem-issue-type.html); a phone's sync kept that code
/// for a change the main server refused (2026-12-19). The review of the
/// first fix found a stale If-Match answered `processing` in a Bundle and
/// `conflict` over REST.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String admin;

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    admin = await issueTestToken(db, username: 'admin', role: 'admin');
    for (final id in ['o1', 'o2']) {
      await db.saveResource(
        fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': id,
          'status': 'final',
          'code': {'text': 'same'},
        }),
      );
    }
    // Version 2 of o1: an If-Match on version 1 is stale.
    await db.saveResource(
      fhir.Observation.fromJson({
        'resourceType': 'Observation',
        'id': 'o1',
        'status': 'amended',
        'code': {'text': 'same'},
      }),
    );
  });
  tearDown(() => db.close());

  Map<String, dynamic> observation(String id) => {
        'resourceType': 'Observation',
        'id': id,
        'status': 'final',
        'code': {'text': 'same'},
      };

  const badPatient = {
    'resourceType': 'Patient',
    'id': 'p1',
    'gender': 'not-a-gender',
  };

  /// The status and first issue code REST answers for [method] [path].
  Future<(int, String?)> rest(
    String method,
    String path, {
    Object? body,
    Map<String, String> headers = const {},
    String? token,
  }) async {
    final r = await handler(
      testRequest(
        method,
        path,
        authToken: token ?? admin,
        headers: {'content-type': 'application/fhir+json', ...headers},
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final outcome = jsonDecode(await r.readAsString()) as Map;
    return (
      r.statusCode,
      ((outcome['issue'] as List?)?.first as Map?)?['code'] as String?
    );
  }

  /// The status and first issue code of the one entry of a [type] Bundle.
  Future<(int, String?)> entry(
    String type,
    Map<String, dynamic> e, {
    String? token,
  }) async {
    final r = await handler(
      testRequest(
        'POST',
        '/',
        authToken: token ?? admin,
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': type,
          'entry': [e],
        }),
      ),
    );
    final body = jsonDecode(await r.readAsString()) as Map<String, dynamic>;
    if (type == 'transaction') {
      // Refused whole: the Bundle's answer is the entry's.
      final issue = (body['issue'] as List).first as Map;
      return (r.statusCode, issue['code'] as String?);
    }
    final response = ((body['entry'] as List).single as Map)['response'] as Map;
    final issue = ((response['outcome'] as Map)['issue'] as List).first as Map;
    return (
      int.parse('${response['status']}'.split(' ').first),
      issue['code'] as String?,
    );
  }

  final cases = <String,
      ({
    Future<(int, String?)> Function() rest,
    Map<String, dynamic> entry,
    int status,
    String code,
  })>{
    'a stale If-Match': (
      rest: () => rest(
            'PUT',
            '/Observation/o1',
            body: observation('o1'),
            headers: {'if-match': 'W/"1"'},
          ),
      entry: {
        'resource': observation('o1'),
        'request': {
          'method': 'PUT',
          'url': 'Observation/o1',
          'ifMatch': 'W/"1"',
        },
      },
      status: 412,
      code: 'conflict',
    ),
    'a conditional create matching two': (
      rest: () => rest(
            'POST',
            '/Observation',
            body: observation('new'),
            headers: {'if-none-exist': 'code:text=same'},
          ),
      entry: {
        'resource': observation('new'),
        'request': {
          'method': 'POST',
          'url': 'Observation',
          'ifNoneExist': 'code:text=same',
        },
      },
      status: 412,
      code: 'multiple-matches',
    ),
    'a search with an invalid value': (
      rest: () => rest('GET', '/Observation?date=notadate'),
      entry: {
        'request': {'method': 'GET', 'url': 'Observation?date=notadate'},
      },
      status: 400,
      code: 'invalid',
    ),
    'a code outside the required value set': (
      rest: () => rest('PUT', '/Patient/p1', body: badPatient),
      entry: {
        'resource': badPatient,
        'request': {'method': 'PUT', 'url': 'Patient/p1'},
      },
      status: 400,
      code: 'code-invalid',
    ),
  };

  for (final MapEntry(key: what, value: c) in cases.entries) {
    group(what, () {
      test('REST answers ${c.status} ${c.code}', () async {
        expect(await c.rest(), (c.status, c.code));
      });
      for (final type in ['batch', 'transaction']) {
        // A GET in a transaction is not a write; batch alone for a search.
        if (type == 'transaction' && c.entry['resource'] == null) continue;
        test('a $type entry answers the same', () async {
          expect(await entry(type, c.entry), (c.status, c.code));
        });
      }
    });
  }

  // R4B operationoutcome-definitions.html (read 2026-12-19),
  // issue.expression: "A simple subset of FHIRPath ... that identifies one
  // of the elements in the resource that caused this issue to be raised".
  // A sync reads it to leave out the one version it cannot store
  // (sync/upper_side.dart, fhirant#194).
  test('a refused transaction names the entry that failed', () async {
    final r = await handler(
      testRequest(
        'POST',
        '/',
        authToken: admin,
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': [
            {
              'resource': observation('o3'),
              'request': {'method': 'PUT', 'url': 'Observation/o3'},
            },
            {
              'resource': badPatient,
              'request': {'method': 'PUT', 'url': 'Patient/p1'},
            },
          ],
        }),
      ),
    );
    expect(r.statusCode, 400);
    final issue = ((jsonDecode(await r.readAsString()) as Map)['issue'] as List)
        .first as Map;
    expect(issue['expression'], ['Bundle.entry[1]']);
  });

  test('an entry its token may not write is forbidden', () async {
    final reader = await issueTestToken(
      db,
      username: 'reader',
      scopes: ['user/*.rs'],
    );
    final e = {
      'resource': observation('o3'),
      'request': {'method': 'PUT', 'url': 'Observation/o3'},
    };
    expect(await entry('batch', e, token: reader), (403, 'forbidden'));
    expect(await entry('transaction', e, token: reader), (403, 'forbidden'));
  });
}
