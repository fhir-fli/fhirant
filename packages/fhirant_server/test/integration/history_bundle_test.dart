import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// R4B http.html §3.1.0.11.4 (read 2026-11-19): "servers SHOULD accept a
/// history Bundle - this makes it possible to replicate data from one
/// server to another easily using a pub/sub model". A resource may occur
/// more than once; every version is applied, oldest first, all or nothing,
/// and a POST entry keeps `resource.id`, which "must match the
/// Bundle.entry.response.location".
void main() {
  late ({FhirAntDb db, Handler handler, FhirAntServer server}) from;
  late ({FhirAntDb db, Handler handler, FhirAntServer server}) to;

  setUp(() async {
    from = await createTestServer(devMode: true);
    to = await createTestServer(devMode: true);
  });

  tearDown(() async {
    await from.server.stop();
    await to.server.stop();
    await from.db.close();
    await to.db.close();
  });

  Future<Response> send(
    Handler handler,
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async =>
      handler(
        testRequest(
          method,
          path,
          headers: {'content-type': 'application/fhir+json'},
          body: body == null ? null : jsonEncode(body),
        ),
      );

  Future<Map<String, dynamic>> json(Response r) async =>
      jsonDecode(await r.readAsString()) as Map<String, dynamic>;

  Future<Response> postHistory(List<Map<String, dynamic>> entries) =>
      send(to.handler, 'POST', '/', {
        'resourceType': 'Bundle',
        'type': 'history',
        'entry': entries,
      });

  test("another server's history replays here, every version in order",
      () async {
    // Created by POST (so the history says POST), changed twice; a second
    // resource created and deleted.
    final created = await json(
      await send(from.handler, 'POST', '/Patient', {
        'resourceType': 'Patient',
        'gender': 'female',
      }),
    );
    final id = created['id'] as String;
    for (final gender in ['male', 'other']) {
      final r = await send(from.handler, 'PUT', '/Patient/$id', {
        'resourceType': 'Patient',
        'id': id,
        'gender': gender,
      });
      expect(r.statusCode, 200);
    }
    await send(from.handler, 'PUT', '/Patient/gone', {
      'resourceType': 'Patient',
      'id': 'gone',
    });
    await send(from.handler, 'DELETE', '/Patient/gone');

    final history = await json(await send(from.handler, 'GET', '/_history'));
    final entries = (history['entry'] as List).cast<Map<String, dynamic>>();
    expect(entries, hasLength(5));

    final reply = await postHistory(entries);
    final body = await json(reply);
    expect(reply.statusCode, 200, reason: '$body');
    expect(body['type'], 'transaction-response');
    expect(body['entry'], hasLength(5));

    // The current version is the newest, under the same id.
    final current = await json(await send(to.handler, 'GET', '/Patient/$id'));
    expect(current['gender'], 'other');
    // Every version arrived, in the order they were saved.
    final versions =
        await to.db.getResourceHistory(fhir.R4ResourceType.Patient, id);
    expect(
      versions.reversed.map((v) => v.toJson()['gender']),
      ['female', 'male', 'other'],
    );
    // And the delete.
    expect((await send(to.handler, 'GET', '/Patient/gone')).statusCode, 410);
  });

  test(
      'an entry with ifMatch is checked: at another version the whole '
      'Bundle is 412 and nothing is applied; at that version it applies',
      () async {
    final saved = await send(to.handler, 'PUT', '/Patient/m', {
      'resourceType': 'Patient',
      'id': 'm',
      'gender': 'female',
    });
    expect(saved.statusCode, anyOf(200, 201));
    // Newest first, as a history is (http.html §3.1.0.12): the oldest,
    // last, is applied first and carries the check.
    List<Map<String, dynamic>> versions(String ifMatch) => [
          {
            'resource': {
              'resourceType': 'Patient',
              'id': 'm',
              'gender': 'other',
            },
            'request': {'method': 'PUT', 'url': 'Patient/m'},
          },
          {
            'resource': {
              'resourceType': 'Patient',
              'id': 'm',
              'gender': 'male',
            },
            'request': {
              'method': 'PUT',
              'url': 'Patient/m',
              'ifMatch': 'W/"$ifMatch"',
            },
          },
        ];
    final stale = await postHistory(versions('7'));
    expect(stale.statusCode, 412, reason: await stale.readAsString());
    expect(
      (await to.db.getResourceHistory(fhir.R4ResourceType.Patient, 'm'))
          .map((v) => v.toJson()['gender']),
      ['female'],
    );
    final current = await postHistory(versions('1'));
    expect(current.statusCode, 200, reason: await current.readAsString());
    expect(
      (await to.db.getResourceHistory(fhir.R4ResourceType.Patient, 'm'))
          .reversed
          .map((v) => v.toJson()['gender']),
      ['female', 'male', 'other'],
    );
  });

  test(
      'a DELETE entry with ifMatch is checked too, in a transaction and in '
      'a history Bundle', () async {
    for (final type in ['transaction', 'history']) {
      final id = 'd-$type';
      final saved = await send(to.handler, 'PUT', '/Patient/$id', {
        'resourceType': 'Patient',
        'id': id,
        'gender': 'female',
      });
      expect(saved.statusCode, anyOf(200, 201));
      Future<Response> delete(String ifMatch) => send(to.handler, 'POST', '/', {
            'resourceType': 'Bundle',
            'type': type,
            'entry': [
              {
                'request': {
                  'method': 'DELETE',
                  'url': 'Patient/$id',
                  'ifMatch': 'W/"$ifMatch"',
                },
              },
            ],
          });
      final stale = await delete('7');
      expect(
        stale.statusCode,
        412,
        reason: '$type: ${await stale.readAsString()}',
      );
      expect(
        await to.db.getResource(fhir.R4ResourceType.Patient, id),
        isNotNull,
        reason: type,
      );
      final current = await delete('1');
      expect(
        current.statusCode,
        200,
        reason: '$type: ${await current.readAsString()}',
      );
      expect(
        await to.db.getResource(fhir.R4ResourceType.Patient, id),
        isNull,
        reason: type,
      );
    }
  });

  test('one entry that fails leaves nothing applied', () async {
    final reply = await postHistory([
      {
        'resource': {'resourceType': 'Patient', 'id': 'b', 'gender': 'bogus'},
        'request': {'method': 'PUT', 'url': 'Patient/b'},
      },
      {
        'resource': {'resourceType': 'Patient', 'id': 'a'},
        'request': {'method': 'POST', 'url': 'Patient'},
      },
    ]);
    expect(reply.statusCode, greaterThanOrEqualTo(400));
    expect(
      await to.db.getResource(fhir.R4ResourceType.Patient, 'a'),
      isNull,
    );
  });

  test(
      'a POST entry whose response.location names another resource is '
      'refused', () async {
    final reply = await postHistory([
      {
        'resource': {'resourceType': 'Patient', 'id': 'a'},
        'request': {'method': 'POST', 'url': 'Patient'},
        'response': {'status': '201', 'location': 'Patient/b/_history/1'},
      },
    ]);
    expect(reply.statusCode, 400);
    expect(
      await to.db.getResource(fhir.R4ResourceType.Patient, 'a'),
      isNull,
    );
  });

  test(
      'an entry with no request, no resource id, or a DELETE of no id is '
      'refused', () async {
    for (final entry in [
      {
        'resource': {'resourceType': 'Patient', 'id': 'a'},
      },
      {
        'resource': {'resourceType': 'Patient'},
        'request': {'method': 'POST', 'url': 'Patient'},
      },
      {
        'request': {'method': 'DELETE', 'url': 'Patient'},
      },
    ]) {
      final reply = await postHistory([entry]);
      expect(reply.statusCode, 400, reason: '$entry');
      // Refused by the history rules, with the reason, not by whatever the
      // entry would have broken further on.
      expect(
        await reply.readAsString(),
        anyOf(contains('history Bundle'), contains('missing request')),
        reason: '$entry',
      );
    }
  });

  test('a history create entry carries the Location its create answered',
      () async {
    await send(from.handler, 'PUT', '/Patient/x', {
      'resourceType': 'Patient',
      'id': 'x',
    });
    final history = await json(
      await send(from.handler, 'GET', '/Patient/x/_history'),
    );
    final entry = (history['entry'] as List).single as Map<String, dynamic>;
    expect(entry['response']['location'], 'Patient/x/_history/1');
  });
}
