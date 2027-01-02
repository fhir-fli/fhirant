import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/person_grant.dart';
import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// What one administrator of two could still do alone after #231 (HIPAA
/// review 2027-01-01, REQUEST-fhirant items 11-13): cut another
/// administrator's scopes, call off a change about themself, sign in as a
/// clinician by a phone or a password of their own, and register a server
/// that sends other people's records. And what the access log says.
void main() {
  const base = 'http://localhost:8080';
  const mine = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
  const secret = 'Own-pass-chosen-7q';
  late ({FhirAntDb db, Handler handler, Object server}) s;
  late FhirAntDb db;
  late String asha;
  late String ben;
  late DeviceIdentity ownPhone;
  late DeviceIdentity newPhone;
  late Directory dir;

  Future<DeviceIdentity> phone() async {
    final store = FhirAntDb(NativeDatabase.memory());
    await store.initialize();
    addTearDown(store.close);
    return DeviceIdentity.load(store);
  }

  Future<(int, Map<String, dynamic>)> send(
    String method,
    String path,
    String? token, [
    Object? body,
  ]) async {
    final r = await s.handler(
      testRequest(
        method,
        path,
        authToken: token,
        headers: {'content-type': 'application/json'},
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final said = await r.readAsString();
    return (
      r.statusCode,
      said.startsWith('{')
          ? jsonDecode(said) as Map<String, dynamic>
          : <String, dynamic>{},
    );
  }

  Future<User> user(String name) async => (await db.getUserByUsername(name))!;

  Future<String?> phoneSignIn(DeviceIdentity phone) async {
    final r = await s.handler(
      testRequest(
        'POST',
        '/auth/token',
        headers: {'content-type': 'application/x-www-form-urlencoded'},
        body: Uri(
          queryParameters: {
            'grant_type': personGrantType,
            'assertion': phone.signPersonAssertion(
              '$base/auth/token',
              person: mine,
              name: 'Mine',
            ),
          },
        ).query,
      ),
    );
    return (jsonDecode(await r.readAsString()) as Map)['access_token']
        as String?;
  }

  Future<int> registerPhone(
    DeviceIdentity phone, {
    String? by,
    DeviceIdentity? key,
    List<String> scopes = const ['system/AuditEvent.c'],
  }) async =>
      (await send(
        'PUT',
        '/admin/clients/${Uri.encodeComponent(phone.clientId)}',
        by ?? asha,
        {
          'name': 'phone',
          'device': true,
          'jwks': (key ?? phone).publicJwks,
          'system_scopes': scopes,
        },
      ))
          .$1;

  Future<(int, Map<String, dynamic>)> approvePhone(DeviceIdentity phone) =>
      send('POST', '/admin/phone-people/approve', asha, {
        'person_id': mine,
        'client_id': phone.clientId,
      });

  int changeOf(Map<String, dynamic> body) =>
      (body['change'] as Map<String, dynamic>)['id'] as int;

  Future<String> claim(String name) async => (await send(
        'POST',
        '/auth/claim',
        null,
        {'username': name, 'new_password': secret},
      ))
          .$2['code'] as String;

  Future<String?> login(String name) async => (await send(
        'POST',
        '/auth/login',
        null,
        {'username': name, 'password': secret},
      ))
          .$2['token'] as String?;

  Future<void> benIsOff() => db.customStatement(
        "UPDATE users SET active = 0 WHERE username = 'ben'",
      );

  /// The access log, oldest first.
  Future<List<Map<String, dynamic>>> log() async {
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final (code, body) = await send('GET', '/AuditEvent?_count=200', asha);
    expect(code, 200);
    return [
      for (final e in body['entry'] as List? ?? const [])
        (e as Map)['resource'] as Map<String, dynamic>,
    ]..sort(
        (a, b) => (a['recorded'] as String).compareTo(b['recorded'] as String),
      );
  }

  List<String> about(Map<String, dynamic> event) => [
        for (final e in event['entity'] as List? ?? const [])
          if ((e as Map)['what'] case final Map<dynamic, dynamic> what)
            '${what['reference'] ?? (what['identifier'] as Map)['value']}',
      ];

  List<String> agents(Map<String, dynamic> event) => [
        for (final a in event['agent'] as List)
          '${((a as Map)['who'] as Map)['display']}',
      ];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('way_in');
    final made =
        await createTestServer(maxRequests: 100000, authMaxRequests: 100000);
    made.server.baseUrl = base;
    s = (db: made.db, handler: made.handler, server: made.server);
    db = made.db;
    addTearDown(() async {
      await made.server.stop();
      await db.close();
      dir.deleteSync(recursive: true);
    });
    asha =
        await issueTestToken(db, username: 'asha', role: 'admin', issuer: base);
    ben =
        await issueTestToken(db, username: 'ben', role: 'admin', issuer: base);
    ownPhone = await phone();
    newPhone = await phone();
    // Mine joined with their own phone: their first, so asha alone
    // approves it.
    expect(await registerPhone(ownPhone), 201);
    expect(await phoneSignIn(ownPhone), isNull);
    final (code, body) = await approvePhone(ownPhone);
    expect(code, 200, reason: '$body');
    expect(body['username'], 'Mine');
    expect(await phoneSignIn(ownPhone), isNotNull);
  });

  group("another phone for a clinician's account:", () {
    setUp(() async {
      expect(await registerPhone(newPhone), 201);
      expect(await phoneSignIn(newPhone), isNull);
    });

    Future<int> asked() async {
      final (code, body) = await approvePhone(newPhone);
      expect(code, 202, reason: '$body');
      expect(await phoneSignIn(newPhone), isNull);
      return changeOf(body);
    }

    test('waits; the one who asked cannot approve it, another can', () async {
      final id = await asked();
      expect((await send('POST', '/admin/changes/$id/approve', asha)).$1, 403);
      expect(await phoneSignIn(newPhone), isNull);
      expect((await send('POST', '/admin/changes/$id/approve', ben)).$1, 200);
      expect(await phoneSignIn(newPhone), isNotNull);
    });

    test('the clinician says yes on the phone they have', () async {
      final id = await asked();
      final token = await phoneSignIn(ownPhone);
      final (code, body) = await send('GET', '/auth/changes', token);
      expect(code, 200);
      final change = (body['changes'] as List).single as Map;
      expect(change['id'], id);
      expect(change['requested_by'], 'asha');
      expect((change['detail'] as Map)['client_id'], newPhone.clientId);
      expect(
        (await send('POST', '/auth/changes/$id/approve', token)).$1,
        200,
      );
      expect(await phoneSignIn(newPhone), isNotNull);
    });

    test('the clinician says no, and it is dropped', () async {
      final id = await asked();
      final token = await phoneSignIn(ownPhone);
      expect((await send('DELETE', '/auth/changes/$id', token)).$1, 200);
      expect((await send('POST', '/admin/changes/$id/approve', ben)).$1, 404);
      expect(await phoneSignIn(newPhone), isNull);
    });

    test('nobody else says yes for them, nor do they to anything else',
        () async {
      final id = await asked();
      final other = await issueTestToken(db, username: 'other', issuer: base);
      for (final token in [null, other]) {
        final (code, _) =
            await send('POST', '/auth/changes/$id/approve', token);
        expect(code, token == null ? 401 : 404);
        expect(
          (await send('DELETE', '/auth/changes/$id', token)).$1,
          token == null ? 401 : 404,
        );
      }
      final (_, listed) = await send('GET', '/auth/changes', other);
      expect(listed['changes'], isEmpty);
      final role = changeOf(
        (await send(
          'PUT',
          '/admin/users/${(await user('Mine')).id}/role',
          asha,
          {'role': 'admin'},
        ))
            .$2,
      );
      final token = await phoneSignIn(ownPhone);
      expect(
        (await send('POST', '/auth/changes/$role/approve', token)).$1,
        404,
      );
      expect((await user('Mine')).role, 'clinician');
      expect(await phoneSignIn(newPhone), isNull);
    });

    test('an app the clinician let in does not say yes for them', () async {
      final id = await asked();
      await db.putOAuthClient(
        'an-app',
        name: 'An app',
        redirectUris: const ['https://app.example/cb'],
      );
      final account = await user('Mine');
      final token = JwtService(testJwtSecret, issuer: base).generateToken(
        subject: account.accountKey,
        scopes: SmartScopeEnforcer.heldScopes(account),
        generation: account.tokenGeneration,
        clientId: 'an-app',
      );
      expect(
        (await send('POST', '/auth/changes/$id/approve', token)).$1,
        401,
      );
      expect(await phoneSignIn(newPhone), isNull);
    });

    test('an app an administrator let in approves nothing for them', () async {
      final id = await asked();
      await db.putOAuthClient(
        'an-app',
        name: 'An app',
        redirectUris: const ['https://app.example/cb'],
      );
      final account = await user('ben');
      final token = JwtService(testJwtSecret, issuer: base).generateToken(
        subject: account.accountKey,
        scopes: SmartScopeEnforcer.heldScopes(account),
        generation: account.tokenGeneration,
        clientId: 'an-app',
      );
      expect(
        (await send('POST', '/admin/changes/$id/approve', token)).$1,
        403,
      );
      expect((await db.adminChanges()).single.id, id);
    });

    test('removing or refusing their phone first changes nothing', () async {
      expect(
        (await send(
          'DELETE',
          '/admin/clients/${Uri.encodeComponent(ownPhone.clientId)}',
          asha,
        ))
            .$1,
        204,
      );
      await asked();
      expect(
        (await send('POST', '/admin/phone-people/refuse', asha, {
          'person_id': mine,
          'client_id': newPhone.clientId,
        }))
            .$1,
        200,
      );
      await asked();
    });

    test('a new key on the phone after it was asked: 409, not made', () async {
      final id = await asked();
      expect(await registerPhone(newPhone, key: await phone()), 200);
      // The new key's holder asks as the clinician under the same id.
      await db.askPersonOnPhone(mine, newPhone.clientId, 'Mine');
      expect((await send('POST', '/admin/changes/$id/approve', ben)).$1, 409);
      expect(
        (await db.personPhone(mine, newPhone.clientId))!.status,
        PersonPhoneStatus.waiting,
      );
    });

    test('one administrator, with no other, approves it alone', () async {
      await benIsOff();
      expect((await approvePhone(newPhone)).$1, 200);
      expect(await phoneSignIn(newPhone), isNotNull);
    });

    test('a phone approved already is approved again at once', () async {
      expect((await approvePhone(ownPhone)).$1, 200);
    });
  });

  group("a clinician's password:", () {
    Future<void> reset() async {
      final id = (await user('Mine')).id;
      expect((await send('POST', '/admin/users/$id/password', asha)).$1, 200);
    }

    Future<(int, Map<String, dynamic>)> approveCode(String code) async => send(
          'POST',
          '/admin/users/${(await user('Mine')).id}/approve',
          asha,
          {'code': code},
        );

    test(
        'a reset is made at once; the new password waits for their yes or '
        'another administrator', () async {
      await reset();
      final (code, body) = await approveCode(await claim('Mine'));
      expect(code, 202, reason: '$body');
      expect(await login('Mine'), isNull);
      expect('$body', isNot(contains('code:')));
      final token = await phoneSignIn(ownPhone);
      expect(
        (await send(
          'POST',
          '/auth/changes/${changeOf(body)}/approve',
          token,
        ))
            .$1,
        200,
      );
      expect(await login('Mine'), isNotNull);
    });

    test('a phone given a new key while it is approved again asks again',
        () async {
      final client = (await db.getOAuthClient(ownPhone.clientId))!;
      for (var wait = 0; wait < 60; wait += 6) {
        final again = approvePhone(ownPhone);
        await Future<void>.delayed(Duration(milliseconds: wait));
        await db.deleteOAuthClient(client.clientId);
        await db.putOAuthClient(
          client.clientId,
          name: client.name,
          redirectUris: const [],
          jwks: jsonEncode(newPhone.publicJwks),
          systemScopes: client.systemScopes,
          device: true,
        );
        await db.askPersonOnPhone(mine, client.clientId, 'Mine');
        final (code, _) = await again;
        expect(
          (await db.personPhone(mine, client.clientId))!.status,
          PersonPhoneStatus.waiting,
          reason: 'after $wait ms; approving again answered $code',
        );
        await db.customStatement(
          "UPDATE person_phones SET status = 'approved'",
        );
      }
    });

    test('an account signed in to by password alone is in use too', () async {
      expect(
        (await send('POST', '/auth/register', asha, {'username': 'nurse'})).$1,
        201,
      );
      final id = (await user('nurse')).id;
      Future<int> approve() async => (await send(
            'POST',
            '/admin/users/$id/approve',
            asha,
            {'code': await claim('nurse')},
          ))
              .$1;
      expect(await approve(), 200, reason: 'their first password');
      expect(await login('nurse'), isNotNull);
      expect((await send('POST', '/admin/users/$id/password', asha)).$1, 200);
      expect(await approve(), 202);
      expect(await login('nurse'), isNull);
    });
  });

  group("an administrator's scopes:", () {
    test('wait for another administrator', () async {
      final id = (await user('ben')).id;
      final (code, body) = await send('PUT', '/admin/users/$id/scopes', asha, {
        'scopes': ['user/Basic.r'],
      });
      expect(code, 202, reason: '$body');
      expect((await user('ben')).scopes, isNull);
      expect((await send('GET', '/admin/changes', ben)).$1, 200);
      expect(
        (await send('POST', '/admin/changes/${changeOf(body)}/approve', ben))
            .$1,
        200,
      );
      expect(jsonDecode((await user('ben')).scopes!), ['user/Basic.r']);
      expect(await db.countedAdministrators(), 1);
    });

    test('of the only one who counts are not cut to nothing', () async {
      await benIsOff();
      final id = (await user('asha')).id;
      final (code, _) = await send('PUT', '/admin/users/$id/scopes', asha, {
        'scopes': ['user/Basic.r'],
      });
      expect(code, 409);
      expect((await user('asha')).scopes, isNull);
    });

    // The store reads scopes in SQL, the routes in Dart: the same answer.
    test('count as the routes read them', () async {
      const sets = <List<String>?>[
        null,
        [],
        ['system/*.*'],
        ['system/*.cruds'],
        ['system/*.rs'],
        ['system/*.c'],
        ['user/*.cr'],
        ['user/*.rs', 'system/*.c'],
        ['user/admin.cr'],
        ['user/Basic.r'],
        ['user/Patient.cruds', 'user/Observation.*'],
        ['user/*.*', 'patient/*.rs'],
        ['patient/*.*'],
        ['user/administrator.*'],
        ['system/AuditEvent.cruds'],
      ];
      await benIsOff();
      final ben2 = (await user('ben')).id;
      await db.activateUser(ben2);
      for (final scopes in sets) {
        await db.updateUserScopes(
          ben2,
          scopes == null ? null : jsonEncode(scopes),
        );
        final token = await issueTestToken(db, username: 'ben', issuer: base);
        final list = (await send('GET', '/admin/changes', token)).$1;
        final approve =
            (await send('POST', '/admin/changes/999/approve', token)).$1;
        expect(
          await db.countedAdministrators(),
          list == 200 && approve == 404 ? 2 : 1,
          reason: '$scopes: list $list approve $approve',
        );
      }
      await db.updateUserScopes(ben2, '{not json');
      expect(await db.countedAdministrators(), 1);
    });
  });

  group('a role change takes the old role’s scopes with it:', () {
    Future<User> registered(String name, String role) async {
      final (code, body) = await send('POST', '/auth/register', asha, {
        'username': name,
        'role': role,
      });
      expect(code, 201, reason: '$body');
      await db.customStatement(
        'UPDATE users SET awaiting_owner_until = NULL WHERE username = ?',
        [name],
      );
      return user(name);
    }

    Future<void> change(User u, String role) async {
      final (code, body) =
          await send('PUT', '/admin/users/${u.id}/role', asha, {'role': role});
      expect(code, 202, reason: '$body');
      expect(
        (await send('POST', '/admin/changes/${changeOf(body)}/approve', ben))
            .$1,
        200,
      );
    }

    test('an administrator made a clinician', () async {
      final u = await registered('carol', 'admin');
      await change(u, 'clinician');
      expect(
        SmartScopeEnforcer.heldScopes(await user('carol')),
        SmartScopeEnforcer.defaultScopesForRole('clinician'),
      );
    });

    test('a clinician made an administrator, who can then administer',
        () async {
      final u = await registered('dee', 'clinician');
      await change(u, 'admin');
      final token = await issueTestToken(db, username: 'dee', issuer: base);
      expect(
        (await send('POST', '/admin/changes/999/approve', token)).$1,
        404,
        reason: 'none waits by that number, and they may approve one',
      );
      expect(await db.countedAdministrators(), 3);
    });

    test('scopes chosen for a clinician stay', () async {
      final u = await registered('eve', 'clinician');
      await db.updateUserScopes(u.id, jsonEncode(['user/Patient.rs']));
      expect(
        (await send('PUT', '/admin/users/${u.id}/role', asha, {
          'role': 'readonly',
        }))
            .$1,
        200,
      );
      expect(jsonDecode((await user('eve')).scopes!), ['user/Patient.rs']);
    });
  });

  group('cancelling:', () {
    late int id;
    setUp(() async {
      await issueTestToken(db, username: 'cyd', role: 'admin', issuer: base);
      final (code, body) = await send(
        'POST',
        '/admin/users/${(await user('asha')).id}/deactivate',
        ben,
      );
      expect(code, 202);
      id = changeOf(body);
    });

    Future<Map<String, dynamic>> listed(String token) async =>
        ((await send('GET', '/admin/changes', token)).$2['changes'] as List)
            .single as Map<String, dynamic>;

    test('not by the administrator it is about', () async {
      expect((await listed(asha))['may_cancel'], isFalse);
      expect((await send('DELETE', '/admin/changes/$id', asha)).$1, 403);
      expect(
        (await send('GET', '/admin/changes', ben)).$2['changes'],
        hasLength(1),
      );
    });

    test('by the one who asked', () async {
      expect((await listed(ben))['may_cancel'], isTrue);
      expect((await send('DELETE', '/admin/changes/$id', ben)).$1, 200);
    });

    test('by another it is not about', () async {
      final cyd = await issueTestToken(db, username: 'cyd', issuer: base);
      expect((await listed(cyd))['may_cancel'], isTrue);
      expect((await send('DELETE', '/admin/changes/$id', cyd)).$1, 200);
    });

    test('nor by the second of two a shared phone signs in', () async {
      await db.askAdminChange(
        kind: AdminChangeKind.removePhone,
        targetKey: (await user('cyd')).accountKey,
        targetName: 'cyd, asha',
        detail: {
          'client_id': 'x',
          'targets': [
            (await user('cyd')).accountKey,
            (await user('asha')).accountKey,
          ],
        },
        by: (await user('ben')).accountKey,
        byName: 'ben',
      );
      final second = (await db.adminChanges()).last;
      expect(
        (await send('DELETE', '/admin/changes/${second.id}', asha)).$1,
        403,
      );
    });
  });

  group("a server that sends other people's records:", () {
    const all = ['system/AuditEvent.c', 'system/*.cruds'];

    test('is registered when another administrator approves', () async {
      expect(await registerPhone(newPhone, scopes: all), 202);
      expect(await db.getOAuthClient(newPhone.clientId), isNull);
      final id = (await db.adminChanges()).single.id;
      expect((await send('POST', '/admin/changes/$id/approve', asha)).$1, 403);
      expect((await send('POST', '/admin/changes/$id/approve', ben)).$1, 200);
      expect((await db.getOAuthClient(newPhone.clientId))!.systemScopes, all);
      // The same registration again, as a new name would be.
      expect(await registerPhone(newPhone, scopes: all), 200);
      // Another key on it is another server.
      expect(
        await registerPhone(newPhone, scopes: all, key: await phone()),
        202,
      );
    });

    test('a phone is not made one alone', () async {
      expect(await registerPhone(ownPhone, scopes: all), 202);
      expect(
        (await db.getOAuthClient(ownPhone.clientId))!.systemScopes,
        ['system/AuditEvent.c'],
      );
    });

    test('registered meanwhile under that id: 409', () async {
      expect(await registerPhone(newPhone, scopes: all), 202);
      final id = (await db.adminChanges()).single.id;
      expect(await registerPhone(newPhone), 201);
      expect((await send('POST', '/admin/changes/$id/approve', ben)).$1, 409);
    });

    test('one administrator, with no other, registers it alone', () async {
      await benIsOff();
      expect(await registerPhone(newPhone, scopes: all), 201);
    });
  });

  group('a restore:', () {
    Future<(int, Map<String, dynamic>)> restore(
      Future<void> Function(FhirAntDb from) fill, {
      Future<void> Function(FhirAntDb file)? tamper,
    }) async {
      final from = FhirAntDb(NativeDatabase.memory());
      await from.initialize();
      await fill(from);
      final path = '${dir.path}/b.sqlite';
      await from.copyEncrypted(path, 'correct horse');
      await from.close();
      if (tamper != null) {
        // What a backup does not carry, put in the file by hand.
        final file = FhirAntDb(
          NativeDatabase(
            File(path),
            setup: (raw) => applyStoreCipher(raw, 'correct horse'),
          ),
        );
        await tamper(file);
        await file.close();
      }
      final r = await s.handler(
        Request(
          'POST',
          Uri.parse('$base/\$restore'),
          body: File(path).readAsBytesSync(),
          headers: {
            'x-forwarded-for': '127.0.0.1',
            'authorization': 'Bearer $asha',
            'x-backup-passphrase': 'correct horse',
            'content-type': 'application/octet-stream',
          },
        ),
      );
      return (
        r.statusCode,
        jsonDecode(await r.readAsString()) as Map<String, dynamic>,
      );
    }

    Future<void> plant(
      FhirAntDb from,
      DeviceIdentity phone, {
      List<String> scopes = const ['system/AuditEvent.c'],
    }) =>
        from.putOAuthClient(
          phone.clientId,
          name: 'planted',
          redirectUris: const [],
          jwks: jsonEncode(phone.publicJwks),
          systemScopes: scopes,
          device: true,
        );

    Future<void> approved(FhirAntDb from) async {
      await plant(from, newPhone);
      await from.askPersonOnPhone(mine, newPhone.clientId, 'Mine');
      await from.approvePersonPhone(
        mine,
        newPhone.clientId,
        passwordHash: 'x',
        salt: 'y',
      );
    }

    for (final alone in [false, true]) {
      test(
          'a phone it approved for somebody with an account here asks again'
          '${alone ? ', with one administrator too' : ''}', () async {
        if (alone) await benIsOff();
        expect((await restore(approved)).$1, 200);
        expect(await phoneSignIn(newPhone), isNull);
        expect(
          (await db.personPhone(mine, newPhone.clientId))!.status,
          PersonPhoneStatus.waiting,
        );
        expect(await phoneSignIn(ownPhone), isNotNull);
      });
    }

    test("a server that sends other people's records waits", () async {
      final (code, body) = await restore(
        (from) => plant(from, newPhone, scopes: ['system/*.cruds']),
      );
      expect(code, 200);
      expect('$body', contains('Left out the registration'));
      expect(await db.getOAuthClient(newPhone.clientId), isNull);
      final change = (await db.adminChanges()).single;
      expect(change.kind, AdminChangeKind.relay);
      expect(
        (await send('POST', '/admin/changes/${change.id}/approve', ben)).$1,
        200,
      );
      expect(
        (await db.getOAuthClient(newPhone.clientId))!.systemScopes,
        ['system/*.cruds'],
      );
    });

    test("an account with a server's own role is left out", () async {
      final salt = PasswordHasher.generateSalt();
      final hash = await PasswordHasher.hashPassword(secret, salt);
      final (code, _) = await restore((from) async {
        for (final role in ['device', 'app', 'clinician']) {
          await from.createUser(
            username: 'as-$role',
            passwordHash: hash,
            salt: salt,
            role: role,
            scopes: jsonEncode(['system/*.cruds']),
          );
        }
      });
      expect(code, 200);
      expect(await login('as-device'), isNull);
      expect(await login('as-app'), isNull);
      expect(await login('as-clinician'), isNotNull);
    });

    test('nor is an account with that role here a server', () async {
      await db.createUser(
        username: 'stands-as-server',
        passwordHash: 'x',
        salt: 'y',
        role: 'device',
      );
      final token = await issueTestToken(
        db,
        username: 'stands-as-server',
        scopes: ['system/*.cruds'],
        issuer: base,
      );
      final other = {
        'resourceType': 'Practitioner',
        'id': '00000000-0000-4000-8000-00000000000b',
      };
      await db.updateUserScopes(
        (await user('stands-as-server')).id,
        jsonEncode(['system/*.cruds']),
      );
      final (code, _) =
          await send('PUT', '/Practitioner/${other['id']}', token, other);
      expect(code, 403);
    });

    test('a sign-in code for the other administrator is left out', () async {
      final target = await user('ben');
      final (code, _) = await restore(
        (from) => from.putOAuthClient(
          'hers',
          name: 'hers',
          redirectUris: const ['https://hers.example/cb'],
        ),
        tamper: (file) async {
          await file.customStatement('PRAGMA foreign_keys = OFF');
          await file.createAuthorizationCode(
            code: 'planted',
            clientId: 'hers',
            userId: target.id,
            redirectUri: 'https://hers.example/cb',
            scope: '',
            expiresAt: DateTime.now().add(const Duration(hours: 5)),
            tokenGeneration: target.tokenGeneration,
          );
        },
      );
      expect(code, 200);
      expect(await db.getOAuthClient('hers'), isNotNull);
      final r = await s.handler(
        testRequest(
          'POST',
          '/auth/token',
          headers: {'content-type': 'application/x-www-form-urlencoded'},
          body: Uri(
            queryParameters: {
              'grant_type': 'authorization_code',
              'code': 'planted',
              'redirect_uri': 'https://hers.example/cb',
              'client_id': 'hers',
            },
          ).query,
        ),
      );
      expect(r.statusCode, 400);
      expect(await r.readAsString(), contains('invalid_grant'));
    });

    test('from a JSON file, the log names each note too', () async {
      final bundle = jsonEncode({
        'resourceType': 'Bundle',
        'type': 'collection',
        'entry': [
          for (final id in ['n1', 'n2']) {'resource': noteFor(id).toJson()},
        ],
      });
      final r = await s.handler(
        Request(
          'POST',
          Uri.parse('$base/\$restore'),
          body: utf8.encode(BackupCrypto.encrypt(bundle, 'correct horse')),
          headers: {
            'x-forwarded-for': '127.0.0.1',
            'authorization': 'Bearer $asha',
            'x-backup-passphrase': 'correct horse',
            'content-type': 'application/octet-stream',
          },
        ),
      );
      expect(r.statusCode, 200);
      final said = (await log()).singleWhere(
        (e) => '${e['outcomeDesc']}'.startsWith('Restore added 2 notes'),
      );
      expect(
        about(said),
        containsAll(['DocumentReference/n1', 'DocumentReference/n2']),
      );
    });

    test('the log names each note, account and phone it added', () async {
      await restore((from) async {
        await approved(from);
        final salt = PasswordHasher.generateSalt();
        await from.createUser(
          username: 'brought',
          passwordHash: 'x',
          salt: salt,
        );
        final writer = await issueTestToken(
          from,
          username: 'writer',
          role: 'admin',
        );
        expect(writer, isNotEmpty);
        for (var i = 0; i < 130; i++) {
          await from.saveResource(
            noteFor('n$i'),
          );
        }
      });
      final said = [
        for (final e in await log())
          if ('${e['outcomeDesc']}'.startsWith('Restore added')) e,
      ];
      expect(said, hasLength(2), reason: '100 notes to an entry');
      expect(
        said.expand(about).where((r) => r.startsWith('DocumentRef')),
        {for (var i = 0; i < 130; i++) 'DocumentReference/n$i'},
      );
      for (final e in said) {
        expect(agents(e), ['asha']);
        expect(
          about(e),
          containsAll([
            '${(await user('brought')).id}',
            '${(await user('Mine')).id}',
            newPhone.clientId,
            'Patient/p1',
          ]),
        );
        expect(e['outcomeDesc'], contains('130 notes'));
        expect(e['outcomeDesc'], contains('(waiting)'));
      }
    });
  });

  group('the access log:', () {
    Future<Map<String, dynamic>> last() async => (await log()).lastWhere(
          (e) =>
              (e['agent'] as List).isNotEmpty &&
              !'${e['subtype']}'.contains('search'),
        );

    test('a reset, a code approved, and scopes name the account', () async {
      final id = (await user('Mine')).id;
      await send('POST', '/admin/users/$id/password', asha);
      expect(about(await last()), ['$id']);
      final (_, asked) = await send('POST', '/admin/users/$id/approve', asha, {
        'code': await claim('Mine'),
      });
      var e = await last();
      expect(about(e), ['$id']);
      expect(e['outcomeDesc'], contains('approve the password Mine sent'));
      await send(
        'POST',
        '/admin/changes/${changeOf(asked)}/approve',
        ben,
      );
      e = await last();
      expect(agents(e), ['ben']);
      expect(about(e), ['$id']);
      await send('PUT', '/admin/users/$id/scopes', asha, {'scopes': null});
      expect(about(await last()), ['$id']);
    });

    test('a phone approved, refused or cancelled names person and phone',
        () async {
      await registerPhone(newPhone);
      expect(about(await last()), [newPhone.clientId]);
      await phoneSignIn(newPhone);
      var e = await last();
      expect(agents(e), ['Mine']);
      final id = '${(await user('Mine')).id}';
      expect(about(e), [id, newPhone.clientId]);
      final (_, asked) = await approvePhone(newPhone);
      expect(about(await last()), [id, newPhone.clientId]);
      await send('DELETE', '/admin/changes/${changeOf(asked)}', ben);
      e = await last();
      expect(about(e), [id, newPhone.clientId]);
      expect(e['outcomeDesc'], contains('Cancelled change'));
      await send('POST', '/admin/phone-people/refuse', asha, {
        'person_id': mine,
        'client_id': newPhone.clientId,
      });
      expect(about(await last()), [id, newPhone.clientId]);
    });

    test('what a person does through a phone names the phone', () async {
      final token = await phoneSignIn(ownPhone);
      expect(agents(await last()), ['Mine', 'phone']);
      await send('GET', '/Patient/p1', token);
      final e = await last();
      expect(agents(e), ['Mine', 'phone']);
      final second = (e['agent'] as List).last as Map;
      expect(second['requestor'], isFalse);
      expect(
        ((second['who'] as Map)['identifier'] as Map)['value'],
        ownPhone.clientId,
      );
      await send('GET', '/Patient/p1', asha);
      expect(agents(await last()), ['asha']);
    });
  });
}

/// A signed note about Patient/p1.
fhir.DocumentReference noteFor(String id) => fhir.DocumentReference.fromJson({
      'resourceType': 'DocumentReference',
      'id': id,
      'status': 'current',
      'docStatus': 'final',
      'subject': {'reference': 'Patient/p1'},
      'author': [
        {'reference': 'Practitioner/x'},
      ],
      'authenticator': {'reference': 'Practitioner/x'},
      'content': [
        {
          'attachment': {'contentType': 'text/plain', 'data': 'YQ=='},
        },
      ],
    });
