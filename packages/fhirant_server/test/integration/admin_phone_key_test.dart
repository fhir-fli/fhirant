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

/// A phone's key is who the phone is: a person the phone was approved to
/// sync as signs in by an assertion that key signs (person_grant.dart).
/// Review 2026-12-31: an administrator replaced the key of the other
/// administrator's phone with their own (`PUT /admin/clients/<id>`), the
/// approval stayed, and they signed in as the other administrator, so
/// asked for a change as one and approved it as the other. A new key is a
/// new phone: what the old key was approved for goes, and a change that
/// takes an administrator out of the count waits for another
/// (FhirAntDb.guardAdministrators).

const _tokenUrl = 'http://localhost:8080/auth/token';
const _carol = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-333333333333';

void main() {
  late FhirAntDb db;
  late FhirAntServer server;
  late Handler handler;
  late String asha;
  late FhirAntDb carolPhoneDb;
  late DeviceIdentity carolPhone;
  late FhirAntDb ashaDeviceDb;
  late DeviceIdentity ashaDevice;
  late JWTKey ashaKey;

  setUp(() async {
    final made = await createTestServer();
    db = made.db;
    handler = made.handler;
    server = made.server..baseUrl = 'http://localhost:8080';
    asha = await issueTestToken(db, username: 'asha', role: 'admin');
    carolPhoneDb = FhirAntDb(NativeDatabase.memory());
    carolPhone = await DeviceIdentity.load(carolPhoneDb);
    ashaDeviceDb = FhirAntDb(NativeDatabase.memory());
    ashaDevice = await DeviceIdentity.load(ashaDeviceDb);
    final row = await ashaDeviceDb
        .customSelect('SELECT private_jwk FROM device_identity')
        .getSingle();
    ashaKey = JWTKey.fromJWK(
      jsonDecode(row.read<String>('private_jwk')) as Map<String, dynamic>,
    );
    await db.putOAuthClient(
      carolPhone.clientId,
      name: 'Carol phone',
      redirectUris: const [],
      jwks: jsonEncode(carolPhone.publicJwks),
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    // Carol: an administrator who signs in by her phone alone.
    await db.askPersonOnPhone(_carol, carolPhone.clientId, 'Carol');
    await db.approvePersonPhone(
      _carol,
      carolPhone.clientId,
      passwordHash: 'x',
      salt: 'y',
      role: 'admin',
    );
  });
  tearDown(() async {
    await server.stop();
    await db.close();
    await carolPhoneDb.close();
    await ashaDeviceDb.close();
  });

  Future<Response> send(String method, String path, [Object? body]) =>
      Future.sync(
        () => handler(
          testRequest(
            method,
            path,
            body: body == null ? null : jsonEncode(body),
            headers: {'content-type': 'application/json'},
            authToken: asha,
          ),
        ),
      );

  /// An assertion that Carol's phone vouches for Carol, signed with
  /// asha's device's key under Carol's phone's name.
  String forged() {
    final good = JWT.decode(
      carolPhone.signPersonAssertion(_tokenUrl, person: _carol, name: 'C'),
    );
    return JWT(
      good.payload as Map<String, dynamic>,
      header: {'kid': ashaDevice.kid, 'typ': 'JWT'},
    ).sign(ashaKey, algorithm: JWTAlgorithm.ES384, noIssueAt: true);
  }

  Future<Response> signIn(String assertion) => Future.sync(
        () => handler(
          testRequest(
            'POST',
            '/auth/token',
            body: Uri(
              queryParameters: {
                'grant_type': personGrantType,
                'assertion': assertion,
              },
            ).query,
            headers: {'content-type': 'application/x-www-form-urlencoded'},
          ),
        ),
      );

  Map<String, dynamic> rekey({bool device = true}) => {
        'name': 'Carol phone',
        'jwks': ashaDevice.publicJwks,
        'system_scopes': ['system/AuditEvent.c'],
        'device': device,
      };

  test(
      "with asha and Carol the two who count, asha's new key for Carol's "
      'phone waits for another administrator, and no assertion of hers '
      'signs in as Carol', () async {
    expect(await db.countedAdministrators(), 2);
    final r =
        await send('PUT', '/admin/clients/${carolPhone.clientId}', rekey());
    final said = await r.readAsString();
    expect(r.statusCode, 202, reason: said);
    final stored = await db.getOAuthClient(carolPhone.clientId);
    expect(stored!.jwks, jsonEncode(carolPhone.publicJwks));
    final signIn1 = await signIn(forged());
    expect(
      signIn1.statusCode,
      isNot(200),
      reason: await signIn1.readAsString(),
    );
    expect(await db.countedAdministrators(), 2);
  });

  test(
      'a new key for a phone takes what the old key was approved for: '
      'approved by Carol herself, the forged assertion still signs in as '
      'nobody', () async {
    final r =
        await send('PUT', '/admin/clients/${carolPhone.clientId}', rekey());
    final id = ((jsonDecode(await r.readAsString()) as Map)['change']
        as Map)['id'] as int;
    final carol = await issueTestToken(db, username: 'Carol');
    final yes = await Future.sync(
      () => handler(
        testRequest(
          'POST',
          '/admin/changes/$id/approve',
          authToken: carol,
          body: '{}',
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    expect(yes.statusCode, anyOf(200, 201), reason: await yes.readAsString());
    expect(
      (await db.getOAuthClient(carolPhone.clientId))!.jwks,
      jsonEncode(ashaDevice.publicJwks),
    );
    expect(await db.personPhone(_carol, carolPhone.clientId), isNull);
    final signIn1 = await signIn(forged());
    expect(signIn1.statusCode, isNot(200));
    expect(await db.countedAdministrators(), 1);
  });

  test(
      "switching Carol's phone off as a device waits for another "
      'administrator too: she could sign in by it no more', () async {
    final r = await send('PUT', '/admin/clients/${carolPhone.clientId}', {
      'name': 'Carol phone',
      'jwks': carolPhone.publicJwks,
      'system_scopes': ['system/AuditEvent.c'],
    });
    expect(r.statusCode, 202, reason: await r.readAsString());
    expect((await db.getOAuthClient(carolPhone.clientId))!.device, isTrue);
  });

  test('a new name alone for the phone is made at once', () async {
    final r = await send('PUT', '/admin/clients/${carolPhone.clientId}', {
      'name': 'Carol phone, ward 3',
      'jwks': carolPhone.publicJwks,
      'system_scopes': ['system/AuditEvent.c'],
      'device': true,
    });
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect(await db.personPhone(_carol, carolPhone.clientId), isNotNull);
    expect(await db.countedAdministrators(), 2);
  });

  test(
      'with asha the only administrator who counts beside nobody, a new key '
      "for a clinician's phone is made at once and drops what it synced as",
      () async {
    await db.askPersonOnPhone('urn:uuid:p-nurse', carolPhone.clientId, 'N');
    await db.approvePersonPhone(
      'urn:uuid:p-nurse',
      carolPhone.clientId,
      passwordHash: 'x',
      salt: 'y',
    );
    await db.refusePersonPhone(_carol, carolPhone.clientId);
    expect(await db.countedAdministrators(), 1);
    final r =
        await send('PUT', '/admin/clients/${carolPhone.clientId}', rekey());
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect(
      await db.personPhone('urn:uuid:p-nurse', carolPhone.clientId),
      isNull,
    );
  });

  Future<int> asked(Response r) async {
    final said = await r.readAsString();
    expect(r.statusCode, 202, reason: said);
    return ((jsonDecode(said) as Map)['change'] as Map)['id'] as int;
  }

  Future<Response> approveAs(String token, int id) => Future.sync(
        () => handler(
          testRequest(
            'POST',
            '/admin/changes/$id/approve',
            authToken: token,
            body: '{}',
            headers: {'content-type': 'application/json'},
          ),
        ),
      );

  test(
      'an approval of a new key is refused when the phone was changed '
      'since it was asked', () async {
    final id = await asked(
      await send('PUT', '/admin/clients/${carolPhone.clientId}', rekey()),
    );
    // Changed by another way since: a second key.
    await db.putOAuthClient(
      carolPhone.clientId,
      name: 'Carol phone',
      redirectUris: const [],
      jwks: jsonEncode({'keys': <Object>[]}),
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    // That dropped Carol's sign-in by the phone: ben, a third
    // administrator, approves.
    final ben = await issueTestToken(db, username: 'ben', role: 'admin');
    final r = await approveAs(ben, id);
    expect(r.statusCode, 409, reason: await r.readAsString());
    expect(
      (await db.getOAuthClient(carolPhone.clientId))!.jwks,
      jsonEncode({'keys': <Object>[]}),
    );
  });

  test(
      'an approval of a removal is refused when another phone has been '
      'registered under the id since', () async {
    final id = await asked(
      await send('DELETE', '/admin/clients/${carolPhone.clientId}'),
    );
    // Removed, and another registered as it, at another time.
    await db.customStatement(
      'UPDATE oauth_clients SET first_seen = first_seen - 60 '
      'WHERE client_id = ?',
      [carolPhone.clientId],
    );
    final carol = await issueTestToken(db, username: 'Carol');
    final r = await approveAs(carol, id);
    expect(r.statusCode, 409, reason: await r.readAsString());
    expect(await db.isOAuthClientRegistered(carolPhone.clientId), isTrue);
  });

  test('removing a phone two administrators sign in by alone names both',
      () async {
    const dan = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-444444444444';
    await db.askPersonOnPhone(dan, carolPhone.clientId, 'Dan');
    await db.approvePersonPhone(
      dan,
      carolPhone.clientId,
      passwordHash: 'x',
      salt: 'y',
      role: 'admin',
    );
    expect(await db.countedAdministrators(), 3);
    final r = await send('DELETE', '/admin/clients/${carolPhone.clientId}');
    final said = jsonDecode(await r.readAsString()) as Map;
    expect(r.statusCode, 202, reason: '$said');
    expect((said['change'] as Map)['target'], 'Carol, Dan');
  });

  // Review 2026-12-31: a backup can bring an approval for a phone it
  // does not register; a device joined later under that id took it over.
  test(
      'a phone registered under an id with an approval left from before '
      'takes none of it', () async {
    const nurse = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-555555555555';
    await db.askPersonOnPhone(nurse, 'urn:uuid:left-over', 'Nurse');
    await db.approvePersonPhone(
      nurse,
      'urn:uuid:left-over',
      passwordHash: 'x',
      salt: 'y',
    );
    expect(await db.isOAuthClientRegistered('urn:uuid:left-over'), isFalse);
    final r = await send('PUT', '/admin/clients/urn:uuid:left-over', {
      'name': 'A new phone',
      'jwks': ashaDevice.publicJwks,
      'system_scopes': ['system/AuditEvent.c'],
      'device': true,
    });
    expect(r.statusCode, 201, reason: await r.readAsString());
    expect(await db.personPhone(nurse, 'urn:uuid:left-over'), isNull);
  });
}
