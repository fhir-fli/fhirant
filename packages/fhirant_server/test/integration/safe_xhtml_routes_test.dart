// Markup split across string literals: no space belongs between them.

import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show personIdSystem;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Rich-text notes and narratives over every way a record is written
/// (Grey 2026-12-26; utils/safe_xhtml.dart, utils/file_refusal.dart):
/// stored when they keep to the rules, refused whole when they do not,
/// never cleaned.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String token;
  late String clinician;

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    token = await issueTestToken(db, role: 'admin', username: 'admin');
    // A note is its writer's to send, so the notes here are a
    // clinician's, who has a staff record that says who they are.
    const person = 'urn:uuid:00000000-0000-4000-8000-0000000000aa';
    clinician = await issueTestToken(db, username: 'writer');
    final account = (await db.getUserByUsername('writer'))!;
    await db.customStatement(
      'UPDATE users SET person_id = ? WHERE id = ?',
      [person, account.id],
    );
    await db.saveResource(
      fhir.Resource.fromJson({
        'resourceType': 'Practitioner',
        'id': 'writer',
        'identifier': [
          {'system': personIdSystem, 'value': person},
        ],
      }),
    );
  });

  tearDown(() => db.close());

  Future<(int, Map<String, dynamic>)> send(
    String method,
    String path,
    Object body, {
    String type = 'application/fhir+json',
    String? as,
  }) async {
    final r = await handler(
      testRequest(
        method,
        path,
        body: body is String ? body : jsonEncode(body),
        headers: {'content-type': type, 'accept': 'application/fhir+json'},
        authToken: as ?? token,
      ),
    );
    final text = await r.readAsString();
    return (
      r.statusCode,
      text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>,
    );
  }

  String div(String inner) =>
      '<div xmlns="http://www.w3.org/1999/xhtml">$inner</div>';

  Map<String, dynamic> note(String xhtml, {String id = 'n1'}) => {
        'resourceType': 'DocumentReference',
        'id': id,
        'status': 'current',
        'docStatus': 'preliminary',
        'author': [
          {'reference': 'Practitioner/writer'},
        ],
        'content': [
          {
            'attachment': {
              'contentType': 'application/xhtml+xml',
              'data': base64.encode(utf8.encode(xhtml)),
            },
          },
          {
            'attachment': {
              'contentType': 'text/plain',
              'data': base64.encode(utf8.encode('BP 180/110')),
            },
          },
        ],
      };

  Map<String, dynamic> observation(String narrative, {String id = 'o1'}) => {
        'resourceType': 'Observation',
        'id': id,
        'status': 'final',
        'code': {'text': 'BP'},
        'text': {'status': 'additional', 'div': narrative},
      };

  Future<bool> kept(String type, String id) async =>
      (await db.getResource(fhir.R4ResourceType.fromString(type)!, id)) != null;

  group('a rich-text note', () {
    test('with formatting and a link is stored as written', () async {
      final xhtml = div(
        '<p>BP <b>180/110</b>, <i>headache</i>; see '
        '<a href="https://www.who.int">WHO</a>.</p>',
      );
      final (status, body) = await send(
        'PUT',
        '/DocumentReference/n1',
        note(xhtml),
        as: clinician,
      );
      expect(status, 201, reason: '$body');
      final (_, read) = await send('GET', '/DocumentReference/n1', '');
      final data = (((read['content'] as List).first as Map)['attachment']
          as Map)['data'] as String;
      expect(utf8.decode(base64.decode(data)), xhtml);
    });

    test('with a script, or an image from outside, is refused whole', () async {
      for (final inner in [
        '<script>alert(1)</script>',
        '<p onclick="x()">x</p>',
        '<img src="https://tracker.example/p.gif" alt="x"/>',
        '<p style="background: url(https://tracker.example/p.gif)">x</p>',
      ]) {
        final (status, body) = await send(
          'PUT',
          '/DocumentReference/n2',
          note(div(inner), id: 'n2'),
          as: clinician,
        );
        expect(status, 422, reason: inner);
        expect('$body', contains('is XHTML this server does not store'));
      }
      expect(await kept('DocumentReference', 'n2'), isFalse);
    });

    test("US Core's published XHTML report is stored", () async {
      final report = File(
        'test/fixtures/us-core-DiagnosticReport-chest-xray-report.json',
      ).readAsStringSync();
      final id = (jsonDecode(report) as Map)['id'] as String;
      final (status, body) = await send('PUT', '/DiagnosticReport/$id', report);
      expect(status, 201, reason: '$body');
    });
  });

  group("a record's narrative", () {
    test('that keeps to the rules is stored', () async {
      final (status, body) = await send(
        'PUT',
        '/Observation/o1',
        observation(div('<p>BP <b>180/110</b></p>')),
      );
      expect(status, 201, reason: '$body');
    });

    test(
        'that breaks txt-1 is 400 (the parser), one that reaches outside '
        'is 422', () async {
      final (bad, badBody) = await send(
        'PUT',
        '/Observation/o1',
        observation(div('<script>alert(1)</script>')),
      );
      expect(bad, 400);
      expect('$badBody', contains('<script> is not allowed'));
      final (outside, outsideBody) = await send(
        'PUT',
        '/Observation/o1',
        observation(div('<img src="https://t.example/p.gif" alt="x"/>')),
      );
      expect(outside, 422);
      expect('$outsideBody', contains('The narrative at text.div'));
      expect('$outsideBody', contains('outside the resource'));
      expect(await kept('Observation', 'o1'), isFalse);
    });

    test("in a contained resource or a Composition's section too", () async {
      final (contained, _) = await send('PUT', '/Observation/o2', {
        ...observation(div('ok'), id: 'o2'),
        'contained': [
          {
            'resourceType': 'Specimen',
            'id': 's1',
            'text': {'status': 'additional', 'div': div('<iframe/>')},
          },
        ],
      });
      expect(contained, 400);
      final (section, sectionBody) = await send('PUT', '/Composition/c1', {
        'resourceType': 'Composition',
        'id': 'c1',
        'status': 'final',
        'type': {'text': 'note'},
        'date': '2026-12-26',
        'author': [
          {'display': 'Nurse'},
        ],
        'title': 'Note',
        'section': [
          {
            'title': 'Plan',
            'text': {
              'status': 'additional',
              'div': div('<img src="https://t.example/p.gif" alt="x"/>'),
            },
          },
        ],
      });
      expect(section, 422);
      expect('$sectionBody', contains('section[0].text.div'));
    });

    test('in a transaction refuses the transaction', () async {
      final (status, _) = await send('POST', '/', {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': observation(div('ok'), id: 'o3'),
            'request': {'method': 'PUT', 'url': 'Observation/o3'},
          },
          {
            'resource': observation(
              div('<img src="https://t.example/p.gif" alt="x"/>'),
              id: 'o4',
            ),
            'request': {'method': 'PUT', 'url': 'Observation/o4'},
          },
        ],
      });
      expect(status, 422);
      expect(await kept('Observation', 'o3'), isFalse);
      expect(await kept('Observation', 'o4'), isFalse);
    });

    test('a create or a batch entry is held to them too', () async {
      final (created, _) = await send(
        'POST',
        '/Observation',
        observation(div('<img src="https://t.example/p.gif" alt="x"/>')),
      );
      expect(created, 422);
      final (status, body) = await send('POST', '/', {
        'resourceType': 'Bundle',
        'type': 'batch',
        'entry': [
          {
            'resource': observation(
              div('<img src="https://t.example/p.gif" alt="x"/>'),
              id: 'o6',
            ),
            'request': {'method': 'PUT', 'url': 'Observation/o6'},
          },
        ],
      });
      expect(status, 200, reason: '$body');
      final entry = (body['entry'] as List).single as Map;
      expect((entry['response'] as Map)['status'], startsWith('422'));
      expect(await kept('Observation', 'o6'), isFalse);
    });

    test('a PATCH cannot write one in', () async {
      await send('PUT', '/Observation/o5', observation(div('ok'), id: 'o5'));
      final (status, _) = await send(
        'PATCH',
        '/Observation/o5',
        jsonEncode([
          {
            'op': 'replace',
            'path': '/text/div',
            'value': div('<p style="background: url(//t.example/p)">x</p>'),
          },
        ]),
        type: 'application/json-patch+json',
      );
      expect(status, 422);
      final (_, read) = await send('GET', '/Observation/o5', '');
      expect((read['text'] as Map)['div'], div('ok'));
    });
  });
}
