import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart'
    show deviceRecordsScope;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// Notes are changed only by the person who wrote them (Grey 2026-12-28;
/// request_authorization.dart, _noteRefusal and deleteRefusal; AHIMA
/// Amendments in the EHR Toolkit 2012; VA TIU manual April 2024 p. 73;
/// HL7 EHR-S FM R2.1.1 RI.1.1.2 and RI.1.3.2).
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String me;
  late String them;
  late String admin;
  const myPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
  const theirPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000b';

  Future<String> person(String username, String personId) async {
    final token = await issueTestToken(db, username: username);
    final account = (await db.getUserByUsername(username))!;
    await db.customStatement(
      'UPDATE users SET person_id = ? WHERE id = ?',
      [personId, account.id],
    );
    return token;
  }

  Future<(int, Map<String, dynamic>)> send(
    String method,
    String path,
    String token, [
    Object? body,
    String contentType = 'application/fhir+json',
  ]) async {
    final r = await handler(
      testRequest(
        method,
        path,
        body: body == null ? null : jsonEncode(body),
        headers: {'content-type': contentType},
        authToken: token,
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

  Map<String, dynamic> note(
    String id, {
    String patient = 'p1',
    String docStatus = 'final',
    String status = 'current',
    String author = 'me',
    String? authenticator,
    String words = 'Progress note',
    String? reason,
  }) =>
      {
        'resourceType': 'DocumentReference',
        'id': id,
        if (reason != null)
          'extension': [
            {
              'url': noteReasonUrl,
              'valueCodeableConcept': {'text': reason},
            },
          ],
        'status': status,
        'docStatus': docStatus,
        'subject': {'reference': 'Patient/$patient'},
        'author': [
          {'reference': 'Practitioner/$author'},
        ],
        if (authenticator != null)
          'authenticator': {'reference': 'Practitioner/$authenticator'},
        'content': [
          {
            'attachment': {
              'contentType': 'text/plain',
              'data': base64Encode(utf8.encode(words)),
            },
          },
        ],
      };

  Future<int> put(Map<String, dynamic> body, String token) async =>
      (await send('PUT', '/DocumentReference/${body['id']}', token, body)).$1;

  Future<int> delete(String id, String token) async =>
      (await send('DELETE', '/DocumentReference/$id', token)).$1;

  Map<String, dynamic> amended(
    String id,
    String reason, {
    String words = 'Progress note, corrected',
    String patient = 'p1',
    String author = 'me',
  }) =>
      note(
        id,
        docStatus: 'amended',
        words: words,
        reason: reason,
        patient: patient,
        author: author,
      );

  Map<String, dynamic> retracted(
    String id, {
    String? reason = 'Wrong patient',
    String words = 'Progress note',
    String docStatus = 'entered-in-error',
    String author = 'me',
  }) =>
      note(
        id,
        status: 'entered-in-error',
        docStatus: docStatus,
        reason: reason,
        words: words,
        author: author,
      );

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    me = await person('mine', myPerson);
    them = await person('theirs', theirPerson);
    admin = await issueTestToken(db, username: 'admin', role: 'admin');
    for (final p in ['p1', 'p2']) {
      expect(
        (await send('PUT', '/Patient/$p', admin, {
          'resourceType': 'Patient',
          'id': p,
        }))
            .$1,
        anyOf(200, 201),
      );
    }
    for (final (id, person, token) in [
      ('me', myPerson, me),
      ('them', theirPerson, them),
    ]) {
      expect(
        (await send('PUT', '/Practitioner/$id', token, {
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            {'system': personIdSystem, 'value': person},
          ],
        }))
            .$1,
        201,
      );
    }
    expect(await put(note('signed'), me), 201);
    expect(await put(note('draft', docStatus: 'preliminary'), me), 201);
    expect(
      await put(note('theirs', author: 'them'), them),
      201,
    );
    expect(
      await put(
        note('theirDraft', author: 'them', docStatus: 'preliminary'),
        them,
      ),
      201,
    );
  });

  tearDown(() async => db.close());

  group('a new note', () {
    test("is the writer's own", () async {
      expect(await put(note('n1', author: 'them'), me), 403);
      expect(await put(note('n2'), me), 201);
    });

    test('is signed only as themselves', () async {
      expect(await put(note('n3', authenticator: 'them'), me), 403);
      expect(await put(note('n4', authenticator: 'me'), me), 201);
    });

    test("an administrator may bring in anyone's", () async {
      expect(await put(note('n5', author: 'them'), admin), 201);
    });
  });

  group('a draft', () {
    test('is changed only by its author', () async {
      final mine = note('theirDraft', docStatus: 'preliminary', words: 'x');
      expect(await put(mine, me), 403, reason: 'naming myself author');
      expect(
        await put(
          note(
            'theirDraft',
            author: 'them',
            docStatus: 'preliminary',
            words: 'x',
          ),
          me,
        ),
        403,
      );
      expect(
        await put(note('draft', docStatus: 'preliminary', words: 'x'), me),
        200,
      );
    });

    test('is deleted only by its author', () async {
      expect(await delete('theirDraft', me), 403);
      expect(await delete('draft', me), anyOf(200, 204));
    });
  });

  group('a signed note', () {
    test('is changed only by its signer', () async {
      expect(
        await put(amended('theirs', 'Typo', author: 'them'), me),
        403,
      );
      expect(await put(amended('signed', 'Typo'), them), 403);
    });

    test('changes only as an amendment', () async {
      expect(await put(note('signed', words: 'changed'), me), 403);
    });

    test('an amendment gives a reason of its own', () async {
      expect(
        await put(note('signed', docStatus: 'amended', words: 'b'), me),
        403,
      );
      expect(await put(amended('signed', '  '), me), 403);
      expect(await put(amended('signed', 'Typo'), me), 200);
      // The editor keeps the stored reason: the next change needs its own.
      expect(await put(amended('signed', 'Typo', words: 'c'), me), 403);
      expect(
        await put(amended('signed', 'Dose corrected', words: 'c'), me),
        200,
      );
    });

    test('an amendment keeps its signer and patient', () async {
      final otherSigner = amended('signed', 'Typo')
        ..['authenticator'] = {'reference': 'Practitioner/them'};
      expect(await put(otherSigner, me), 403);
      expect(await put(amended('signed', 'Typo', patient: 'p2'), me), 403);
    });

    test(
        'a deleted draft is written again only by its author (found by '
        'review, 2026-12-28)', () async {
      final draft = note('draft', docStatus: 'preliminary');
      expect(await delete('draft', me), anyOf(200, 204));
      expect(await put(draft, them), 403);
      expect(await put(draft, me), anyOf(200, 201));
    });

    test('sending what is held again passes', () async {
      expect(await put(note('signed'), me), 200);
      expect(await put(note('theirs', author: 'them'), me), 200);
    });

    test('a partial edit is held to it too', () async {
      // A whole amendment, reason and all: only who sends it differs.
      Future<int> patch(String token) async => (await send(
            'PATCH',
            '/DocumentReference/signed',
            token,
            [
              {'op': 'replace', 'path': '/docStatus', 'value': 'amended'},
              {
                'op': 'add',
                'path': '/extension',
                'value': [
                  {
                    'url': noteReasonUrl,
                    'valueCodeableConcept': {'text': 'Typo'},
                  },
                ],
              },
            ],
            'application/json-patch+json',
          ))
              .$1;
      expect(await patch(them), 403);
      expect(await patch(me), 200);
    });

    test('a Bundle is held to it too', () async {
      final r = await send('POST', '/', them, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': amended('signed', 'Typo'),
            'request': {'method': 'PUT', 'url': 'DocumentReference/signed'},
          },
        ],
      });
      expect(r.$1, 403);
    });
  });

  group('entered in error', () {
    test('by the signer, with a reason, words unchanged', () async {
      expect(await put(retracted('signed', reason: null), me), 403);
      expect(
        await put(retracted('signed', docStatus: 'final'), me),
        403,
        reason: 'status alone',
      );
      expect(await put(retracted('signed', words: 'gone'), me), 403);
      expect(await put(retracted('signed'), them), 403);
      expect(await put(retracted('signed'), me), 200);
    });

    test('by an administrator', () async {
      expect(await put(retracted('theirs', author: 'them'), admin), 200);
    });

    test("an administrator does not change a signed note's words", () async {
      expect(
        await put(amended('theirs', 'Typo', author: 'them'), admin),
        403,
      );
    });

    test('is not changed again', () async {
      expect(await put(retracted('signed'), me), 200);
      expect(await put(amended('signed', 'Back'), me), 403);
      expect(
        await put(retracted('signed', reason: 'Another reason'), admin),
        403,
      );
    });
  });

  group('a signed note is never deleted', () {
    test('by its signer or an administrator', () async {
      expect(await delete('signed', me), 403);
      expect(await delete('signed', admin), 403);
    });

    test('nor once marked entered in error', () async {
      expect(await put(retracted('signed'), me), 200);
      expect(await delete('signed', admin), 403);
    });

    test('nor through a Bundle', () async {
      final r = await send('POST', '/', me, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'request': {
              'method': 'DELETE',
              'url': 'DocumentReference/signed',
            },
          },
        ],
      });
      expect(r.$1, 403);
    });

    test('nor by a conditional delete', () async {
      expect(
        (await send('DELETE', '/DocumentReference?_id=signed', admin)).$1,
        403,
      );
      final r = await send('POST', '/', admin, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'request': {
              'method': 'DELETE',
              'url': 'DocumentReference?_id=signed',
            },
          },
        ],
      });
      expect(r.$1, 403);
      expect(
        await db.getResource(R4ResourceType.DocumentReference, 'signed'),
        isNotNull,
      );
    });
  });

  group('tags and security labels on a signed note', () {
    Map<String, dynamic> label(String code) => {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'meta',
              'valueMeta': {
                'security': [
                  {
                    'system':
                        'http://terminology.hl7.org/CodeSystem/v3-Confidentiality',
                    'code': code,
                  },
                ],
              },
            },
          ],
        };

    test(r'its signer or an administrator changes them ($meta-add)', () async {
      expect(
        (await send(
          'POST',
          r'/DocumentReference/signed/$meta-add',
          me,
          label('R'),
        ))
            .$1,
        200,
      );
      expect(
        (await send(
          'POST',
          r'/DocumentReference/signed/$meta-delete',
          admin,
          label('R'),
        ))
            .$1,
        200,
      );
    });

    test('nobody else does', () async {
      expect(
        (await send(
          'POST',
          r'/DocumentReference/signed/$meta-add',
          them,
          label('R'),
        ))
            .$1,
        403,
      );
    });

    test('a label with other changes is still an amendment', () async {
      final body = note('signed', words: 'Changed')
        ..['meta'] = {
          'tag': [
            {'system': 'http://example.org', 'code': 'x'},
          ],
        };
      expect(await put(body, me), 403);
    });
  });

  test('an amendment keeps the authors when someone else signed', () async {
    expect(
      await put(
        note('cosigned', author: 'them', authenticator: 'me'),
        admin,
      ),
      201,
    );
    final changed = note(
      'cosigned',
      authenticator: 'me',
      docStatus: 'amended',
      reason: 'Corrected',
      words: 'Corrected',
    );
    expect(await put(changed, me), 403);
    final kept = note(
      'cosigned',
      author: 'them',
      authenticator: 'me',
      docStatus: 'amended',
      reason: 'Corrected',
      words: 'Corrected',
    );
    expect(await put(kept, me), 200);
  });

  group(
      'in a history Bundle (a sync), each version is checked against '
      'the one before it in the same Bundle', () {
    Future<int> history(List<Map<String, dynamic>> newestFirst) async =>
        (await send('POST', '/', me, {
          'resourceType': 'Bundle',
          'type': 'history',
          'entry': [
            for (final n in newestFirst)
              {
                'resource': n,
                'request': {
                  'method': 'PUT',
                  'url': 'DocumentReference/${n['id']}',
                },
              },
          ],
        }))
            .$1;

    test('a signed note rewritten without an amendment is refused', () async {
      expect(
        await history([
          note('h1', words: 'Rewritten'),
          note('h1'),
        ]),
        403,
      );
      expect(
        await db.getResource(R4ResourceType.DocumentReference, 'h1'),
        isNull,
      );
    });

    test('a signed note then its amendment goes in', () async {
      expect(
        await history([
          note(
            'h2',
            docStatus: 'amended',
            words: 'Corrected',
            reason: 'Wrong dose',
          ),
          note('h2'),
        ]),
        200,
      );
    });
  });

  group('a server relaying the records it keeps (review 2026-12-28)', () {
    late String relay;
    setUp(() async {
      relay = await issueTestToken(
        db,
        username: 'ground',
        role: 'device',
        scopes: [deviceRecordsScope],
      );
    });

    test("brings in anyone's note, and their amendment", () async {
      expect(await put(note('r1', author: 'them'), relay), 201);
      expect(await put(amended('signed', 'Typo'), relay), 200);
    });

    test('does not rewrite a signed note without an amendment', () async {
      expect(await put(note('signed', words: 'Rewritten'), relay), 403);
    });

    test('does not delete a signed note; a draft, yes', () async {
      expect(await delete('signed', relay), 403);
      expect(await delete('draft', relay), anyOf(200, 204));
    });
  });

  test(
      'a past version dated later does not stand in for the note as it '
      'stands (review 2026-12-28)', () async {
    // A draft row in history dated far ahead, as a restore could once add.
    await db.customStatement(
      'INSERT INTO resources_history (resource_type, id, version_id, '
      'resource, last_updated, deleted) VALUES (?, ?, ?, ?, ?, 0)',
      [
        'DocumentReference',
        'signed',
        'x',
        jsonEncode(note('signed', docStatus: 'preliminary')),
        DateTime.utc(2099).millisecondsSinceEpoch,
      ],
    );
    expect(await put(note('signed', words: 'Rewritten'), admin), 403);
  });
}
