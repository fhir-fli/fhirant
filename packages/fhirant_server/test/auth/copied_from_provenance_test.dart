import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir show Resource;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// The one Provenance a clinician saves: when they sign their own note,
/// the record of the notes they copied text from (request_authorization
/// .dart, _copiedFromRefusal; Grey 2026-12-27; Tsou et al. 2017, PMID
/// 28074211, recommendation 2).
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String nurse;
  late String admin;
  late String clerk;
  const nursePerson = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
  const otherPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000b';
  // Their staff records' ids: their person ids (staffRecordIdOf).
  const meId = '00000000-0000-4000-8000-00000000000a';
  const themId = '00000000-0000-4000-8000-00000000000b';
  const nbId = '00000000-0000-4000-8000-00000000000c';
  const participantType =
      'http://terminology.hl7.org/CodeSystem/provenance-participant-type';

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
    Map<String, dynamic>? body,
  ]) async {
    final r = await handler(
      testRequest(
        method,
        path,
        body: body == null ? null : jsonEncode(body),
        headers: {'content-type': 'application/fhir+json'},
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
    String? id, {
    String? patient = 'p1',
    String docStatus = 'final',
    String status = 'current',
    String? author = meId,
    String? authenticator,
  }) =>
      {
        'resourceType': 'DocumentReference',
        if (id != null) 'id': id,
        'status': status,
        'docStatus': docStatus,
        if (patient != null) 'subject': {'reference': 'Patient/$patient'},
        if (author != null)
          'author': [
            {'reference': 'Practitioner/$author'},
          ],
        // A signed note names its signer; here the author unless told.
        if (authenticator != null ||
            (author != null && docStatus != 'preliminary'))
          'authenticator': {
            'reference': 'Practitioner/${authenticator ?? author}',
          },
        'content': [
          {
            'attachment': {
              'contentType': 'text/plain',
              'data': base64Encode(utf8.encode('Progress note')),
            },
          },
        ],
      };

  Map<String, dynamic> agent({
    String who = meId,
    String? type = 'author',
    String? onBehalfOf,
  }) =>
      {
        if (type != null)
          'type': {
            'coding': [
              {'system': participantType, 'code': type},
            ],
          },
        'who': {'reference': 'Practitioner/$who'},
        if (onBehalfOf != null)
          'onBehalfOf': {'reference': 'Practitioner/$onBehalfOf'},
      };

  Map<String, dynamic> entity(
    String what, {
    String role = 'quotation',
    bool withAgent = false,
  }) =>
      {
        'role': role,
        'what': {'reference': what},
        if (withAgent) 'agent': [agent(who: themId)],
      };

  Map<String, dynamic> copiedFrom({
    List<String> targets = const ['DocumentReference/mine'],
    List<Map<String, dynamic>>? agents,
    List<Map<String, dynamic>>? entities,
    String? signedBy,
    String recorded = '2026-12-27T10:00:00Z',
  }) =>
      {
        'resourceType': 'Provenance',
        'target': [
          for (final t in targets) {'reference': t},
        ],
        'recorded': recorded,
        'agent': agents ?? [agent()],
        if (signedBy != null)
          'signature': [
            {
              'type': [
                {
                  'system': 'urn:iso-astm:E1762-95:2013',
                  'code': '1.2.840.10065.1.12.1.1',
                },
              ],
              'when': '2026-12-27T10:00:00Z',
              'who': {'reference': 'Practitioner/$signedBy'},
            },
          ],
        'entity': entities ?? [entity('DocumentReference/src')],
      };

  Future<int> create(Map<String, dynamic> body, [String? token]) async =>
      (await send('POST', '/Provenance', token ?? nurse, body)).$1;

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    nurse = await person('nurse', nursePerson);
    final other = await person('other', otherPerson);
    admin = await issueTestToken(db, username: 'admin', role: 'admin');
    clerk = await issueTestToken(db, username: 'clerk', role: 'registration');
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
    Map<String, dynamic> practitioner(String id, String personId) => {
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            {'system': personIdSystem, 'value': personId},
          ],
        };
    expect(
      (await send(
        'PUT',
        '/Practitioner/$meId',
        nurse,
        practitioner(meId, nursePerson),
      ))
          .$1,
      201,
    );
    expect(
      (await send(
        'PUT',
        '/Practitioner/$themId',
        other,
        practitioner(themId, otherPerson),
      ))
          .$1,
      201,
    );
    for (final (id, body) in [
      ('mine', note('mine')),
      ('src', note('src', author: themId)),
      ('theirs', note('theirs', author: themId)),
      ('draft', note('draft', docStatus: 'preliminary')),
      // Marked entered in error the way the note rule asks: status and
      // docStatus both (_noteRefusal).
      // Each with its reason, as the note rule asks of anyone.
      (
        'wrong',
        {
          ...note(
            'wrong',
            status: 'entered-in-error',
            docStatus: 'entered-in-error',
          ),
          'extension': [
            {
              'url': noteReasonUrl,
              'valueCodeableConcept': {'text': 'Wrong patient'},
            },
          ],
        },
      ),
      (
        'amended',
        {
          ...note('amended', docStatus: 'amended'),
          'extension': [
            {
              'url': noteReasonUrl,
              'valueCodeableConcept': {'text': 'Dose corrected'},
            },
          ],
        },
      ),
      ('signedForMe', note('signedForMe', author: themId, authenticator: meId)),
      ('elsewhere', note('elsewhere', patient: 'p2', author: themId)),
      ('mineOnP2', note('mineOnP2', patient: 'p2')),
      ('noSubject', note('noSubject', patient: null)),
    ]) {
      // Held already, as a sync or a restore brings notes in: over HTTP a
      // person writes only their own (signed_note_rule_test.dart).
      expect(body['id'], id);
      await db.saveResource(fhir.Resource.fromJson(body));
    }
  });

  tearDown(() async => db.close());

  group('found by review, 2026-12-27', () {
    test('a target is named', () async {
      // With no target there is no patient to match, and a source about no
      // one matched that.
      expect(
        await create(
          copiedFrom(
            targets: [],
            entities: [entity('DocumentReference/noSubject')],
          ),
        ),
        403,
      );
    });

    test('a note on another server, or a malformed path, is not ours',
        () async {
      expect(
        await create(
          copiedFrom(
            targets: ['https://other.example/fhir/DocumentReference/mine'],
          ),
        ),
        403,
      );
      expect(
        await create(copiedFrom(targets: ['Patient/DocumentReference/mine'])),
        403,
      );
      expect(
        await create(
          copiedFrom(
            agents: [
              {
                ...agent(),
                'who': {
                  'reference': 'https://other.example/fhir/Practitioner/$meId',
                },
              },
            ],
          ),
        ),
        403,
      );
    });

    test('no reference names a version: each server numbers its own', () async {
      // A phone's version 2 is another version on the main server
      // (second review, 2026-12-27).
      expect(
        await create(
          copiedFrom(targets: ['DocumentReference/mine/_history/1']),
        ),
        403,
      );
      expect(
        await create(
          copiedFrom(entities: [entity('DocumentReference/src/_history/1')]),
        ),
        403,
      );
      expect(
        await create(
          copiedFrom(
            agents: [
              {
                ...agent(),
                'who': {'reference': 'Practitioner/$meId/_history/1'},
              },
            ],
          ),
        ),
        403,
      );
    });

    test('meta.source or another extension changed is a change', () async {
      final (status, body) =
          await send('POST', '/Provenance', nurse, copiedFrom());
      expect(status, 201);
      final id = body['id'] as String;
      expect(
        (await send('PUT', '/Provenance/$id', nurse, {
          ...copiedFrom(),
          'id': id,
          'meta': {'source': 'http://example.org/elsewhere'},
        }))
            .$1,
        403,
      );
      expect(
        (await send('PUT', '/Provenance/$id', nurse, {
          ...copiedFrom(),
          'id': id,
          'meta': {
            'extension': [
              {'url': 'http://example.org/mark', 'valueString': 'x'},
            ],
          },
        }))
            .$1,
        403,
      );
    });

    test("a new person's first upload, the record before their staff record",
        () async {
      const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
      final newbie = await person('newbie', newPerson);
      final bundle = {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'fullUrl': 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c94',
            'resource': copiedFrom(
              targets: ['urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c95'],
              agents: [agent(who: nbId)],
            ),
            'request': {'method': 'POST', 'url': 'Provenance'},
          },
          {
            'fullUrl': 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c95',
            'resource': note(null, author: nbId),
            'request': {'method': 'POST', 'url': 'DocumentReference'},
          },
          {
            'resource': {
              'resourceType': 'Practitioner',
              'id': nbId,
              'identifier': [
                {'system': personIdSystem, 'value': newPerson},
              ],
            },
            'request': {'method': 'PUT', 'url': 'Practitioner/$nbId'},
          },
        ],
      };
      expect((await send('POST', '/', newbie, bundle)).$1, 200);
    });

    test('a note PUT at a slash-led URL in the same Bundle is read', () async {
      final bundle = {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': copiedFrom(targets: ['DocumentReference/fresh']),
            'request': {'method': 'POST', 'url': 'Provenance'},
          },
          {
            'resource': note('fresh'),
            'request': {'method': 'PUT', 'url': '/DocumentReference/fresh/'},
          },
        ],
      };
      expect((await send('POST', '/', nurse, bundle)).$1, 200);
    });

    test('a source version not held here is refused', () async {
      expect(
        await create(
          copiedFrom(entities: [entity('DocumentReference/src/_history/999')]),
        ),
        403,
      );
    });

    test('targets about two patients, or about no one, are refused', () async {
      expect(
        await create(
          copiedFrom(
            targets: ['DocumentReference/mine', 'DocumentReference/mineOnP2'],
          ),
        ),
        403,
      );
      expect(
        await create(copiedFrom(targets: ['DocumentReference/noSubject'])),
        403,
      );
    });

    test('the agent type is from provenance-participant-type', () async {
      expect(
        await create(
          copiedFrom(
            agents: [
              {
                ...agent(),
                'type': {
                  'coding': [
                    {'system': 'http://example.org/types', 'code': 'author'},
                  ],
                },
              },
            ],
          ),
        ),
        403,
      );
    });

    test("a signature is the signer's own", () async {
      expect(await create(copiedFrom(signedBy: meId)), 201);
      expect(await create(copiedFrom(signedBy: themId)), 403);
    });

    // Review 2026-12-30: the check was skipped for the record being
    // written when it was skipped for notes held already.
    test("no colleague's identifier sits beside the agent or the signer",
        () async {
      const mine = {'system': 'urn:ietf:rfc:3986', 'value': nursePerson};
      const theirs = {'system': 'urn:ietf:rfc:3986', 'value': otherPerson};
      Map<String, dynamic> beside(
        Map<String, dynamic> agentId,
        Map<String, dynamic> signerId,
      ) {
        final body = copiedFrom(
          agents: [
            {
              ...agent(),
              'who': {'reference': 'Practitioner/$meId', 'identifier': agentId},
            },
          ],
          signedBy: meId,
        );
        ((body['signature'] as List).single as Map<String, dynamic>)['who'] = {
          'reference': 'Practitioner/$meId',
          'identifier': signerId,
        };
        return body;
      }

      expect(await create(beside(theirs, mine)), 403);
      expect(await create(beside(mine, theirs)), 403);
      expect(await create(beside(mine, mine)), 201);
    });

    // The target note is held: whose it is, its reference says.
    test('a target note keeps its signer when their record changes', () async {
      const licence = {'system': 'https://example.org/licence', 'value': 'L-1'};
      Map<String, dynamic> staff({required bool licensed}) => {
            'resourceType': 'Practitioner',
            'id': meId,
            'identifier': [
              {'system': personIdSystem, 'value': nursePerson},
              if (licensed) licence,
            ],
          };
      expect(
        (await send('PUT', '/Practitioner/$meId', nurse, staff(licensed: true)))
            .$1,
        200,
      );
      expect(
        (await send(
          'PUT',
          '/DocumentReference/lic',
          nurse,
          note('lic')
            ..['author'] = [
              {'reference': 'Practitioner/$meId', 'identifier': licence},
            ]
            ..['authenticator'] = {
              'reference': 'Practitioner/$meId',
              'identifier': licence,
            },
        ))
            .$1,
        201,
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$meId',
          admin,
          staff(licensed: false),
        ))
            .$1,
        200,
      );
      expect(
        await create(copiedFrom(targets: ['DocumentReference/lic'])),
        201,
      );
    });

    test('a PUT makes a new one, as a phone sends it up', () async {
      expect(
        (await send('PUT', '/Provenance/fromPhone', nurse, {
          ...copiedFrom(),
          'id': 'fromPhone',
        }))
            .$1,
        201,
      );
      expect(
        (await send('PUT', '/Provenance/notMine', nurse, {
          ...copiedFrom(targets: ['DocumentReference/theirs']),
          'id': 'notMine',
        }))
            .$1,
        403,
      );
    });

    test('one held is sent again unchanged, never changed or relabelled',
        () async {
      final (status, body) =
          await send('POST', '/Provenance', nurse, copiedFrom());
      expect(status, 201);
      final id = body['id'] as String;
      expect(
        (await send('PUT', '/Provenance/$id', nurse, {
          ...copiedFrom(),
          'id': id,
        }))
            .$1,
        200,
      );
      expect(
        (await send('PUT', '/Provenance/$id', nurse, {
          ...copiedFrom(recorded: '2026-12-27T11:00:00Z'),
          'id': id,
        }))
            .$1,
        403,
      );
      expect(
        (await send('POST', '/Provenance/$id/\$meta-add', nurse, {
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
        }))
            .$1,
        403,
      );
      expect((await send('DELETE', '/Provenance/$id', nurse)).$1, 403);
      expect(
        (await send('PUT', '/Provenance/$id', admin, {
          ...copiedFrom(),
          'id': id,
        }))
            .$1,
        200,
      );
    });

    test('a deleted one is not made again', () async {
      final (status, body) =
          await send('POST', '/Provenance', nurse, copiedFrom());
      expect(status, 201);
      final id = body['id'] as String;
      expect(
        (await send('DELETE', '/Provenance/$id', admin)).$1,
        anyOf(200, 204),
      );
      expect(
        (await send('PUT', '/Provenance/$id', nurse, {
          ...copiedFrom(),
          'id': id,
        }))
            .$1,
        403,
      );
    });

    test('a conditional create that matches writes no note to point at',
        () async {
      expect(
        (await send('PUT', '/DocumentReference/held', nurse, {
          ...note('held', docStatus: 'preliminary'),
          'identifier': [
            {'system': 'http://example.org/notes', 'value': 'n1'},
          ],
        }))
            .$1,
        201,
      );
      final bundle = {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'fullUrl': 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c92',
            'resource': copiedFrom(
              targets: ['urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c93'],
            ),
            'request': {'method': 'POST', 'url': 'Provenance'},
          },
          {
            'fullUrl': 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c93',
            'resource': {
              ...note(null),
              'identifier': [
                {'system': 'http://example.org/notes', 'value': 'n1'},
              ],
            },
            'request': {
              'method': 'POST',
              'url': 'DocumentReference',
              'ifNoneExist': 'identifier=http://example.org/notes|n1',
            },
          },
        ],
      };
      expect((await send('POST', '/', nurse, bundle)).$1, 403);
    });
  });

  group('a clinician signing their own note', () {
    test('saves the record of the notes they copied from', () async {
      expect(await create(copiedFrom()), 201);
    });

    test('on an amended note, or one they authenticated', () async {
      expect(
        await create(copiedFrom(targets: ['DocumentReference/amended'])),
        201,
      );
      expect(
        await create(copiedFrom(targets: ['DocumentReference/signedForMe'])),
        201,
      );
    });
  });

  group('the target', () {
    test("is no one else's note", () async {
      expect(
        await create(copiedFrom(targets: ['DocumentReference/theirs'])),
        403,
      );
    });

    test('is signed, not a draft or entered in error', () async {
      expect(
        await create(copiedFrom(targets: ['DocumentReference/draft'])),
        403,
      );
      expect(
        await create(copiedFrom(targets: ['DocumentReference/wrong'])),
        403,
      );
    });

    test('is a note that exists', () async {
      expect(
        await create(copiedFrom(targets: ['DocumentReference/none'])),
        403,
      );
      expect(await create(copiedFrom(targets: ['Patient/p1'])), 403);
    });
  });

  group('the agent', () {
    test('is the signer alone, as author, for no one else', () async {
      expect(await create(copiedFrom(agents: [agent(who: themId)])), 403);
      expect(
        await create(copiedFrom(agents: [agent(), agent(who: themId)])),
        403,
      );
      expect(
        await create(copiedFrom(agents: [agent(onBehalfOf: themId)])),
        403,
      );
      expect(await create(copiedFrom(agents: [agent(type: null)])), 403);
      expect(await create(copiedFrom(agents: [agent(type: 'verifier')])), 403);
    });
  });

  group('the sources', () {
    test('are quotations', () async {
      expect(
        await create(
          copiedFrom(
            entities: [entity('DocumentReference/src', role: 'source')],
          ),
        ),
        403,
      );
    });

    test('are notes about the same patient', () async {
      expect(
        await create(
          copiedFrom(entities: [entity('DocumentReference/elsewhere')]),
        ),
        403,
      );
      expect(
        await create(copiedFrom(entities: [entity('Observation/o1')])),
        403,
      );
      expect(
        await create(copiedFrom(entities: [entity('DocumentReference/none')])),
        403,
      );
    });

    test('are named, and carry no agents of their own', () async {
      expect(await create(copiedFrom(entities: [])), 403);
      expect(
        await create(
          copiedFrom(
            entities: [entity('DocumentReference/src', withAgent: true)],
          ),
        ),
        403,
      );
    });
  });

  group('what stays', () {
    test('registration saves none; the administrator any', () async {
      expect(await create(copiedFrom(), clerk), 403);
      expect(
        await create(copiedFrom(targets: ['DocumentReference/theirs']), admin),
        201,
      );
    });
  });

  group('in one transaction with the note', () {
    Map<String, dynamic> transaction(Map<String, dynamic> signed) => {
          'resourceType': 'Bundle',
          'type': 'transaction',
          // The record before the note it points to: the outcome does not
          // depend on the order (R4B http.html).
          'entry': [
            {
              'fullUrl': 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c90',
              'resource': copiedFrom(
                targets: ['urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c91'],
              ),
              'request': {'method': 'POST', 'url': 'Provenance'},
            },
            {
              'fullUrl': 'urn:uuid:7d0f3c2a-1b4e-4f6a-9c8d-2e5f6a7b8c91',
              'resource': signed,
              'request': {'method': 'POST', 'url': 'DocumentReference'},
            },
          ],
        };

    test('is saved with the note it points to', () async {
      expect((await send('POST', '/', nurse, transaction(note(null)))).$1, 200);
    });

    test('is refused when that note is a draft', () async {
      expect(
        (await send(
          'POST',
          '/',
          nurse,
          transaction(note(null, docStatus: 'preliminary')),
        ))
            .$1,
        403,
      );
    });
  });
}
