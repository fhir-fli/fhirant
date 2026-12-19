import 'dart:async';
import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart' show FhirAntServer;
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/person_grant.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone signs in at its main server as a person on it (Grey 2026-12-16:
/// one account per person, made from the phone, synced once an
/// administrator approves it). The phone vouches for the person with an
/// assertion signed by its own registered key: RFC 7523 §2.1, a JWT used as
/// an authorization grant (`urn:ietf:params:oauth:grant-type:jwt-bearer`),
/// whose `sub` names the person and `iss` the phone (auth/person_grant.dart).

const _tokenUrl = 'http://localhost:8080/auth/token';
const _amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
const _okot = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222';

void main() {
  late FhirAntDb db;
  late FhirAntServer server;
  late Handler handler;
  late String admin;
  late FhirAntDb phoneDb;
  late DeviceIdentity phone;
  late JWTKey phoneKey;

  setUp(() async {
    final made = await createTestServer();
    db = made.db;
    handler = made.handler;
    server = made.server..baseUrl = 'http://localhost:8080';
    admin = await issueTestToken(
      db,
      username: 'server-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    phoneDb = FhirAntDb(NativeDatabase.memory());
    phone = await DeviceIdentity.load(phoneDb);
    phoneKey = await _privateKeyOf(phoneDb);
    // Registered as the QR code registers a phone: a device, for its
    // access log alone.
    await db.putOAuthClient(
      phone.clientId,
      name: 'Ward 3 phone',
      redirectUris: const [],
      jwks: jsonEncode(phone.publicJwks),
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
  });
  tearDown(() async {
    await db.close();
    await phoneDb.close();
  });

  Future<Map<String, dynamic>> json(Response r) async =>
      jsonDecode(await r.readAsString()) as Map<String, dynamic>;

  Future<Response> grant(String assertion, {String? scope}) async => handler(
        testRequest(
          'POST',
          '/auth/token',
          body: Uri(
            queryParameters: {
              'grant_type': personGrantType,
              'assertion': assertion,
              if (scope != null) 'scope': scope,
            },
          ).query,
          headers: {'content-type': 'application/x-www-form-urlencoded'},
        ),
      );

  String asPerson({
    String person = _amina,
    String? name = 'Amina Okello',
    Map<String, dynamic> claims = const {},
    JWTKey? key,
  }) {
    if (key == null && claims.isEmpty) {
      return phone.signPersonAssertion(_tokenUrl, person: person, name: name);
    }
    final good = JWT.decode(
      phone.signPersonAssertion(_tokenUrl, person: person, name: name),
    );
    return JWT(
      {...good.payload as Map<String, dynamic>, ...claims}
        ..removeWhere((k, v) => v == null),
      header: {'kid': phone.kid, 'typ': 'JWT'},
    ).sign(key ?? phoneKey, algorithm: JWTAlgorithm.ES384, noIssueAt: true);
  }

  Future<Response> adminSend(
    String method,
    String path, [
    Object? body,
  ]) async =>
      handler(
        testRequest(
          method,
          path,
          body: body == null ? null : jsonEncode(body),
          headers: {'content-type': 'application/json'},
          authToken: admin,
        ),
      );

  Future<void> approve({String role = 'clinician'}) async {
    final r = await adminSend('POST', '/admin/phone-people/approve', {
      'person_id': _amina,
      'client_id': phone.clientId,
      'role': role,
    });
    expect(r.statusCode, 200, reason: await r.readAsString());
  }

  test('the first sign-in asks for the person and waits for approval',
      () async {
    final r = await grant(asPerson());
    expect(r.statusCode, 400);
    final body = await json(r);
    expect(body['error'], 'invalid_grant');
    expect(body['error_description'], contains('waiting'));
    // The reason, for a phone to act on without reading the words: an
    // extension parameter, with a vendor prefix (RFC 6749 §8.2).
    expect(body['fhirant_reason'], 'waiting');
    final listed = await json(await adminSend('GET', '/admin/phone-people'));
    final people = listed['people'] as List;
    expect(people, hasLength(1));
    expect(people.single, containsPair('person_id', _amina));
    expect(people.single, containsPair('name', 'Amina Okello'));
    expect(people.single, containsPair('client_id', phone.clientId));
    expect(people.single, containsPair('phone', 'Ward 3 phone'));
    expect(people.single, containsPair('status', 'waiting'));
  });

  test(
      'once approved, the phone gets a five-minute token for the person, '
      'no refresh token, naming the phone', () async {
    await grant(asPerson());
    await approve();
    final r = await grant(asPerson());
    final text = await r.readAsString();
    expect(r.statusCode, 200, reason: text);
    expect(r.headers['cache-control'], contains('no-store'));
    final body = jsonDecode(text) as Map<String, dynamic>;
    expect(body['token_type'], 'bearer');
    expect(body['expires_in'], lessThanOrEqualTo(300));
    expect(body.containsKey('refresh_token'), isFalse);
    final claims = JWT.decode(body['access_token'] as String).payload as Map;
    final account = await db.getUserByPersonId(_amina);
    expect(claims['sub'], account!.accountKey);
    expect(claims['client_id'], phone.clientId);
    expect(account.username, 'Amina Okello');
  });

  test(
      "the token reads and writes as the person, and the person's saves "
      'are recorded as theirs', () async {
    await grant(asPerson());
    await approve();
    final token = (await json(await grant(asPerson())))['access_token'];
    final made = await handler(
      testRequest(
        'PUT',
        '/Patient/p1',
        body: jsonEncode({'resourceType': 'Patient', 'id': 'p1'}),
        headers: {'content-type': 'application/fhir+json'},
        authToken: token as String,
      ),
    );
    expect(made.statusCode, 201, reason: await made.readAsString());
    expect(
      (await handler(testRequest('GET', '/Patient', authToken: token)))
          .statusCode,
      200,
    );
    expect(
      (await handler(testRequest('GET', '/admin/users', authToken: token)))
          .statusCode,
      403,
    );
    expect(
      (await db.versionSavers(['Patient/p1']))['Patient/p1'],
      {'1': _amina},
    );
  });

  test(
      "a sync's own writes are saved by the person its caller names, and "
      'by nobody else: not the person whose request started it', () async {
    final local = server.syncLocalHandler(server.createRouter().call);
    Future<void> put(String id, Map<String, dynamic> caller) async {
      final r = await runZoned(
        () async => local(
          Request(
            'PUT',
            Uri.parse('http://localhost:8080/Patient/$id'),
            body: jsonEncode({'resourceType': 'Patient', 'id': id}),
            headers: {'content-type': 'application/fhir+json'},
            context: {'auth_user': caller},
          ),
        ),
        zoneValues: {savedByZoneKey: _amina},
      );
      expect(r.statusCode, 201, reason: await r.readAsString());
    }

    const caller = {
      'userId': -1,
      'username': 'sync',
      'role': 'admin',
      'scopes': ['system/*.*'],
    };
    await put('taken-down', caller);
    await put('sent-up', {...caller, 'person_id': _okot});
    expect(
      await db.versionSavers(['Patient/taken-down', 'Patient/sent-up']),
      {
        'Patient/sent-up': {'1': _okot},
      },
    );
  });

  test('a refused person is told so, and gets no token', () async {
    await grant(asPerson());
    final r = await adminSend('POST', '/admin/phone-people/refuse', {
      'person_id': _amina,
      'client_id': phone.clientId,
    });
    expect(r.statusCode, 200);
    final again = await grant(asPerson());
    expect(again.statusCode, 400);
    final body = await json(again);
    expect(body['error_description'], contains('refused'));
    expect(body['fhirant_reason'], 'refused');
  });

  test('a deactivated account gets no token', () async {
    await grant(asPerson());
    await approve();
    final account = await db.getUserByPersonId(_amina);
    await db.deactivateUser(account!.id);
    final r = await grant(asPerson());
    expect(r.statusCode, 400);
    final body = await json(r);
    expect(body['error'], 'invalid_grant');
    expect(body['fhirant_reason'], 'deactivated');
  });

  test("removing the phone ends the person's token from it", () async {
    await grant(asPerson());
    await approve();
    final token =
        (await json(await grant(asPerson())))['access_token'] as String;
    final removed = await adminSend(
      'DELETE',
      '/admin/clients/${Uri.encodeComponent(phone.clientId)}',
    );
    expect(removed.statusCode, anyOf(200, 204));
    expect(
      (await handler(testRequest('GET', '/Patient', authToken: token)))
          .statusCode,
      401,
    );
    expect((await grant(asPerson())).statusCode, 400);
  });

  test("refusing a person on a phone ends their token from it", () async {
    // A phone keeps a person's token between syncs (main_server_sync.dart):
    // the refusal, not the token's five minutes, decides (review
    // 2026-12-18: it was used for up to 270 s after the refusal).
    await grant(asPerson());
    await approve();
    final token =
        (await json(await grant(asPerson())))['access_token'] as String;
    expect(
      (await handler(testRequest('GET', '/Patient', authToken: token)))
          .statusCode,
      200,
    );
    final refused = await adminSend('POST', '/admin/phone-people/refuse', {
      'person_id': _amina,
      'client_id': phone.clientId,
    });
    expect(refused.statusCode, 200);
    expect(
      (await handler(testRequest('GET', '/Patient', authToken: token)))
          .statusCode,
      401,
    );
  });

  test('refused on one phone, a person keeps their token from another',
      () async {
    await grant(asPerson());
    await approve();
    final token =
        (await json(await grant(asPerson())))['access_token'] as String;
    final otherDb = FhirAntDb(NativeDatabase.memory());
    addTearDown(otherDb.close);
    final other = await DeviceIdentity.load(otherDb);
    await db.putOAuthClient(
      other.clientId,
      name: 'Ward 4 phone',
      redirectUris: const [],
      jwks: jsonEncode(other.publicJwks),
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    final asked = await grant(
      other.signPersonAssertion(
        _tokenUrl,
        person: _amina,
        name: 'Amina Okello',
      ),
    );
    expect(asked.statusCode, 400);
    final refused = await adminSend('POST', '/admin/phone-people/refuse', {
      'person_id': _amina,
      'client_id': other.clientId,
    });
    expect(refused.statusCode, 200);
    expect(
      (await handler(testRequest('GET', '/Patient', authToken: token)))
          .statusCode,
      200,
    );
  });

  test('a refused person on a phone reads no public route as themselves',
      () async {
    await grant(asPerson());
    await approve();
    final token =
        (await json(await grant(asPerson())))['access_token'] as String;
    // Approved: the public route takes the token as them (the control).
    final before =
        await handler(testRequest('GET', '/metadata', authToken: token));
    expect(before.context['audit_agent'], isNotNull);
    await adminSend('POST', '/admin/phone-people/refuse', {
      'person_id': _amina,
      'client_id': phone.clientId,
    });
    // /metadata takes a token when one comes (auth_middleware's public
    // routes); a refused person's is not taken as them.
    final r = await handler(testRequest('GET', '/metadata', authToken: token));
    expect(r.statusCode, 200);
    expect(r.context['audit_agent'], isNull);
  });

  final refusals = <String, ({Map<String, dynamic> claims, String error})>{
    'an assertion whose sub is not a person id': (
      claims: {'sub': 'Amina'},
      error: 'invalid_grant',
    ),
    'an assertion whose sub is the phone itself': (
      claims: {'sub': '__phone__'},
      error: 'invalid_grant',
    ),
    'an assertion with no name': (
      claims: {'name': null},
      error: 'invalid_grant',
    ),
    'an assertion naming another server': (
      claims: {'aud': 'http://elsewhere/auth/token'},
      error: 'invalid_grant',
    ),
    'an expired assertion': (
      claims: {'exp': 1},
      error: 'invalid_grant',
    ),
  };
  for (final MapEntry(key: what, value: r) in refusals.entries) {
    test('$what is refused', () async {
      final claims = {
        for (final MapEntry(:key, :value) in r.claims.entries)
          key: value == '__phone__' ? phone.clientId : value,
      };
      final reply = await grant(asPerson(claims: claims));
      expect(reply.statusCode, 400);
      expect((await json(reply))['error'], r.error);
      expect(await db.personPhones(), isEmpty);
    });
  }

  test('an assertion signed with a key not registered is refused', () async {
    final other = FhirAntDb(NativeDatabase.memory());
    addTearDown(other.close);
    await DeviceIdentity.load(other);
    final reply = await grant(asPerson(key: await _privateKeyOf(other)));
    expect(reply.statusCode, 400);
    expect((await json(reply))['error'], 'invalid_grant');
    expect(await db.personPhones(), isEmpty);
  });

  test('an app that is not a phone cannot vouch for a person', () async {
    await db.putOAuthClient(
      phone.clientId,
      name: 'Backend',
      redirectUris: const [],
      jwks: jsonEncode(phone.publicJwks),
      systemScopes: const ['system/AuditEvent.c'],
    );
    final reply = await grant(asPerson());
    expect(reply.statusCode, 400);
    expect((await json(reply))['error'], 'invalid_grant');
    expect(await db.personPhones(), isEmpty);
  });

  test('an assertion is taken once', () async {
    await grant(asPerson());
    await approve();
    final a = asPerson();
    expect((await grant(a)).statusCode, 200);
    final again = await grant(a);
    expect(again.statusCode, 400);
    expect((await json(again))['error'], 'invalid_grant');
  });

  test('only an administrator lists, approves or refuses', () async {
    await grant(asPerson());
    final clinician = await issueTestToken(db, username: 'clin');
    for (final (method, path) in [
      ('GET', '/admin/phone-people'),
      ('POST', '/admin/phone-people/approve'),
      ('POST', '/admin/phone-people/refuse'),
    ]) {
      final r = await handler(
        testRequest(
          method,
          path,
          body: method == 'POST'
              ? jsonEncode({'person_id': _amina, 'client_id': phone.clientId})
              : null,
          headers: {'content-type': 'application/json'},
          authToken: clinician,
        ),
      );
      expect(r.statusCode, 403, reason: '$method $path');
    }
    expect(await db.getUserByPersonId(_amina), isNull);
  });

  test('approving with a role that does not exist is refused', () async {
    await grant(asPerson());
    final r = await adminSend('POST', '/admin/phone-people/approve', {
      'person_id': _amina,
      'client_id': phone.clientId,
      'role': 'emperor',
    });
    expect(r.statusCode, 400);
    expect(await db.getUserByPersonId(_amina), isNull);
  });

  test('approving someone no phone asked for is 404', () async {
    final r = await adminSend('POST', '/admin/phone-people/approve', {
      'person_id': _amina,
      'client_id': phone.clientId,
    });
    expect(r.statusCode, 404);
  });
}

Future<JWTKey> _privateKeyOf(FhirAntDb db) async {
  final row = await db
      .customSelect('SELECT private_jwk FROM device_identity')
      .getSingle();
  return JWTKey.fromJWK(
    jsonDecode(row.read<String>('private_jwk')) as Map<String, dynamic>,
  );
}
