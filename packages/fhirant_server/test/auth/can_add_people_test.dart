import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart' show accessTokenType;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// A person who may add people writes other people's staff records, as a
/// phone's person who can add people and set PINs does there (Grey
/// 2026-12-26). Only an administrator gives it, and a token cannot.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String admin;
  late String lead;
  late String nurse;
  const leadPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
  const nursePerson = 'urn:uuid:00000000-0000-4000-8000-00000000000b';
  const newPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
  // Their staff records' ids: their person ids (staffRecordIdOf).
  const nurseId = '00000000-0000-4000-8000-00000000000b';
  const newId = '00000000-0000-4000-8000-00000000000c';

  Future<int> accountOf(String username) async =>
      (await db.getUserByUsername(username))!.id;

  Future<String> person(String username, String personId) async {
    await issueTestToken(db, username: username);
    await db.customStatement(
      'UPDATE users SET person_id = ? WHERE id = ?',
      [personId, await accountOf(username)],
    );
    return issueTestToken(db, username: username);
  }

  Future<(int, Map<String, dynamic>)> send(
    String method,
    String path,
    String token, [
    Map<String, dynamic>? body,
    String contentType = 'application/fhir+json',
    String? raw,
  ]) async {
    final r = await handler(
      testRequest(
        method,
        path,
        body: raw ?? (body == null ? null : jsonEncode(body)),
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

  Future<(int, Map<String, dynamic>)> setCanAddPeople(
    String token,
    Object? body, {
    String user = 'lead',
  }) async =>
      send(
        'PUT',
        '/admin/users/${await accountOf(user)}/can-add-people',
        token,
        body is Map<String, dynamic> ? body : {'can_add_people': body},
        'application/json',
      );

  Map<String, dynamic> practitioner(String id, List<String> people) => {
        'resourceType': 'Practitioner',
        'id': id,
        'identifier': [
          for (final p in people) {'system': personIdSystem, 'value': p},
        ],
      };

  Map<String, dynamic> role(String id, String practitionerId) => {
        'resourceType': 'PractitionerRole',
        'id': id,
        'practitioner': {'reference': 'Practitioner/$practitionerId'},
      };

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    admin = await issueTestToken(db, username: 'admin', role: 'admin');
    lead = await person('lead', leadPerson);
    nurse = await person('nurse', nursePerson);
  });

  tearDown(() async => db.close());

  group('the switch', () {
    test('is off for a new account and shown in the account list', () async {
      final (status, body) = await send(
        'GET',
        '/admin/users',
        admin,
        null,
        'application/json',
      );
      expect(status, 200);
      final users = (body['users'] ?? body['accounts']) as List? ?? [];
      final row = users.cast<Map<String, dynamic>>().firstWhere(
            (u) => u['username'] == 'lead',
          );
      expect(row['can_add_people'], isFalse);
    });

    test('only an administrator turns it on or off', () async {
      expect((await setCanAddPeople(nurse, true)).$1, 403);
      expect((await setCanAddPeople(lead, true)).$1, 403);
      expect((await db.getUserByUsername('lead'))!.canAddPeople, isFalse);
      final (status, body) = await setCanAddPeople(admin, true);
      expect(status, 200, reason: '$body');
      expect(body['can_add_people'], isTrue);
      expect((await db.getUserByUsername('lead'))!.canAddPeople, isTrue);
      expect((await setCanAddPeople(admin, false)).$2['can_add_people'], false);
      expect((await db.getUserByUsername('lead'))!.canAddPeople, isFalse);
    });

    test('takes true or false and nothing else, for an account that exists',
        () async {
      expect((await setCanAddPeople(admin, 'yes')).$1, 400);
      expect((await setCanAddPeople(admin, null)).$1, 400);
      expect((await setCanAddPeople(admin, <String, dynamic>{})).$1, 400);
      expect(
        (await send(
          'PUT',
          '/admin/users/9999/can-add-people',
          admin,
          {'can_add_people': true},
          'application/json',
        ))
            .$1,
        404,
      );
    });

    test("ends the account's sessions, as a role change does", () async {
      final before = lead;
      await setCanAddPeople(admin, true);
      expect(
        (await send('GET', '/Patient', before)).$1,
        401,
      );
    });

    test('a token that claims it gives nothing; the account decides', () async {
      final account = (await db.getUserByUsername('nurse'))!;
      final forged = JWT(
        {
          'sub': account.accountKey,
          'gen': account.tokenGeneration,
          'can_add_people': true,
          'jti': 'forged-1',
        },
        header: {'typ': accessTokenType},
      ).sign(SecretKey(testJwtSecret), expiresIn: const Duration(minutes: 5));
      // The forged token is a good token for the nurse ...
      expect((await send('GET', '/Patient', forged)).$1, 200);
      // ... and still writes only her own staff record.
      expect(
        (await send(
          'PUT',
          '/Practitioner/$newId',
          forged,
          practitioner(newId, [newPerson]),
        ))
            .$1,
        403,
      );
    });
  });

  test("an app's token that claims it gives nothing either", () async {
    // Not a device and holding no `system/*` scope, so the staff record
    // rules apply to it: with the claim honoured it would write anyone's.
    await db.putOAuthClient(
      'roster',
      name: 'roster',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/Practitioner.cu'],
    );
    final forged = JWT(
      {
        'sub': 'roster',
        'client_id': 'roster',
        'scope': 'system/Practitioner.cu',
        'can_add_people': true,
        'jti': 'forged-2',
      },
      header: {'typ': accessTokenType},
    ).sign(SecretKey(testJwtSecret), expiresIn: const Duration(minutes: 5));
    final (status, body) = await send(
      'PUT',
      '/Practitioner/$newId',
      forged,
      practitioner(newId, [newPerson]),
    );
    expect(status, 403, reason: '$body');
    expect('$body', contains('their own Practitioner record'));
  });

  group('a person who may add people', () {
    setUp(() async {
      await setCanAddPeople(admin, true);
      lead = await issueTestToken(db, username: 'lead');
    });

    test("adds a new person's Practitioner and role, and changes them",
        () async {
      expect(
        (await send(
          'PUT',
          '/Practitioner/$newId',
          lead,
          practitioner(newId, [newPerson]),
        ))
            .$1,
        201,
      );
      expect(
        (await send(
          'PUT',
          '/PractitionerRole/new-role',
          lead,
          role('new-role', newId),
        ))
            .$1,
        201,
      );
      expect(
        (await send('PUT', '/Practitioner/$newId', lead, {
          ...practitioner(newId, [newPerson]),
          'active': true,
        }))
            .$1,
        200,
      );
      expect(
        (await send('PUT', '/PractitionerRole/new-role', lead, {
          ...role('new-role', newId),
          'specialty': [
            {'text': 'Paediatrics'},
          ],
        }))
            .$1,
        200,
      );
    });

    test("changes another person's occupation, kept by them", () async {
      await send(
        'PUT',
        '/Practitioner/$nurseId',
        nurse,
        practitioner(nurseId, [nursePerson]),
      );
      await send(
        'PUT',
        '/PractitionerRole/nurse-role',
        nurse,
        role('nurse-role', nurseId),
      );
      expect(
        (await send('PUT', '/PractitionerRole/nurse-role', lead, {
          ...role('nurse-role', nurseId),
          'code': [
            {'text': 'Midwife'},
          ],
        }))
            .$1,
        200,
      );
    });

    test('deletes no staff record; the administrator does', () async {
      await send(
        'PUT',
        '/Practitioner/$newId',
        lead,
        practitioner(newId, [newPerson]),
      );
      await send(
        'PUT',
        '/PractitionerRole/new-role',
        lead,
        role('new-role', newId),
      );
      expect(
        (await send('DELETE', '/PractitionerRole/new-role', lead)).$1,
        403,
      );
      expect((await send('DELETE', '/Practitioner/$newId', lead)).$1, 403);
      expect(
        (await send('DELETE', '/PractitionerRole/new-role', admin)).$1,
        anyOf(200, 204),
      );
    });

    test('writes one person to a Practitioner, and one Practitioner a person',
        () async {
      expect(
        (await send(
          'PUT',
          '/Practitioner/two',
          lead,
          practitioner('two', [newPerson, nursePerson]),
        ))
            .$1,
        403,
      );
      await send(
        'PUT',
        '/Practitioner/$nurseId',
        nurse,
        practitioner(nurseId, [nursePerson]),
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/copy',
          lead,
          practitioner('copy', [nursePerson]),
        ))
            .$1,
        403,
      );
      expect(
        (await send(
          'POST',
          '/Practitioner',
          lead,
          practitioner('x', [nursePerson]),
        ))
            .$1,
        403,
      );
    });

    test("does not hand a person's record to someone else", () async {
      await send(
        'PUT',
        '/Practitioner/$nurseId',
        nurse,
        practitioner(nurseId, [nursePerson]),
      );
      for (final people in [
        [newPerson],
        [leadPerson],
        <String>[],
      ]) {
        expect(
          (await send(
            'PUT',
            '/Practitioner/$nurseId',
            lead,
            practitioner(nurseId, people),
          ))
              .$1,
          403,
          reason: '$people',
        );
      }
      // A record that carried no person id may be given one no one has.
      await send(
        'PUT',
        '/Practitioner/$newId',
        admin,
        practitioner(newId, []),
      );
      expect(
        (await send(
          'PUT',
          '/Practitioner/$newId',
          lead,
          practitioner(newId, [newPerson]),
        ))
            .$1,
        200,
      );
    });

    test('two Practitioners for one person in one transaction are refused',
        () async {
      final (status, _) = await send('POST', '/', lead, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          for (final n in [1, 2])
            {
              'resource': practitioner('ignored', [newPerson])..remove('id'),
              'request': {'method': 'POST', 'url': 'Practitioner'},
              'fullUrl': 'urn:uuid:33333333-3333-4333-8333-33333333333$n',
            },
        ],
      });
      expect(status, 403);
      expect(
        await db.search(
          resourceType: fhir.R4ResourceType.Practitioner,
          searchParameters: {
            'identifier': ['$personIdSystem|$newPerson'],
          },
        ),
        isEmpty,
      );
    });

    test('a PATCH cannot hand a record to someone else either', () async {
      await send(
        'PUT',
        '/Practitioner/$nurseId',
        nurse,
        practitioner(nurseId, [nursePerson]),
      );
      final (status, _) = await send(
        'PATCH',
        '/Practitioner/$nurseId',
        lead,
        null,
        'application/json-patch+json',
        jsonEncode([
          {'op': 'replace', 'path': '/identifier/0/value', 'value': newPerson},
        ]),
      );
      expect(status, 403);
      final (ok, body) = await send(
        'PATCH',
        '/Practitioner/$nurseId',
        lead,
        null,
        'application/json-patch+json',
        jsonEncode([
          {'op': 'add', 'path': '/active', 'value': true},
        ]),
      );
      expect(ok, 200, reason: '$body');
    });

    test('the same rules hold inside a transaction', () async {
      final (status, body) = await send('POST', '/', lead, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'fullUrl': 'urn:uuid:22222222-2222-4222-8222-222222222222',
            'resource': practitioner('ignored', [newPerson])..remove('id'),
            'request': {'method': 'POST', 'url': 'Practitioner'},
          },
          {
            'resource': {
              'resourceType': 'PractitionerRole',
              'practitioner': {
                'reference': 'urn:uuid:22222222-2222-4222-8222-222222222222',
              },
            },
            'request': {'method': 'POST', 'url': 'PractitionerRole'},
          },
        ],
      });
      expect(status, 200, reason: '$body');
      final (refused, _) = await send('POST', '/', lead, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': practitioner('ignored', [newPerson])..remove('id'),
            'request': {'method': 'POST', 'url': 'Practitioner'},
          },
        ],
      });
      expect(refused, 403);
    });
  });

  test('approving a phone person may give it, and gives it only if asked',
      () async {
    const phone = 'urn:uuid:aaaaaaaa-0000-4000-8000-000000000009';
    const first = 'urn:uuid:00000000-0000-4000-8000-0000000000d1';
    const second = 'urn:uuid:00000000-0000-4000-8000-0000000000d2';
    await db.putOAuthClient(
      phone,
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    await db.askPersonOnPhone(first, phone, 'Achieng Lead');
    await db.askPersonOnPhone(second, phone, 'Okot Nurse');
    Future<(int, Map<String, dynamic>)> approve(Map<String, dynamic> body) =>
        send(
          'POST',
          '/admin/phone-people/approve',
          admin,
          {'client_id': phone, ...body},
          'application/json',
        );
    expect(
      (await approve({'person_id': first, 'can_add_people': 'yes'})).$1,
      400,
    );
    final (status, body) =
        await approve({'person_id': first, 'can_add_people': true});
    expect(status, 200, reason: '$body');
    expect(body['can_add_people'], isTrue);
    expect((await db.getUserByPersonId(first))!.canAddPeople, isTrue);
    expect((await approve({'person_id': second})).$2['can_add_people'], false);
    expect((await db.getUserByPersonId(second))!.canAddPeople, isFalse);
  });
}
