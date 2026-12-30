import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir show Resource;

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
  late _HoldingDb holding;
  late Handler handler;
  late String me;
  late String them;
  late String admin;
  const myPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
  const theirPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000b';
  // Their staff records' ids: their person ids (staffRecordIdOf).
  const meId = '00000000-0000-4000-8000-00000000000a';
  const themId = '00000000-0000-4000-8000-00000000000b';

  Future<String> person(
    String username,
    String personId, {
    String role = 'clinician',
  }) async {
    final token = await issueTestToken(db, username: username, role: role);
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
    String author = meId,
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
        // A signed note names its signer; here the author unless told.
        if (authenticator != null || docStatus != 'preliminary')
          'authenticator': {
            'reference': 'Practitioner/${authenticator ?? author}',
          },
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
    String author = meId,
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
    String author = meId,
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
    holding = _HoldingDb(NativeDatabase.memory());
    final server = await createTestServer(store: holding);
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
      (meId, myPerson, me),
      (themId, theirPerson, them),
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
      await put(note('theirs', author: themId), them),
      201,
    );
    expect(
      await put(
        note('theirDraft', author: themId, docStatus: 'preliminary'),
        them,
      ),
      201,
    );
  });

  tearDown(() async => db.close());

  group('a new note', () {
    test("is the writer's own", () async {
      expect(await put(note('n1', author: themId), me), 403);
      expect(await put(note('n2'), me), 201);
    });

    test('is signed only as themselves', () async {
      expect(await put(note('n3', authenticator: themId), me), 403);
      expect(await put(note('n4', authenticator: meId), me), 201);
    });

    // Another person's note comes in by a sync or a restore (review
    // 2026-12-28: an administrator made a signed note in a clinician's
    // name).
    test("is not an administrator's to write in someone's name", () async {
      expect(await put(note('n5', author: themId), admin), 403);
      expect(
        await put(note('n6', author: themId, docStatus: 'preliminary'), admin),
        403,
      );
      expect(
        (await send('POST', '/DocumentReference', admin, note('n7'))).$1,
        403,
      );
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
            author: themId,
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
      // An administrator marks one entered in error; deleting it is the
      // author's (review 2026-12-28).
      expect(await delete('theirDraft', admin), 403);
      expect(
        (await send('DELETE', '/DocumentReference?_id=theirDraft', admin)).$1,
        403,
      );
      expect(await delete('draft', me), anyOf(200, 204));
    });

    test("stays its authors' own: none hands it to a colleague", () async {
      expect(
        await put(note('draft', author: themId, docStatus: 'preliminary'), me),
        403,
      );
    });

    test("is signed by its author as themselves, not in a colleague's name",
        () async {
      expect(await put(note('draft', authenticator: themId), me), 403);
      expect(await put(note('draft'), me), 200);
    });
  });

  group('a signed note', () {
    test('is changed only by its signer', () async {
      expect(
        await put(amended('theirs', 'Typo', author: themId), me),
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
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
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

    // A retry. It writes a version, so it is the writer's to send
    // (review 2026-12-28: a colleague's added a version to the note).
    test('what is held is sent again only by its writer', () async {
      expect(await put(note('signed'), me), 200);
      expect(await put(note('theirs', author: themId), me), 403);
      expect(await put(note('theirs', author: themId), admin), 403);
      expect(
        await put(
          note('theirDraft', author: themId, docStatus: 'preliminary'),
          me,
        ),
        403,
      );
      final history =
          (await send('GET', '/DocumentReference/theirs/_history', admin)).$2;
      expect(history['entry'], hasLength(1));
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
      expect(await put(retracted('theirs', author: themId), admin), 200);
    });

    test("an administrator does not change a signed note's words", () async {
      expect(
        await put(amended('theirs', 'Typo', author: themId), admin),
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
    // Written by one and signed by another: held as a sync brings it.
    await db.saveResource(
      fhir.Resource.fromJson(
        note('cosigned', author: themId, authenticator: meId),
      ),
    );
    final changed = note(
      'cosigned',
      authenticator: meId,
      docStatus: 'amended',
      reason: 'Corrected',
      words: 'Corrected',
    );
    expect(await put(changed, me), 403);
    final kept = note(
      'cosigned',
      author: themId,
      authenticator: meId,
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
      expect(await put(note('r1', author: themId), relay), 201);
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

  group('found by review, 2026-12-28 (second)', () {
    late String relay;

    Map<String, dynamic> tag(String code) => {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'meta',
              'valueMeta': {
                'tag': [
                  {'system': 'http://example.org/tags', 'code': code},
                ],
              },
            },
          ],
        };

    Future<Map<String, dynamic>> held(String id) async =>
        (await send('GET', '/DocumentReference/$id', admin)).$2;

    String wordsOf(Map<String, dynamic> n) => utf8.decode(
          base64Decode(
            (((n['content'] as List).first as Map)['attachment'] as Map)['data']
                as String,
          ),
        );

    setUp(() async {
      relay = await issueTestToken(
        db,
        username: 'ground',
        role: 'device',
        scopes: [deviceRecordsScope],
      );
    });

    test("an administrator does not change or sign someone's draft", () async {
      expect(
        await put(
          note(
            'theirDraft',
            author: themId,
            docStatus: 'preliminary',
            words: 'Admin wrote this',
          ),
          admin,
        ),
        403,
      );
      expect(
        await put(
          note('theirDraft', author: themId, words: 'Admin wrote this'),
          admin,
        ),
        403,
      );
      final now = await held('theirDraft');
      expect(now['docStatus'], 'preliminary');
      expect(wordsOf(now), 'Progress note');
    });

    test('an administrator marks a draft entered in error, words unchanged',
        () async {
      expect(
        await put(
          retracted('theirDraft', author: themId, words: 'Other words'),
          admin,
        ),
        403,
      );
      expect(
        await put(retracted('theirDraft', author: themId, reason: null), admin),
        403,
      );
      // The draft names no signer, and marking it changes nothing else.
      final body = retracted('theirDraft', author: themId)
        ..remove('authenticator');
      expect(await put(body, admin), 200);
    });

    test("a draft's labels: its author or an administrator, no one else",
        () async {
      Future<int> add(String token) async => (await send(
            'POST',
            r'/DocumentReference/theirDraft/$meta-add',
            token,
            tag('t-${token.hashCode}'),
          ))
              .$1;
      expect(await add(me), 403);
      expect(await add(them), 200);
      expect(await add(admin), 200);
    });

    test('a signed note names its signer, who is the one signing', () async {
      Map<String, dynamic> two(String id, {String? signer}) => {
            ...note(id)..remove('authenticator'),
            'author': [
              {'reference': 'Practitioner/$meId'},
              {'reference': 'Practitioner/$themId'},
            ],
            if (signer != null)
              'authenticator': {'reference': 'Practitioner/$signer'},
          };
      // No signer named: the authors do not stand in for one.
      expect(await put(two('two'), me), 403);
      expect(await put(two('two', signer: themId), me), 403);
      expect(await put(two('two', signer: meId), me), 201);
      // The colleague listed as an author did not sign it: no amendment.
      final theirs = two('two', signer: meId)
        ..['docStatus'] = 'amended'
        ..['extension'] = [
          {
            'url': noteReasonUrl,
            'valueCodeableConcept': {'text': 'Typo'},
          },
        ];
      expect(await put(theirs, them), 403);
      expect(await put(theirs, me), 200);
      // Nor by an administrator or a relaying server bringing one in.
      for (final token in [admin, relay]) {
        expect(await put(two('unsigned-${token.hashCode}'), token), 403);
      }
    });

    test('an amended or withdrawn note brought in new says why', () async {
      for (final token in [relay]) {
        final n = token.hashCode;
        expect(await put(note('a$n', docStatus: 'amended'), token), 403);
        expect(
          await put(note('a$n', docStatus: 'amended', reason: 'Typo'), token),
          201,
        );
        expect(await put(retracted('r$n', reason: null), token), 403);
        expect(await put(retracted('r$n'), token), 201);
      }
    });

    test('a relaying server keeps the shape of an amendment', () async {
      // No reason, another signer, other authors, another patient: each
      // refused for a copy as for the signer.
      expect(
        await put(note('signed', docStatus: 'amended', words: 'x'), relay),
        403,
      );
      expect(
        await put(
          {
            ...amended('signed', 'Typo'),
            'authenticator': {'reference': 'Practitioner/$themId'},
          },
          relay,
        ),
        403,
      );
      expect(await put(amended('signed', 'Typo', author: themId), relay), 403);
      expect(await put(amended('signed', 'Typo', patient: 'p2'), relay), 403);
      // Half withdrawn, and withdrawn with other words.
      expect(
        await put(retracted('signed', docStatus: 'final'), relay),
        403,
      );
      expect(await put(retracted('signed', words: 'Other'), relay), 403);
      expect(await put(retracted('signed'), relay), 200);
    });

    test('an amendment stays on the same patient and visit', () async {
      Map<String, dynamic> byMrn(String id, String mrn, {String? visit}) => {
            ...note(id),
            'subject': {
              'identifier': {'system': 'urn:mrn', 'value': mrn},
            },
            if (visit != null)
              'context': {
                'encounter': [
                  {'reference': 'Encounter/$visit'},
                ],
              },
          };
      Map<String, dynamic> amend(Map<String, dynamic> n) => {
            ...n,
            'docStatus': 'amended',
            'extension': [
              {
                'url': noteReasonUrl,
                'valueCodeableConcept': {'text': 'Typo'},
              },
            ],
          };
      expect(await put(byMrn('m1', 'A', visit: 'v1'), me), 201);
      expect(await put(amend(byMrn('m1', 'B', visit: 'v1')), me), 403);
      expect(await put(amend(byMrn('m1', 'A', visit: 'v2')), me), 403);
      expect(await put(amend(byMrn('m1', 'A')), me), 403);
      expect(await put(amend(byMrn('m1', 'A', visit: 'v1')), me), 200);
    });

    test('a signed note holds its words; it does not point to them', () async {
      Map<String, dynamic> pointing(String id, String docStatus) => {
            ...note(id, docStatus: docStatus),
            'content': [
              {
                'attachment': {
                  'contentType': 'text/plain',
                  'url': 'Binary/words',
                },
              },
            ],
          };
      expect(await put(pointing('u1', 'final'), me), 403);
      // Nor both: words held, and a pointer beside them.
      final both = note('u3');
      (((both['content'] as List).first as Map)['attachment'] as Map)['url'] =
          'Binary/words';
      expect(await put(both, me), 403);
      expect(await put(pointing('u2', 'preliminary'), me), 201);
      expect(await put(pointing('u2', 'final'), me), 403);
      for (final token in [admin, relay]) {
        expect(await put(pointing('u-${token.hashCode}', 'final'), token), 403);
      }
    });

    test('labels still change on a note marked entered in error', () async {
      expect(await put(retracted('signed'), me), 200);
      Future<int> add(String token, String code) async => (await send(
            'POST',
            r'/DocumentReference/signed/$meta-add',
            token,
            tag(code),
          ))
              .$1;
      expect(await add(them, 'a'), 403);
      expect(await add(admin, 'b'), 200);
      expect(await add(me, 'c'), 200);
      final now = await held('signed');
      expect(now['status'], 'entered-in-error');
      expect(now['docStatus'], 'entered-in-error');
    });

    test('labels alone change by a PUT too, with no amendment', () async {
      final body = note('signed')
        ..['meta'] = {
          'tag': [
            {'system': 'http://example.org/tags', 'code': 'x'},
          ],
        };
      expect(await put(body, them), 403);
      expect(await put(body, me), 200);
      expect((await held('signed'))['docStatus'], 'final');
    });

    test("the id of a deleted draft is its author's alone", () async {
      expect(await delete('draft', me), anyOf(200, 204));
      expect(
        await put(
          note('draft', author: themId, docStatus: 'preliminary'),
          them,
        ),
        403,
      );
      expect(await put(note('draft', author: themId), admin), 403);
      expect(await put(note('draft', docStatus: 'preliminary'), me), 201);
    });

    test('a note replaces only a draft its own author wrote', () async {
      Map<String, dynamic> replacing(String id, String target) => {
            ...note(id),
            'relatesTo': [
              {
                'code': 'replaces',
                'target': {'reference': 'DocumentReference/$target'},
              },
            ],
          };
      expect(await put(replacing('r1', 'theirs'), me), 403);
      expect(await put(replacing('r2', 'signed'), me), 403);
      expect(await put(replacing('r3', 'theirDraft'), me), 403);
      expect(await put(replacing('r4', 'theirs'), admin), 403);
      expect(await put(replacing('r5', 'draft'), me), 201);
      // A link of another kind is not a replacement.
      final appended = replacing('r6', 'theirs');
      ((appended['relatesTo'] as List).first as Map)['code'] = 'appends';
      expect(await put(appended, me), 201);
    });

    test('a conditional update is held to the rule', () async {
      final mine = note('signed', words: 'Rewritten')
        ..['identifier'] = [
          {'system': 'urn:note', 'value': 'n-1'},
        ];
      // Give the held note the identifier first, as its signer's amendment.
      final first = amended('signed', 'Add identifier')
        ..['identifier'] = mine['identifier'];
      expect(await put(first, me), 200);
      for (final token in [them, admin, me]) {
        expect(
          (await send(
            'PUT',
            '/DocumentReference?identifier=urn:note|n-1',
            token,
            mine,
          ))
              .$1,
          403,
        );
      }
    });

    test('every earlier version stays readable', () async {
      expect(
        await put(amended('signed', 'Typo', words: 'Second words'), me),
        200,
      );
      expect(await put(retracted('signed', words: 'Second words'), me), 200);
      final history =
          (await send('GET', '/DocumentReference/signed/_history', admin)).$2;
      final versions = [
        for (final e in history['entry'] as List)
          (e as Map)['resource'] as Map<String, dynamic>,
      ];
      expect(
        [for (final v in versions) v['docStatus']],
        ['entered-in-error', 'amended', 'final'],
      );
      expect(
        [for (final v in versions) wordsOf(v)],
        ['Second words', 'Second words', 'Progress note'],
      );
    });

    // Each way a note's labels change.
    final labelWays = <String, Future<int> Function(String id)>{
      r'$meta-add': (id) async => (await send(
            'POST',
            '/DocumentReference/$id/\$meta-add',
            me,
            tag('t'),
          ))
              .$1,
      r'$meta-delete': (id) async => (await send(
            'POST',
            '/DocumentReference/$id/\$meta-delete',
            me,
            tag('t0'),
          ))
              .$1,
      'PUT': (id) async => put(
            note(id)
              ..['meta'] = {
                'tag': [
                  {'system': 'http://example.org/tags', 'code': 't'},
                ],
              },
            me,
          ),
      'PATCH': (id) async => (await send(
            'PATCH',
            '/DocumentReference/$id',
            me,
            [
              {
                'op': 'add',
                'path': '/meta/tag',
                'value': [
                  {'system': 'http://example.org/tags', 'code': 't'},
                ],
              },
            ],
            'application/json-patch+json',
          ))
              .$1,
    };
    for (final way in labelWays.entries) {
      // One request is held at its save, after it has read the note and
      // been allowed; the other then runs from start to finish; the first
      // is let go. The first judged a note that has since changed: it
      // writes nothing and says so.
      test(
          'a label change (${way.key}) that read the note before its '
          'amendment is not written after it', () async {
        const id = 'held-label';
        expect(await put(note(id), me), 201);
        expect(
          (await send(
            'POST',
            '/DocumentReference/$id/\$meta-add',
            me,
            tag('t0'),
          ))
              .$1,
          200,
        );
        final atSave = holding.holdNextSaveOf(id);
        final labelling = way.value(id);
        await atSave.timeout(const Duration(seconds: 20));
        expect(
          await put(amended(id, 'Typo', words: 'Amended words'), me),
          200,
        );
        holding.letGo();
        expect(await labelling, 409);
        final now = await held(id);
        expect(now['docStatus'], 'amended');
        expect(wordsOf(now), 'Amended words');
      });

      test(
          'an amendment that read the note before a label change '
          '(${way.key}) is not written after it', () async {
        const id = 'held-amendment';
        expect(await put(note(id), me), 201);
        expect(
          (await send(
            'POST',
            '/DocumentReference/$id/\$meta-add',
            me,
            tag('t0'),
          ))
              .$1,
          200,
        );
        final atSave = holding.holdNextSaveOf(id);
        final amending = put(amended(id, 'Typo', words: 'Amended words'), me);
        await atSave.timeout(const Duration(seconds: 20));
        expect(await way.value(id), 200);
        final labelled = await held(id);
        holding.letGo();
        expect(await amending, 409);
        // As the label change left it.
        expect(await held(id), labelled);
        expect(labelled['docStatus'], 'final');
      });
    }

    // The request is held after each read it makes of the note in turn,
    // and the amendment lands while it is held. Wherever that falls, the
    // amendment stays: the request sees it and is judged against it, or
    // is told the note changed (409).
    for (final way in ['PUT', 'PATCH', r'$meta-add', r'$meta-delete']) {
      test('a label change by $way held at any of its reads of the note',
          () async {
        final answers = <int>[];
        for (var read = 1;; read++) {
          final id = 'read${way.replaceAll(r'$', '')}$read';
          expect(await put(note(id), me), 201);
          final afterRead = holding.holdAfterRead(id, read);
          final labelling = labelWays[way]!(id);
          final reached = await Future.any([
            afterRead.then((_) => true),
            labelling.then((_) => false),
          ]).timeout(const Duration(seconds: 20));
          if (!reached) {
            // It makes fewer reads than this: every one has been held.
            holding.holdNoRead();
            expect(await labelling, 200);
            break;
          }
          expect(
            await put(amended(id, 'Typo', words: 'Amended words'), me),
            200,
            reason: 'read $read',
          );
          holding.letGo();
          final answer = await labelling;
          answers.add(answer);
          expect(answer, anyOf(403, 409), reason: 'read $read');
          final now = await held(id);
          expect(now['docStatus'], 'amended', reason: 'read $read');
          expect(wordsOf(now), 'Amended words', reason: 'read $read');
        }
        // One of the reads is the one the request was judged on.
        expect(answers, contains(409));
      });
    }

    // Third review, 2026-12-28.

    // The delete is held after each read it makes of the draft in turn,
    // and the author signs the draft while it is held. A signed note is
    // never deleted: the delete is refused, or told the note changed.
    for (final byId in [true, false]) {
      test(
          'a draft signed while its delete '
          '(${byId ? 'by id' : 'conditional'}) is under way is not deleted',
          () async {
        final answers = <int>[];
        for (var read = 1;; read++) {
          final id = 'del${byId ? 'i' : 'c'}$read';
          expect(await put(note(id, docStatus: 'preliminary'), me), 201);
          final afterRead = holding.holdAfterRead(id, read);
          final deleting = send(
            'DELETE',
            byId ? '/DocumentReference/$id' : '/DocumentReference?_id=$id',
            me,
          ).then((r) => r.$1);
          final reached = await Future.any([
            afterRead.then((_) => true),
            deleting.then((_) => false),
          ]).timeout(const Duration(seconds: 20));
          if (!reached) {
            // It makes fewer reads than this: every one has been held.
            holding.holdNoRead();
            expect(await deleting, anyOf(200, 204));
            break;
          }
          expect(await put(note(id), me), 200, reason: 'read $read');
          holding.letGo();
          final answer = await deleting;
          answers.add(answer);
          expect(answer, anyOf(403, 409), reason: 'read $read');
          final now = await send('GET', '/DocumentReference/$id', admin);
          expect(now.$1, 200, reason: 'read $read');
          expect(now.$2['docStatus'], 'final', reason: 'read $read');
        }
        expect(answers, isNotEmpty);
        expect(answers, contains(409));
      });
    }

    test("a staff record's id that held notes already name is not taken",
        () async {
      // A note that came in ahead of its signer's staff record.
      const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
      const newId = '00000000-0000-4000-8000-00000000000c';
      expect(
        await put(note('ahead', author: newId, authenticator: newId), relay),
        201,
      );
      final newbie = await person('newbie', newPerson);
      Future<int> staff(String token, String person) async => (await send(
            'PUT',
            '/Practitioner/${staffRecordIdOf(person)}',
            token,
            {
              'resourceType': 'Practitioner',
              'id': staffRecordIdOf(person),
              'identifier': [
                {'system': personIdSystem, 'value': person},
              ],
            },
          ))
              .$1;
      expect(await staff(newbie, newPerson), 403);
      expect(
        await put(amended('ahead', 'Typo', author: newId), newbie),
        403,
      );
      // An id no note names is theirs to take.
      const freePerson = 'urn:uuid:00000000-0000-4000-8000-00000000001c';
      expect(await staff(await person('free', freePerson), freePerson), 201);
    });

    test('an amendment keeps the signer as named, display and all', () async {
      final renamed = amended('signed', 'Typo')
        ..['authenticator'] = {
          'reference': 'Practitioner/$meId',
          'display': 'Dr. Them',
        };
      expect(await put(renamed, me), 403);
      final tagged = amended('signed', 'Typo')
        ..['authenticator'] = {
          'reference': 'Practitioner/$meId',
          'identifier': {'system': personIdSystem, 'value': theirPerson},
        };
      expect(await put(tagged, me), 403);
      expect(await put(amended('signed', 'Typo'), me), 200);
    });

    test('a signed note has words: an empty data element is none', () async {
      final empty = note('nowords')
        ..['content'] = [
          {
            'attachment': {
              'contentType': 'text/plain',
              '_data': {
                'extension': [
                  {
                    'url': 'http://hl7.org/fhir/StructureDefinition/'
                        'data-absent-reason',
                    'valueCode': 'masked',
                  },
                ],
              },
            },
          },
        ];
      expect(await put(empty, me), 403);
    });

    test('a replaced note is named plainly, and is never the POST itself',
        () async {
      Map<String, dynamic> replacing(String id, String target) => {
            ...note(id),
            'relatesTo': [
              {
                'code': 'replaces',
                'target': {'reference': target},
              },
            ],
          };
      for (final target in [
        'http://localhost:8080/DocumentReference/theirs',
        'DocumentReference/theirs/',
        'DocumentReference/theirs/_history/1',
        '',
      ]) {
        expect(await put(replacing('rp', target), me), 403, reason: target);
      }
      // A POST is stored under a new id: its body's id is not the note.
      expect(
        (await send(
          'POST',
          '/DocumentReference',
          me,
          replacing('theirs', 'DocumentReference/theirs'),
        ))
            .$1,
        403,
      );
      // A PUT may name itself: nothing is replaced.
      expect(await put(replacing('self', 'DocumentReference/self'), me), 201);
    });

    test('an administrator does not sign a draft, its words unchanged',
        () async {
      expect(await put(note('theirDraft', author: themId), admin), 403);
      expect((await held('theirDraft'))['docStatus'], 'preliminary');
      // A draft that names its signer-to-be already: the status alone is
      // what an administrator would change.
      final ready = note('ready', author: themId, docStatus: 'preliminary')
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
      expect(await put(ready, them), 201);
      expect(await put({...ready, 'docStatus': 'final'}, admin), 403);
      expect((await held('ready'))['docStatus'], 'preliminary');
      expect(await put({...ready, 'docStatus': 'final'}, them), 200);
    });

    test('an amendment stays with the patient details recorded', () async {
      Map<String, dynamic> withInfo(Map<String, dynamic> n, String patient) => {
            ...n,
            'context': {
              'sourcePatientInfo': {'reference': 'Patient/$patient'},
            },
          };
      expect(await put(withInfo(note('spi'), 'p1'), me), 201);
      expect(await put(withInfo(amended('spi', 'Typo'), 'p2'), me), 403);
      expect(await put(amended('spi', 'Typo'), me), 403);
      expect(await put(withInfo(amended('spi', 'Typo'), 'p1'), me), 200);
    });

    test('an amendment is current: no other status', () async {
      final superseded = amended('signed', 'Typo')..['status'] = 'superseded';
      expect(await put(superseded, me), 403);
    });

    test("a withdrawn note's labels are its signer's, not its author's",
        () async {
      await db.saveResource(
        fhir.Resource.fromJson(
          note('cosigned', author: themId, authenticator: meId),
        ),
      );
      final withdrawn = retracted('cosigned', author: themId)
        ..['authenticator'] = {'reference': 'Practitioner/$meId'};
      expect(await put(withdrawn, me), 200);
      Future<int> add(String token) async => (await send(
            'POST',
            r'/DocumentReference/cosigned/$meta-add',
            token,
            tag('x'),
          ))
              .$1;
      expect(await add(them), 403);
      expect(await add(me), 200);
    });

    test('a profile is not a label: on a signed note it is an amendment',
        () async {
      Future<int> claim(String id, String token) async => (await send(
            'POST',
            '/DocumentReference/$id/\$meta-add',
            token,
            {
              'resourceType': 'Parameters',
              'parameter': [
                {
                  'name': 'meta',
                  'valueMeta': {
                    'profile': ['http://example.org/StructureDefinition/x'],
                  },
                },
              ],
            },
          ))
              .$1;
      expect(await claim('signed', me), 403);
      expect(await claim('signed', admin), 403);
      expect((await held('signed'))['meta']?['profile'], isNull);
      // A draft is its author's to change.
      expect(await claim('draft', me), 200);
    });
  });
  group('found by review, 2026-12-29 (fourth)', () {
    const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
    const newId = '00000000-0000-4000-8000-00000000000c';
    // One no held note names.
    const freePerson = 'urn:uuid:00000000-0000-4000-8000-00000000001c';
    const freeId = '00000000-0000-4000-8000-00000000001c';
    late String relay;
    late String newbie;
    late String free;

    Future<Map<String, dynamic>> held(String id) async =>
        (await send('GET', '/DocumentReference/$id', admin)).$2;

    Map<String, dynamic> staff(String id, String person) => {
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            {'system': personIdSystem, 'value': person},
          ],
        };

    setUp(() async {
      relay = await issueTestToken(
        db,
        username: 'ground',
        role: 'device',
        scopes: [deviceRecordsScope],
      );
      newbie = await person('newbie', newPerson);
      free = await person('free', freePerson);
      // A note that came in ahead of its signer's staff record.
      expect(
        await put(note('ahead', author: newId, authenticator: newId), relay),
        201,
      );
    });

    // One transaction carried the amendment and the staff record: each
    // entry passed on the strength of the other.
    for (final staffFirst in [true, false]) {
      test(
          'a transaction does not take the id of a signer not yet here '
          '(staff record ${staffFirst ? 'first' : 'last'})', () async {
        for (final body in [
          amended('ahead', 'Typo', author: newId),
          note('ahead', author: newId, authenticator: newId),
        ]) {
          final entries = [
            {
              'resource': staff(newId, newPerson),
              'request': {'method': 'PUT', 'url': 'Practitioner/$newId'},
            },
            {
              'resource': body,
              'request': {'method': 'PUT', 'url': 'DocumentReference/ahead'},
            },
          ];
          final (status, answer) = await send('POST', '/', newbie, {
            'resourceType': 'Bundle',
            'type': 'transaction',
            'entry': staffFirst ? entries : entries.reversed.toList(),
          });
          expect(status, 403, reason: '$answer');
        }
        expect((await send('GET', '/Practitioner/$newId', admin)).$1, 404);
        final history =
            (await send('GET', '/DocumentReference/ahead/_history', admin)).$2;
        expect(history['entry'], hasLength(1));
      });
    }

    test("a new person's first upload still carries notes and staff record",
        () async {
      final (status, answer) = await send('POST', '/', free, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': note('first', author: freeId),
            'request': {'method': 'PUT', 'url': 'DocumentReference/first'},
          },
          {
            'resource': staff(freeId, freePerson),
            'request': {'method': 'PUT', 'url': 'Practitioner/$freeId'},
          },
        ],
      });
      expect(status, 200, reason: '$answer');
    });

    test(
        'one who adds people, or an administrator, does not take that id '
        'as their own either', () async {
      const leadPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000d';
      const bossPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000e';
      final lead = await person('lead', leadPerson);
      await db.customStatement(
        "UPDATE users SET can_add_people = 1 WHERE username = 'lead'",
      );
      final boss = await issueTestToken(db, username: 'boss', role: 'admin');
      await db.customStatement(
        "UPDATE users SET person_id = ? WHERE username = 'boss'",
        [bossPerson],
      );
      // Notes that came in ahead of each one's own staff record, too.
      for (final p in [leadPerson, bossPerson]) {
        final id = staffRecordIdOf(p);
        expect(
          await put(note('a$id', author: id, authenticator: id), relay),
          201,
        );
      }
      Future<int> bring(String token, String person) async => (await send(
            'PUT',
            '/Practitioner/${staffRecordIdOf(person)}',
            token,
            staff(staffRecordIdOf(person), person),
          ))
              .$1;
      expect(await bring(lead, leadPerson), 403);
      expect(await bring(boss, bossPerson), 403);
      // Nor at the id of the signer not yet here, with their own person id.
      for (final (token, p) in [(lead, leadPerson), (boss, bossPerson)]) {
        expect(
          (await send('PUT', '/Practitioner/$newId', token, staff(newId, p)))
              .$1,
          403,
        );
      }
      // The signer's own record, from an administrator: theirs to bring.
      expect(await bring(boss, newPerson), 201);
    });

    test('an administrator amends a note they signed themselves', () async {
      const bossPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000e';
      final boss = await issueTestToken(db, username: 'boss', role: 'admin');
      await db.customStatement(
        "UPDATE users SET person_id = ? WHERE username = 'boss'",
        [bossPerson],
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/${staffRecordIdOf(bossPerson)}',
          boss,
          staff(staffRecordIdOf(bossPerson), bossPerson),
        ))
            .$1,
        201,
      );
      final bossId = staffRecordIdOf(bossPerson);
      expect(await put(note('bn', author: bossId), boss), 201);
      expect(await put(amended('bn', 'Typo', author: bossId), boss), 200);
      // Someone else's stays theirs.
      expect(await put(amended('signed', 'Typo'), boss), 403);
    });

    test('a withdrawn note does not name a colleague as its signer', () async {
      final fresh = retracted('wn')
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
      expect(await put(fresh, me), 403);
      final draft = note('wd', docStatus: 'preliminary')
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
      expect(await put(draft, me), 201);
      final withdrawn = retracted('wd')
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
      expect(await put(withdrawn, me), 403);
      expect(await put(retracted('wd')..remove('authenticator'), me), 200);
    });

    test('a signed note has words: an empty content list is none', () async {
      expect(
        await put(note('empty')..['content'] = <Object>[], me),
        isNot(201),
      );
      expect((await send('GET', '/DocumentReference/empty', admin)).$1, 404);
    });

    test(
        'a staff record is not made at an id a note comes to name while '
        'the request is under way', () async {
      final atSave = holding.holdNextSaveOf(freeId, type: 'Practitioner');
      final taking = send(
        'PUT',
        '/Practitioner/$freeId',
        free,
        staff(freeId, freePerson),
      ).then((r) => r.$1);
      await atSave.timeout(const Duration(seconds: 20));
      expect(
        await put(note('ln', author: freeId, authenticator: freeId), relay),
        201,
      );
      holding.letGo();
      expect(await taking, anyOf(403, 409));
      expect((await send('GET', '/Practitioner/$freeId', admin)).$1, 404);
    });

    test('a draft another note replaces is not signed', () async {
      // Written by both; one replaces it with a note of their own.
      await db.saveResource(
        fhir.Resource.fromJson(
          note('both', docStatus: 'preliminary')
            ..['author'] = [
              {'reference': 'Practitioner/$meId'},
              {'reference': 'Practitioner/$themId'},
            ],
        ),
      );
      final replacing = note('repl', author: themId, docStatus: 'preliminary')
        ..['relatesTo'] = [
          {
            'code': 'replaces',
            'target': {'reference': 'DocumentReference/both'},
          },
        ];
      expect(await put(replacing, them), 201);
      final signing = note('both')
        ..['author'] = [
          {'reference': 'Practitioner/$meId'},
          {'reference': 'Practitioner/$themId'},
        ];
      expect(await put(signing, me), 403);
      expect((await held('both'))['docStatus'], 'preliminary');
      // The link gone, it is signed.
      expect(await delete('repl', them), anyOf(200, 204));
      expect(await put(signing, me), 200);
    });

    test('a note that adds to a draft does not stop its signing', () async {
      final adding = note('add', author: themId, docStatus: 'preliminary')
        ..['relatesTo'] = [
          {
            'code': 'appends',
            'target': {'reference': 'DocumentReference/draft'},
          },
        ];
      expect(await put(adding, them), 201);
      expect(await put(note('draft'), me), 200);
    });

    Map<String, dynamic> replacing(String id, String target, String author) =>
        note(id, author: author, docStatus: 'preliminary')
          ..['relatesTo'] = [
            {
              'code': 'replaces',
              'target': {'reference': 'DocumentReference/$target'},
            },
          ];

    test('a signed note is not written at an id another note replaces',
        () async {
      expect(await put(replacing('early', 'later', themId), them), 201);
      expect(await put(note('later'), me), 403);
      expect(await put(note('later', docStatus: 'preliminary'), me), 201);
    });

    Future<void> seedShared(String id) => db.saveResource(
          fhir.Resource.fromJson(
            note(id, docStatus: 'preliminary')
              ..['author'] = [
                {'reference': 'Practitioner/$meId'},
                {'reference': 'Practitioner/$themId'},
              ],
          ),
        );
    Map<String, dynamic> signedShared(String id) => note(id)
      ..['author'] = [
        {'reference': 'Practitioner/$meId'},
        {'reference': 'Practitioner/$themId'},
      ];

    // The draft is signed after the replacing write was allowed and before
    // it saved: the save asks again.
    test('a note does not come to replace a draft signed meanwhile (PATCH)',
        () async {
      await seedShared('sp');
      expect(
        await put(note('np', author: themId, docStatus: 'preliminary'), them),
        201,
      );
      final atSave = holding.holdNextSaveOf('np');
      final patching = send(
        'PATCH',
        '/DocumentReference/np',
        them,
        [
          {
            'op': 'add',
            'path': '/relatesTo',
            'value': [
              {
                'code': 'replaces',
                'target': {'reference': 'DocumentReference/sp'},
              },
            ],
          },
        ],
        'application/json-patch+json',
      ).then((r) => r.$1);
      await atSave.timeout(const Duration(seconds: 20));
      expect(await put(signedShared('sp'), me), 200);
      holding.letGo();
      expect(await patching, 403);
      expect((await held('np'))['relatesTo'], isNull);
    });

    test('a note does not come to replace a draft signed meanwhile (POST)',
        () async {
      await seedShared('so');
      final atSave = holding.holdNextTransaction();
      final posting = send(
        'POST',
        '/DocumentReference',
        them,
        replacing('ignored', 'so', themId),
      ).then((r) => r.$1);
      await atSave.timeout(const Duration(seconds: 20));
      expect(await put(signedShared('so'), me), 200);
      holding.letGo();
      expect(await posting, 403);
      final found = (await send(
        'GET',
        '/DocumentReference?relatesto=DocumentReference/so',
        admin,
      ))
          .$2;
      expect(found['entry'] ?? const <Object>[], isEmpty);
    });
  });

  // Grey 2026-12-29. An administrator approves a person on a phone by
  // their person id and never saw the id of their staff record: a
  // clinician made their own record at the id a colleague's had on another
  // server, before it came here, and was the signer of that colleague's
  // notes when they came (fifth review, 2026-12-29).
  group("a staff record's id is its person's id", () {
    const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
    const newId = '00000000-0000-4000-8000-00000000000c';
    // A colleague whose records are on another server, not here yet.
    const farPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000f';
    const farId = '00000000-0000-4000-8000-00000000000f';
    late String relay;
    late String newbie;

    Map<String, dynamic> staff(String id, List<String> people) => {
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            for (final p in people) {'system': personIdSystem, 'value': p},
          ],
        };

    Future<int> putStaff(String token, String id, List<String> people) async =>
        (await send('PUT', '/Practitioner/$id', token, staff(id, people))).$1;

    Future<List<String>> staffIds() async => [
          for (final e in ((await send('GET', '/Practitioner', admin))
                  .$2['entry'] as List? ??
              const <Object>[]))
            ((e as Map)['resource'] as Map)['id'] as String,
        ]..sort();

    setUp(() async {
      relay = await issueTestToken(
        db,
        username: 'ground',
        role: 'device',
        scopes: [deviceRecordsScope],
      );
      newbie = await person('newbie', newPerson);
    });

    test("no one makes their record at a colleague's staff id", () async {
      final boss = await issueTestToken(db, username: 'boss', role: 'admin');
      await db.customStatement(
        "UPDATE users SET person_id = ? WHERE username = 'boss'",
        ['urn:uuid:00000000-0000-4000-8000-00000000000e'],
      );
      for (final (who, token, people) in [
        ('a clinician', newbie, [newPerson]),
        (
          'an administrator',
          boss,
          ['urn:uuid:00000000-0000-4000-8000-00000000000e']
        ),
        ('an administrator, for someone', admin, [newPerson]),
        ('a server relaying records', relay, [newPerson]),
      ]) {
        expect(await putStaff(token, farId, people), 403, reason: who);
        final (status, answer) = await send('POST', '/', token, {
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': [
            {
              'resource': staff(farId, people),
              'request': {'method': 'PUT', 'url': 'Practitioner/$farId'},
            },
          ],
        });
        expect(status, 403, reason: '$who: $answer');
      }
      expect((await send('GET', '/Practitioner/$farId', admin)).$1, 404);
      // The colleague's notes come, then their record: theirs alone.
      expect(
        await put(note('far', author: farId, authenticator: farId), relay),
        201,
      );
      expect(await put(amended('far', 'Typo', author: farId), newbie), 403);
      expect(await putStaff(relay, farId, [farPerson]), 201);
      expect(await put(amended('far', 'Typo', author: farId), newbie), 403);
      final far = await person('far', farPerson);
      expect(await put(amended('far', 'Typo', author: farId), far), 200);
    });

    test('a record carries one person id, written in lower case', () async {
      expect(await putStaff(admin, newId, [newPerson, farPerson]), 403);
      expect(await putStaff(admin, newId, [newPerson.toUpperCase()]), 403);
      expect(
        await putStaff(admin, newId.toUpperCase(), [newPerson.toUpperCase()]),
        403,
      );
      expect(
        await putStaff(admin, newId, ['urn:uuid:${newId.toUpperCase()}']),
        403,
      );
      expect(await staffIds(), [meId, themId]);
      expect(await putStaff(admin, newId, [newPerson]), 201);
    });

    test('a staff record with no person id keeps any id', () async {
      expect(await putStaff(admin, 'visiting-surgeon', []), 201);
      expect(
        await putStaff(admin, 'visiting-surgeon', ['https://example.org/s/1']),
        200,
      );
      final (status, made) = await send(
        'POST',
        '/Practitioner',
        admin,
        staff('ignored', [])..remove('id'),
      );
      expect(status, 201);
      expect(made['id'], isNot(anyOf('ignored', isNull)));
    });

    test('a create is given the id, once', () async {
      final (status, made) = await send(
        'POST',
        '/Practitioner',
        newbie,
        staff('ignored', [newPerson]),
      );
      expect(status, 201, reason: '$made');
      expect(made['id'], newId);
      expect(
        (await send('POST', '/Practitioner', newbie, staff('x', [newPerson])))
            .$1,
        403,
      );
      // Nor once it is deleted: the id was theirs, and its history stays.
      expect((await send('DELETE', '/Practitioner/$newId', admin)).$1, 204);
      expect(
        (await send('POST', '/Practitioner', admin, staff('x', [newPerson])))
            .$1,
        403,
      );
      expect(await staffIds(), [meId, themId]);
    });

    test('a create in a transaction is given the id, and is named by it',
        () async {
      const temp = 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c99';
      final (status, answer) = await send('POST', '/', newbie, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'fullUrl': temp,
            'resource': staff('ignored', [newPerson])..remove('id'),
            'request': {'method': 'POST', 'url': 'Practitioner'},
          },
          {
            'resource': note('mine', author: 'ignored')
              ..['author'] = [
                {'reference': temp},
              ]
              ..['authenticator'] = {'reference': temp},
            'request': {'method': 'PUT', 'url': 'DocumentReference/mine'},
          },
        ],
      });
      expect(status, 200, reason: '$answer');
      expect((await send('GET', '/Practitioner/$newId', admin)).$1, 200);
      final held = (await send('GET', '/DocumentReference/mine', admin)).$2;
      expect(
        (held['authenticator'] as Map)['reference'],
        'Practitioner/$newId',
      );
    });

    test('a conditional update that matches nothing makes it at the id',
        () async {
      final (status, made) = await send(
        'PUT',
        '/Practitioner?identifier=$personIdSystem|$newPerson',
        newbie,
        staff('ignored', [newPerson])..remove('id'),
      );
      expect(status, 201, reason: '$made');
      expect(made['id'], newId);
    });

    test('a conditional update in a transaction makes it at the id', () async {
      final (status, answer) = await send('POST', '/', newbie, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': staff('ignored', [newPerson])..remove('id'),
            'request': {
              'method': 'PUT',
              'url': 'Practitioner?identifier=$personIdSystem|$newPerson',
            },
          },
        ],
      });
      expect(status, 200, reason: '$answer');
      expect(await staffIds(), [meId, themId, newId]);
    });

    test("two phones' records of one person are one record", () async {
      expect(await putStaff(newbie, newId, [newPerson]), 201);
      expect(
        (await send('PUT', '/Practitioner/$newId', newbie, {
          ...staff(newId, [newPerson]),
          'name': [
            {'text': 'New Person'},
          ],
        }))
            .$1,
        200,
      );
      expect(await staffIds(), [meId, themId, newId]);
    });
  });

  group('found by review, 2026-12-29 (fifth)', () {
    const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
    const bossPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000e';
    const newId = '00000000-0000-4000-8000-00000000000c';
    const bossId = '00000000-0000-4000-8000-00000000000e';
    late String relay;
    late String newbie;
    late String boss;

    Future<Map<String, dynamic>> held(String id) async =>
        (await send('GET', '/DocumentReference/$id', admin)).$2;

    Map<String, dynamic> staff(String id, String? person) => {
          'resourceType': 'Practitioner',
          'id': id,
          if (person != null)
            'identifier': [
              {'system': personIdSystem, 'value': person},
            ],
        };

    Map<String, dynamic> tagged(String code) => {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'meta',
              'valueMeta': {
                'tag': [
                  {'system': 'http://example.org/tags', 'code': code},
                ],
              },
            },
          ],
        };

    Map<String, dynamic> linked(
      Map<String, dynamic> n,
      String target, {
      String code = 'replaces',
    }) =>
        n
          ..['relatesTo'] = [
            {
              'code': code,
              'target': {'reference': target},
            },
          ];

    setUp(() async {
      relay = await issueTestToken(
        db,
        username: 'ground',
        role: 'device',
        scopes: [deviceRecordsScope],
      );
      newbie = await person('newbie', newPerson);
      boss = await issueTestToken(db, username: 'boss', role: 'admin');
      await db.customStatement(
        "UPDATE users SET person_id = ? WHERE username = 'boss'",
        [bossPerson],
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$bossId',
          boss,
          staff(bossId, bossPerson),
        ))
            .$1,
        201,
      );
    });

    // The replacing note went again in the same transaction, naming the
    // draft by a search: read before the search was resolved, it did not
    // say it replaced the draft.
    for (final replacingFirst in [true, false]) {
      test(
          'a transaction does not sign a draft another note replaces '
          '(that note ${replacingFirst ? 'first' : 'last'})', () async {
        Map<String, dynamic> y(String docStatus) =>
            note('gy', author: themId, docStatus: docStatus)
              ..['identifier'] = [
                {'system': 'urn:x', 'value': 'gy'},
              ];
        Map<String, dynamic> x(String target) => linked(
              note('gx', author: themId, docStatus: 'preliminary'),
              target,
            );
        expect(await put(y('preliminary'), them), 201);
        expect(await put(x('DocumentReference/gy'), them), 201);
        final entries = [
          {
            'resource': x('DocumentReference?identifier=urn:x|gy'),
            'request': {'method': 'PUT', 'url': 'DocumentReference/gx'},
          },
          {
            'resource': y('final'),
            'request': {'method': 'PUT', 'url': 'DocumentReference/gy'},
          },
        ];
        final (status, answer) = await send('POST', '/', them, {
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': replacingFirst ? entries : entries.reversed.toList(),
        });
        expect(status, isNot(200), reason: '$answer');
        expect((await held('gy'))['docStatus'], 'preliminary');
        // The link dropped in the same transaction, it is signed.
        final (freed, why) = await send('POST', '/', them, {
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': [
            {
              'resource': note('gx', author: themId, docStatus: 'preliminary'),
              'request': {'method': 'PUT', 'url': 'DocumentReference/gx'},
            },
            entries.last,
          ],
        });
        expect(freed, 200, reason: '$why');
      });
    }

    test(
        "a staff record that was no one's for a time is still its "
        "person's own", () async {
      // An administrator saves it without the person id, then with.
      expect(
        (await send('PUT', '/Practitioner/$meId', admin, staff(meId, null))).$1,
        200,
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$meId',
          admin,
          staff(meId, myPerson),
        ))
            .$1,
        200,
      );
      expect(await put(amended('signed', 'Typo'), me), 200);
      expect(await put(note('again'), me), 201);
      // One made before the person had an id, by one who adds people.
      final lead = await person(
        'lead',
        'urn:uuid:00000000-0000-4000-8000-00000000000d',
      );
      await db.customStatement(
        "UPDATE users SET can_add_people = 1 WHERE username = 'lead'",
      );
      expect(
        (await send('PUT', '/Practitioner/$newId', lead, staff(newId, null)))
            .$1,
        201,
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$newId',
          lead,
          staff(newId, newPerson),
        ))
            .$1,
        200,
      );
      expect(await put(note('npn', author: newId), newbie), 201);
      // No one's record is given another person's id, an administrator's
      // save or not: a staff record's id is its person's.
      expect(
        (await send(
          'PUT',
          '/Practitioner/$themId',
          admin,
          staff(themId, myPerson),
        ))
            .$1,
        403,
      );
      expect(await put(amended('theirs', 'Typo', author: themId), me), 403);
    });

    test(
        'one who adds people gives no person id to a staff record notes '
        'already name', () async {
      final lead = await person(
        'lead',
        'urn:uuid:00000000-0000-4000-8000-00000000000d',
      );
      await db.customStatement(
        "UPDATE users SET can_add_people = 1 WHERE username = 'lead'",
      );
      expect(
        (await send('PUT', '/Practitioner/$newId', admin, staff(newId, null)))
            .$1,
        201,
      );
      expect(
        await put(note('bn', author: newId, authenticator: newId), relay),
        201,
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$newId',
          lead,
          staff(newId, newPerson),
        ))
            .$1,
        403,
      );
    });

    test('an administrator withdraws a draft of their own as its author',
        () async {
      expect(
        await put(note('bd', author: bossId, docStatus: 'preliminary'), boss),
        201,
      );
      expect(
        await put(retracted('bd', author: bossId, words: 'Other words'), boss),
        200,
      );
      // Someone else's draft: status and reason only.
      expect(
        await put(
          retracted('theirDraft', author: themId, words: 'Other words')
            ..remove('authenticator'),
          boss,
        ),
        403,
      );
    });

    test('a note with labels is withdrawn without repeating them', () async {
      expect(
        (await send(
          'POST',
          r'/DocumentReference/signed/$meta-add',
          me,
          tagged('t'),
        ))
            .$1,
        200,
      );
      expect(await put(retracted('signed'), me), 200);
      expect(
        (await send(
          'POST',
          r'/DocumentReference/theirs/$meta-add',
          them,
          tagged('t'),
        ))
            .$1,
        200,
      );
      expect(await put(retracted('theirs', author: themId), admin), 200);
      // Its words still stay.
      expect(await put(note('ws'), me), 201);
      expect(await put(retracted('ws', words: 'Other'), me), 403);
    });

    test(
        "a draft an administrator withdraws stays its author's, whoever "
        'it named to sign', () async {
      final draft = note('ed', docStatus: 'preliminary')
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
      expect(await put(draft, me), 201);
      final withdrawn = retracted('ed')
        ..['authenticator'] = {'reference': 'Practitioner/$themId'};
      expect(await put(withdrawn, admin), 200);
      Future<int> label(String token) async => (await send(
            'POST',
            r'/DocumentReference/ed/$meta-add',
            token,
            tagged('x'),
          ))
              .$1;
      expect(await label(them), 403);
      expect(await label(me), 200);
    });

    test('a system scope is not an administrator: it withdraws no note',
        () async {
      final app = await issueTestToken(
        db,
        username: 'sysapp',
        scopes: ['system/*.cruds'],
      );
      expect(await put(retracted('theirs', author: themId), app), 403);
      expect(
        (await send(
          'POST',
          r'/DocumentReference/theirs/$meta-add',
          app,
          tagged('x'),
        ))
            .$1,
        403,
      );
      expect(await put(retracted('theirs', author: themId), admin), 200);
    });

    test(
        "an identifier beside a note's signer is one that staff record "
        'carries', () async {
      Map<String, dynamic> named(String id, String person) => note(id)
        ..['authenticator'] = {
          'reference': 'Practitioner/$meId',
          'identifier': {'system': personIdSystem, 'value': person},
        };
      expect(await put(named('idn', theirPerson), me), 403);
      expect(await put(named('idn', myPerson), me), 201);
    });

    // Checks no test caught when removed (fifth review).
    test('a replaced note is named without a version', () async {
      expect(
        await put(
          linked(
            note('rv', docStatus: 'preliminary'),
            'DocumentReference/draft/_history/1',
          ),
          me,
        ),
        403,
      );
    });

    test('a withdrawn note is not deleted, by its writer either', () async {
      expect(await put(retracted('signed'), me), 200);
      expect(await delete('signed', me), 403);
      expect(await put(retracted('draft')..remove('authenticator'), me), 200);
      expect(await delete('draft', me), 403);
    });

    test('a change gives one reason', () async {
      final two = amended('signed', 'Typo');
      (two['extension'] as List).add({
        'url': noteReasonUrl,
        'valueCodeableConcept': {'text': 'And another'},
      });
      expect(await put(two, me), 403);
    });

    test('their own staff record is named without a version', () async {
      final n = note('vr')
        ..['author'] = [
          {'reference': 'Practitioner/$meId/_history/1'},
        ]
        ..['authenticator'] = {'reference': 'Practitioner/$meId/_history/1'};
      expect(await put(n, me), 403);
    });

    test('a staff id notes name only as their signer is not taken', () async {
      expect(
        await put(note('so', author: themId, authenticator: newId), relay),
        201,
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$newId',
          newbie,
          staff(newId, newPerson),
        ))
            .$1,
        403,
      );
    });

    test('a withdrawn note is not replaced', () async {
      expect(await put(retracted('signed'), me), 200);
      expect(
        await put(
          linked(
            note('rw', docStatus: 'preliminary'),
            'DocumentReference/signed',
          ),
          me,
        ),
        403,
      );
    });
  });

  group('found by review, 2026-12-29 (sixth)', () {
    const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
    const newId = '00000000-0000-4000-8000-00000000000c';
    const leadPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000d';
    const leadId = '00000000-0000-4000-8000-00000000000d';
    const bossPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000e';
    const bossId = '00000000-0000-4000-8000-00000000000e';
    const farPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000f';
    const farId = '00000000-0000-4000-8000-00000000000f';
    const licence = {'system': 'https://example.org/licence', 'value': 'L-1'};
    late String relay;
    late String newbie;
    late String lead;
    late String boss;

    Map<String, dynamic> staff(
      String? id,
      String? person, {
      List<Map<String, dynamic>> more = const [],
      String? name,
    }) =>
        {
          'resourceType': 'Practitioner',
          if (id != null) 'id': id,
          if (person != null || more.isNotEmpty)
            'identifier': [
              if (person != null) {'system': personIdSystem, 'value': person},
              ...more,
            ],
          if (name != null)
            'name': [
              {'text': name},
            ],
        };

    Future<(int, Map<String, dynamic>)> putStaff(
      String token,
      Map<String, dynamic> body,
    ) =>
        send('PUT', '/Practitioner/${body['id']}', token, body);

    Future<(int, Map<String, dynamic>)> bundle(
      String token,
      String type,
      List<Map<String, dynamic>> entries,
    ) =>
        send('POST', '/', token, {
          'resourceType': 'Bundle',
          'type': type,
          'entry': entries,
        });

    Map<String, dynamic> posted(Map<String, dynamic> resource) => {
          'resource': resource,
          'request': {
            'method': 'POST',
            'url': resource['resourceType'] as String,
          },
        };

    Map<String, dynamic> putEntry(Map<String, dynamic> resource) => {
          'resource': resource,
          'request': {
            'method': 'PUT',
            'url': '${resource['resourceType']}/${resource['id']}',
          },
        };

    String why(Map<String, dynamic> answer) => jsonEncode(answer);

    // The answer of one entry of a batch.
    String entryStatus(Map<String, dynamic> answer, [int at = 0]) =>
        (((answer['entry'] as List)[at] as Map)['response'] as Map)['status']
            as String;

    Future<Map<String, dynamic>> heldStaff(String id) async =>
        (await send('GET', '/Practitioner/$id', admin)).$2;

    setUp(() async {
      relay = await issueTestToken(
        db,
        username: 'ground',
        role: 'device',
        scopes: [deviceRecordsScope],
      );
      newbie = await person('newbie', newPerson);
      lead = await person('lead', leadPerson);
      await db.customStatement(
        "UPDATE users SET can_add_people = 1 WHERE username = 'lead'",
      );
      boss = await person('boss', bossPerson, role: 'admin');
    });

    // The check read the body's id, which a POST need not carry, and an
    // administrator's or adder's create skipped it.
    test('a create does not take a staff id that notes already name', () async {
      for (final (who, token, person, id) in [
        ('a clinician', newbie, newPerson, newId),
        ('one who adds people', lead, leadPerson, leadId),
        ('an administrator', boss, bossPerson, bossId),
      ]) {
        expect(
          await put(note('ahead$id', author: id, authenticator: id), relay),
          201,
        );
        for (final body in [
          staff(null, person),
          staff('another', person),
          staff(id, person),
        ]) {
          final (status, answer) =
              await send('POST', '/Practitioner', token, body);
          expect(status, 403, reason: '$who, POST ${body['id']}');
          expect(why(answer), contains('Notes held here already name'));
        }
        final (inOne, answer) =
            await bundle(token, 'transaction', [posted(staff(null, person))]);
        expect(inOne, 403, reason: '$who, transaction: ${why(answer)}');
        final (_, each) =
            await bundle(token, 'batch', [posted(staff(null, person))]);
        expect(entryStatus(each), startsWith('403'), reason: '$who, batch');
        expect((await send('GET', '/Practitioner/$id', admin)).$1, 404);
        expect(
          await put(amended('ahead$id', 'Typo', author: id), token),
          403,
          reason: who,
        );
      }
    });

    // One who cannot read staff records learned from the answer whether
    // a colleague's record was kept.
    test('a create answers the same whether or not a record is kept', () async {
      final clerk = await person(
        'clerk',
        'urn:uuid:00000000-0000-4000-8000-0000000000c1',
        role: 'registration',
      );
      expect((await send('GET', '/Practitioner/$themId', clerk)).$1, 404);
      final held =
          await send('POST', '/Practitioner', clerk, staff(null, theirPerson));
      final absent =
          await send('POST', '/Practitioner', clerk, staff(null, farPerson));
      expect(held.$1, 403);
      expect(why(held.$2), why(absent.$2));
      expect((await send('DELETE', '/Practitioner/$themId', admin)).$1, 204);
      final gone =
          await send('POST', '/Practitioner', clerk, staff(null, theirPerson));
      expect(why(gone.$2), why(absent.$2));
      expect(absent.$1, 403);
      expect(gone.$1, 403);
      // By a PUT, a transaction and a batch too: kept (and deleted),
      // against never kept.
      expect((await putStaff(admin, staff(leadId, leadPerson))).$1, 201);
      Future<List<String>> answers(String id, String person) async => [
            why((await putStaff(clerk, staff(id, person))).$2),
            for (final type in ['transaction', 'batch'])
              for (final entry in [
                putEntry(staff(id, person)),
                posted(staff(null, person)),
              ])
                why((await bundle(clerk, type, [entry])).$2)
                    .replaceAll(id, 'ID'),
          ];
      final never = await answers(farId, farPerson);
      expect(never.join(), isNot(contains('kept')));
      expect(await answers(leadId, leadPerson), never);
      expect(await answers(themId, theirPerson), never);
      // Their own, kept already: told so.
      final own = await send(
        'POST',
        '/Practitioner',
        me,
        staff(null, myPerson),
      );
      expect(own.$1, 403);
      expect(why(own.$2), contains('one is kept at the id'));
    });

    // R4B http.html, conditional update: no match and an id the server
    // gives is an update at that id, the PUT its person could send.
    test('a conditional update that matches nothing is a PUT at the id',
        () async {
      expect((await putStaff(newbie, staff(newId, newPerson))).$1, 201);
      final (status, answer) = await send(
        'PUT',
        '/Practitioner?identifier=urn:x|nothing',
        newbie,
        staff(null, newPerson, name: 'New Person'),
      );
      expect(status, 200, reason: why(answer));
      expect(answer['id'], newId);
      final (inOne, _) = await bundle(newbie, 'transaction', [
        {
          'resource': staff(null, newPerson, name: 'N. Person'),
          'request': {
            'method': 'PUT',
            'url': 'Practitioner?identifier=urn:x|nothing',
          },
        },
      ]);
      expect(inOne, 200);
      expect(((await heldStaff(newId))['meta'] as Map)['versionId'], '3');
      // A colleague's is not theirs by this route either.
      expect(
        (await send(
          'PUT',
          '/Practitioner?identifier=urn:x|nothing',
          newbie,
          staff(null, theirPerson),
        ))
            .$1,
        403,
      );
    });

    // A person id is a urn:uuid, the usual fullUrl of the record that
    // carries it; every string equal to a POST entry's fullUrl was taken
    // for a link, Identifier.value too.
    test("a first upload whose fullUrl is the person id keeps that person's id",
        () async {
      final (status, answer) = await bundle(newbie, 'transaction', [
        {
          'fullUrl': newPerson,
          ...posted(staff(null, newPerson, more: [licence])),
        },
        putEntry(
          note('first', author: newId)
            ..['author'] = [
              {'reference': newPerson},
            ]
            ..['authenticator'] = {
              'reference': newPerson,
              'identifier': {'system': personIdSystem, 'value': newPerson},
            },
        ),
      ]);
      expect(status, 200, reason: why(answer));
      expect((await heldStaff(newId))['identifier'], [
        {'system': personIdSystem, 'value': newPerson},
        licence,
      ]);
      final first = (await send('GET', '/DocumentReference/first', admin)).$2;
      expect(first['author'], [
        {'reference': 'Practitioner/$newId'},
      ]);
      expect(first['authenticator'], {
        'reference': 'Practitioner/$newId',
        'identifier': {'system': personIdSystem, 'value': newPerson},
      });
      expect(
        await put(
          amended('first', 'Typo', author: newId)
            ..['authenticator'] = first['authenticator'],
          newbie,
        ),
        200,
      );
      // An administrator's, for a colleague not here yet.
      final (byAdmin, said) = await bundle(admin, 'transaction', [
        {'fullUrl': farPerson, ...posted(staff(null, farPerson))},
      ]);
      expect(byAdmin, 200, reason: why(said));
      expect((await heldStaff(farId))['identifier'], [
        {'system': personIdSystem, 'value': farPerson},
      ]);
    });

    // One who adds people made a colleague's record at their id with no
    // identifier, and the colleague could send nothing that made it
    // theirs.
    test("a record at their id that is no one's is theirs to put their id on",
        () async {
      expect((await putStaff(lead, staff(newId, null))).$1, 201);
      expect(await put(note('mine', author: newId), newbie), 403);
      final (created, answer) =
          await send('POST', '/Practitioner', newbie, staff(null, newPerson));
      expect(created, 403);
      expect(why(answer), contains('one is kept at the id'));
      // A colleague does not take it.
      expect((await putStaff(them, staff(newId, theirPerson))).$1, 403);
      expect((await putStaff(them, staff(newId, newPerson))).$1, 403);
      expect((await putStaff(newbie, staff(newId, newPerson))).$1, 200);
      expect(await put(note('mine', author: newId), newbie), 201);
    });

    test('nor when notes held here already name that record', () async {
      // An outside signer's record, here with no person id, and their
      // note: whose it is, is an administrator's to say.
      expect((await putStaff(relay, staff(newId, null))).$1, 201);
      expect(
        await put(note('theirs2', author: newId, authenticator: newId), relay),
        201,
      );
      final (status, answer) = await putStaff(newbie, staff(newId, newPerson));
      expect(status, 403);
      expect(why(answer), contains('Notes held here already name'));
      expect(await put(amended('theirs2', 'Typo', author: newId), newbie), 403);
      expect((await putStaff(admin, staff(newId, newPerson))).$1, 200);
      expect(await put(amended('theirs2', 'Typo', author: newId), newbie), 200);
    });

    // An administrator saved a person's record without their person id.
    test('a person puts their id back on their own record', () async {
      expect((await putStaff(admin, staff(meId, null, name: 'Me'))).$1, 200);
      // As it stands it is no one's: they sign nothing as it.
      expect(await put(amended('signed', 'Typo'), me), 403);
      expect(await put(note('more'), me), 403);
      expect((await putStaff(them, staff(meId, myPerson))).$1, 403);
      expect((await putStaff(me, staff(meId, myPerson, name: 'Me'))).$1, 200);
      expect(await put(amended('signed', 'Typo'), me), 200);
    });

    // Written straight to the store: no request stores these any more.
    test("a record that was ever someone else's is not theirs", () async {
      for (final p in [theirPerson, newPerson]) {
        await db.saveResource(
          fhir.Resource.fromJson(staff(newId, p)),
        );
      }
      expect(await put(note('mine', author: newId), newbie), 403);
      expect(
        (await putStaff(newbie, staff(newId, newPerson, name: 'N'))).$1,
        403,
      );
      await db.saveResource(fhir.Resource.fromJson(staff(newId, null)));
      expect((await putStaff(newbie, staff(newId, newPerson))).$1, 403);
    });

    // The signer's record later dropped an identifier a signed note had
    // beside its signer, and the signer could no longer change the note.
    test("a held note stays its signer's when their record changes", () async {
      expect(
        (await putStaff(me, staff(meId, myPerson, more: [licence]))).$1,
        200,
      );
      Map<String, dynamic> withLicence(Map<String, dynamic> n) => n
        ..['authenticator'] = {
          'reference': 'Practitioner/$meId',
          'identifier': licence,
        };
      for (final id in ['l1', 'l2', 'l3']) {
        expect(await put(withLicence(note(id)), me), 201);
      }
      expect((await putStaff(admin, staff(meId, myPerson))).$1, 200);
      expect(await put(withLicence(note('l1')), me), 200);
      expect(await put(withLicence(amended('l2', 'Typo')), me), 200);
      expect(await put(withLicence(retracted('l3')), me), 200);
      // Withdrawn, it is still theirs to label.
      expect(
        (await send('POST', r'/DocumentReference/l3/$meta-add', me, {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'meta',
              'valueMeta': {
                'tag': [
                  {'system': 'http://example.org/tags', 'code': 't'},
                ],
              },
            },
          ],
        }))
            .$1,
        200,
      );
      // A note written new names what the record carries now.
      expect(await put(withLicence(note('l4')), me), 403);
    });

    test("a held draft stays its author's when their record changes", () async {
      expect(
        (await putStaff(me, staff(meId, myPerson, more: [licence]))).$1,
        200,
      );
      Map<String, dynamic> mine(String id, {String words = 'Started'}) =>
          note(id, docStatus: 'preliminary', words: words)
            ..['author'] = [
              {'reference': 'Practitioner/$meId', 'identifier': licence},
            ];
      for (final id in ['d1', 'd2', 'd3', 'd4', 'd5', 'd6']) {
        expect(await put(mine(id), me), 201);
      }
      expect(
        await put(retracted('d5')..['author'] = mine('d5')['author'], me),
        200,
      );
      expect((await putStaff(admin, staff(meId, myPerson))).$1, 200);
      // Sent again unchanged, changed, deleted, its id used again,
      // replaced by another note of theirs, and labelled once withdrawn.
      expect(await put(mine('d1'), me), 200);
      // What is written now names what the record carries now.
      expect(await put(mine('d2', words: 'More'), me), 403);
      expect(
        await put(note('d2', docStatus: 'preliminary', words: 'More'), me),
        200,
      );
      expect(await delete('d3', me), 204);
      expect(await put(note('d3', docStatus: 'preliminary'), me), 201);
      expect(
        await put(
          note('d7', docStatus: 'preliminary')
            ..['relatesTo'] = [
              {
                'code': 'replaces',
                'target': {'reference': 'DocumentReference/d4'},
              },
            ],
          me,
        ),
        201,
      );
      expect(
        (await send('POST', r'/DocumentReference/d5/$meta-add', me, {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'meta',
              'valueMeta': {
                'tag': [
                  {'system': 'http://example.org/tags', 'code': 't'},
                ],
              },
            },
          ],
        }))
            .$1,
        200,
      );
      // An administrator's own draft is theirs as its author: they
      // change its words as they withdraw it, which they may not do to a
      // colleague's.
      expect(
        (await putStaff(boss, staff(bossId, bossPerson, more: [licence]))).$1,
        201,
      );
      expect(
        await put(
          note('bd', docStatus: 'preliminary', author: bossId)
            ..['author'] = [
              {'reference': 'Practitioner/$bossId', 'identifier': licence},
            ],
          boss,
        ),
        201,
      );
      expect((await putStaff(boss, staff(bossId, bossPerson))).$1, 200);
      expect(
        await put(retracted('bd', words: 'Not this', author: bossId), boss),
        200,
      );
      // A colleague gains nothing by it.
      expect(await delete('d6', them), 403);
      expect(await put(mine('d6', words: 'Theirs now'), them), 403);
    });

    test('an identifier beside the signer is one the record carries, whole',
        () async {
      expect(
        (await putStaff(
          me,
          staff(
            meId,
            myPerson,
            more: [
              licence,
              {'system': 'https://example.org/empty'},
            ],
          ),
        ))
            .$1,
        200,
      );
      Future<int> signedBeside(String id, Map<String, dynamic> beside) => put(
            note(id)
              ..['authenticator'] = {
                'reference': 'Practitioner/$meId',
                'identifier': beside,
              },
            me,
          );
      expect(await signedBeside('b1', licence), 201);
      expect(
        await signedBeside('b2', {'system': 'urn:other', 'value': 'L-1'}),
        403,
      );
      expect(
        await signedBeside('b3', {'system': 'https://example.org/empty'}),
        403,
      );
      expect(await signedBeside('b4', {'value': 'L-1'}), 403);
    });

    test("an identifier beside the signer is read from the Bundle's record",
        () async {
      Map<String, dynamic> first(String id) => note(id, author: newId)
        ..['authenticator'] = {
          'reference': 'Practitioner/$newId',
          'identifier': licence,
        };
      final (status, answer) = await bundle(newbie, 'transaction', [
        putEntry(first('n1')),
        putEntry(staff(newId, newPerson, more: [licence])),
      ]);
      expect(status, 200, reason: why(answer));
      // The record the Bundle leaves, not the one held.
      final (again, _) = await bundle(newbie, 'transaction', [
        putEntry(first('n2')),
        putEntry(staff(newId, newPerson)),
      ]);
      expect(again, 403);
    });

    test('a first upload goes in any order of its role, note and record',
        () async {
      Map<String, dynamic> role(String id, {String? code}) => {
            'resourceType': 'PractitionerRole',
            'id': id,
            'practitioner': {'reference': 'Practitioner/$newId'},
            if (code != null)
              'code': [
                {'text': code},
              ],
          };
      final (status, answer) = await bundle(newbie, 'transaction', [
        putEntry(role('nr')),
        putEntry(note('nn', author: newId)),
        putEntry(staff(newId, newPerson)),
      ]);
      expect(status, 200, reason: why(answer));
      // And is theirs afterwards.
      expect(
        (await send(
          'PUT',
          '/PractitionerRole/nr',
          newbie,
          role('nr', code: 'Nurse'),
        ))
            .$1,
        200,
      );
      // The role by POST and the record by PUT, in either order.
      const mixId = '00000000-0000-4000-8000-0000000000ab';
      final mix = await person('mix', 'urn:uuid:$mixId');
      final (mixed, mixSaid) = await bundle(mix, 'transaction', [
        posted(
          role('ignored')
            ..['practitioner'] = {'reference': 'Practitioner/$mixId'},
        ),
        putEntry(staff(mixId, 'urn:uuid:$mixId')),
      ]);
      expect(mixed, 200, reason: why(mixSaid));
      // By POST too, and a role on a colleague's record is not theirs.
      expect((await send('DELETE', '/PractitionerRole/nr', admin)).$1, 204);
      expect((await send('DELETE', '/Practitioner/$newId', admin)).$1, 204);
      const lateId = '00000000-0000-4000-8000-0000000000aa';
      final late = await person('late', 'urn:uuid:$lateId');
      final (posted2, said) = await bundle(late, 'transaction', [
        posted(
          role('ignored')
            ..['practitioner'] = {'reference': 'Practitioner/$lateId'},
        ),
        posted(staff(null, 'urn:uuid:$lateId')),
      ]);
      expect(posted2, 200, reason: why(said));
      final (other, _) = await bundle(late, 'transaction', [
        putEntry(
          role('nr2')..['practitioner'] = {'reference': 'Practitioner/$themId'},
        ),
        putEntry(staff(lateId, 'urn:uuid:$lateId', name: 'Late')),
      ]);
      expect(other, 403);
    });

    test("one who adds people brings in a signer's record, and edits one",
        () async {
      expect(
        await put(note('far', author: farId, authenticator: farId), relay),
        201,
      );
      // Never held: it comes in whole, its person id with it.
      expect((await putStaff(lead, staff(farId, farPerson))).$1, 201);
      // Held with no person id, and named by notes: its name is theirs
      // to change, its person id an administrator's to give.
      expect((await putStaff(relay, staff('visiting', null))).$1, 201);
      expect(
        await put(
          note('v1', author: 'visiting', authenticator: 'visiting'),
          relay,
        ),
        201,
      );
      expect(
        (await putStaff(lead, staff('visiting', null, name: 'Dr V'))).$1,
        200,
      );
    });

    test("a note that comes in withdrawn is its signer's, or its author's",
        () async {
      // Naming a signer: theirs.
      expect(
        await put(
          retracted('w1')
            ..['authenticator'] = {
              'reference': 'Practitioner/$themId',
            },
          relay,
        ),
        201,
      );
      // Naming none: its author's.
      expect(
        await put(retracted('w2')..remove('authenticator'), relay),
        201,
      );
      Map<String, dynamic> tag() => {
            'resourceType': 'Parameters',
            'parameter': [
              {
                'name': 'meta',
                'valueMeta': {
                  'tag': [
                    {'system': 'http://example.org/tags', 'code': 't'},
                  ],
                },
              },
            ],
          };
      Future<int> tagged(String id, String token) async => (await send(
            'POST',
            '/DocumentReference/$id/\$meta-add',
            token,
            tag(),
          ))
              .$1;
      expect(await tagged('w1', me), 403);
      expect(await tagged('w1', them), 200);
      expect(await tagged('w2', them), 403);
      expect(await tagged('w2', me), 200);
    });

    test('a note with a security label is withdrawn without repeating it',
        () async {
      expect(
        (await send(
          'POST',
          r'/DocumentReference/signed/$meta-add',
          me,
          {
            'resourceType': 'Parameters',
            'parameter': [
              {
                'name': 'meta',
                'valueMeta': {
                  'security': [
                    {
                      'system':
                          'http://terminology.hl7.org/CodeSystem/v3-Confidentiality',
                      'code': 'R',
                    },
                  ],
                },
              },
            ],
          },
        ))
            .$1,
        200,
      );
      expect(await put(retracted('signed'), me), 200);
    });

    test('a create sent twice is conditional, or it is refused', () async {
      Map<String, dynamic> create({required bool conditional}) => {
            'resource': staff(null, newPerson),
            'request': {
              'method': 'POST',
              'url': 'Practitioner',
              if (conditional)
                'ifNoneExist': 'identifier=$personIdSystem|$newPerson',
            },
          };
      for (final (conditional, second) in [(true, 200), (false, 403)]) {
        final entry = create(conditional: conditional);
        if (conditional) {
          expect((await bundle(newbie, 'transaction', [entry])).$1, 200);
        }
        expect(
          (await bundle(newbie, 'transaction', [entry])).$1,
          second,
          reason: 'conditional: $conditional',
        );
      }
      expect(
        ((await heldStaff(newId))['meta'] as Map)['versionId'],
        '1',
      );
    });

    test('a batch create is given the id of its person', () async {
      final (status, answer) =
          await bundle(newbie, 'batch', [posted(staff(null, newPerson))]);
      expect(status, 200, reason: why(answer));
      expect(entryStatus(answer), startsWith('201'));
      expect((await send('GET', '/Practitioner/$newId', admin)).$1, 200);
    });

    test(
        'with authentication off the id of a staff record is still its '
        "person's", () async {
      final off = await createTestServer(devMode: true);
      addTearDown(off.db.close);
      Future<int> sendOff(String method, String path, Object body) async =>
          (await off.handler(
            testRequest(
              method,
              path,
              body: jsonEncode(body),
              headers: {'content-type': 'application/fhir+json'},
            ),
          ))
              .statusCode;
      expect(
        await sendOff('PUT', '/Practitioner/x1', staff('x1', newPerson)),
        403,
      );
      expect(
        await sendOff('PUT', '/Practitioner/$newId', staff(newId, newPerson)),
        201,
      );
    });

    // No one is signed in there, so no one is a draft's author: the rule
    // on deleting one is not asked (request_authorization.dart,
    // deleteRefusal). A signed note is still never deleted.
    test('with authentication off a draft is deleted, a signed note is not',
        () async {
      final off = await createTestServer(devMode: true);
      addTearDown(off.db.close);
      for (final n in [note('d1', docStatus: 'preliminary'), note('s1')]) {
        await off.db.saveResource(fhir.Resource.fromJson(n));
      }
      Future<int> deleteOff(String id) async => (await off.handler(
            testRequest('DELETE', '/DocumentReference/$id'),
          ))
              .statusCode;
      expect(await deleteOff('d1'), 204);
      expect(await deleteOff('s1'), 403);
    });
  });

  // Review 2026-12-28: the dev-mode caller was known by its username and
  // id, which an app registered as "dev-mode" has too.
  test('authentication is off only where the server says so', () {
    Principal? caller(Map<String, Object> context) => Principal.of(
          Request('GET', Uri.parse('http://localhost/Patient'))
              .change(context: context),
        );
    const named = <String, dynamic>{
      'username': 'dev-mode',
      'role': 'admin',
      'scopes': ['system/*.*'],
    };
    expect(caller({'auth_user': named})!.authenticationOff, isFalse);
    expect(
      caller({
        'auth_user': {...named, authenticationOffKey: true},
      })!
          .authenticationOff,
      isFalse,
    );
    expect(
      caller({'auth_user': named, authenticationOffKey: true})!
          .authenticationOff,
      isTrue,
    );
  });
}

/// A store that can hold one save of a note until the test lets it go:
/// the request has read the note and been allowed, and has not written.
class _HoldingDb extends FhirAntDb {
  _HoldingDb(super.e);

  String? _id;
  String _type = 'DocumentReference';
  late Completer<void> _reached;
  late Completer<void> _go;

  /// Holds the next save of DocumentReference/[id]; completes when a
  /// request has reached it.
  Future<void> holdNextSaveOf(String id, {String type = 'DocumentReference'}) {
    _id = id;
    _type = type;
    _go = Completer<void>();
    return (_reached = Completer<void>()).future;
  }

  void letGo() => _go.complete();

  String? _readId;
  int _readsLeft = 0;

  /// Holds the request after the [number]th read of DocumentReference/[id]
  /// from now; completes when a request has reached it.
  Future<void> holdAfterRead(String id, int number) {
    _readId = id;
    _readsLeft = number;
    _go = Completer<void>();
    return (_reached = Completer<void>()).future;
  }

  /// Holds no read.
  void holdNoRead() => _readId = null;

  @override
  Future<fhir.Resource?> getResource(
    R4ResourceType resourceType,
    String id,
  ) async {
    final read = await super.getResource(resourceType, id);
    // Not a read inside a transaction: nothing else writes while one is
    // open, so there is no "meanwhile" to stage there.
    if (Zone.current[#inTransaction] != true &&
        _readId == id &&
        resourceType == R4ResourceType.DocumentReference &&
        --_readsLeft == 0) {
      _readId = null;
      _reached.complete();
      await _go.future;
    }
    return read;
  }

  bool _holdTransaction = false;

  /// Holds the next transaction before it opens; completes when a request
  /// has reached it.
  Future<void> holdNextTransaction() {
    _holdTransaction = true;
    _go = Completer<void>();
    return (_reached = Completer<void>()).future;
  }

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    if (_holdTransaction && Zone.current[#inTransaction] != true) {
      _holdTransaction = false;
      _reached.complete();
      await _go.future;
    }
    return runZoned(
      () => super.transaction(action, requireNew: requireNew),
      zoneValues: {#inTransaction: true},
    );
  }

  Future<void> _hold(fhir.Resource resource) async {
    if (_id == null ||
        resource.resourceTypeString != _type ||
        resource.id?.valueString != _id) {
      return;
    }
    _id = null;
    _reached.complete();
    await _go.future;
  }

  @override
  Future<fhir.Resource> saveResourceIfStill(
    fhir.Resource resource, {
    required String? judged,
    String? ifMatchVersion,
    bool mergeTags = true,
    Future<void> Function()? stillAllowed,
  }) async {
    await _hold(resource);
    return super.saveResourceIfStill(
      resource,
      judged: judged,
      ifMatchVersion: ifMatchVersion,
      mergeTags: mergeTags,
      stillAllowed: stillAllowed,
    );
  }

  @override
  Future<fhir.Resource> saveResource(
    fhir.Resource resource, {
    String? ifMatchVersion,
    bool mergeTags = true,
    bool asServer = false,
  }) async {
    await _hold(resource);
    return super.saveResource(
      resource,
      ifMatchVersion: ifMatchVersion,
      mergeTags: mergeTags,
      asServer: asServer,
    );
  }
}
