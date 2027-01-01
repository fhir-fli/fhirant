// Real password hashes (Argon2id) on every login.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// What the server tells the phone app about passwords
/// (`auth/password_watch.dart`): the app keeps its store key locked under
/// each administrator's password, so it must hear a password proven or set,
/// and hear when one is taken away.
class _Heard implements PasswordWatch {
  final events = <String>[];

  @override
  Future<void> proven(User user, String password) async =>
      events.add('proven ${user.username} $password ${user.role}');

  @override
  Future<void> withdrawn(User user) async =>
      events.add('withdrawn ${user.username} ${user.role} '
          '${user.active ? 'active' : 'inactive'}');
}

class _Failing implements PasswordWatch {
  @override
  Future<void> proven(User user, String password) =>
      Future.error(StateError('the vault is gone'));

  @override
  Future<void> withdrawn(User user) =>
      Future.error(StateError('the vault is gone'));
}

void main() {
  late FhirAntDb db;
  late Handler handler;
  late Directory exportDir;
  late _Heard heard;
  late String adminToken;
  late String secondAdminToken;
  late int aliceId;
  const alicePassword = 'alice-password-1';

  Future<void> start(PasswordWatch watch) async {
    exportDir = await Directory.systemTemp.createTemp('watch');
    final server = await createTestServer(
      exportDir: exportDir.path,
      passwordWatch: watch,
    );
    db = server.db;
    handler = server.handler;
    adminToken = await issueTestToken(
      db,
      username: 'admin-one',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    secondAdminToken = await issueTestToken(
      db,
      username: 'admin-two',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    final salt = PasswordHasher.generateSalt();
    aliceId = await db.createUser(
      username: 'alice-user',
      passwordHash: await PasswordHasher.hashPassword(alicePassword, salt),
      salt: salt,
      role: 'admin',
    );
  }

  tearDown(() async {
    await db.close();
    await exportDir.delete(recursive: true);
  });

  Future<(int, Map<String, dynamic>)> send(
    String method,
    String path, {
    String? token,
    Object? body,
  }) async {
    final r = await handler(
      testRequest(
        method,
        path,
        authToken: token,
        headers: {if (body != null) 'content-type': 'application/json'},
        body: body == null ? null : jsonEncode(body),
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

  group('with a watch', () {
    setUp(() async {
      heard = _Heard();
      await start(heard);
    });

    test('a sign-in tells it the password; a wrong one tells it nothing',
        () async {
      final (bad, _) = await send(
        'POST',
        '/auth/login',
        body: {'username': 'alice-user', 'password': 'not-her-password'},
      );
      expect(bad, 401);
      expect(heard.events, isEmpty);
      final (ok, _) = await send(
        'POST',
        '/auth/login',
        body: {'username': 'alice-user', 'password': alicePassword},
      );
      expect(ok, 200);
      expect(heard.events, ['proven alice-user $alicePassword admin']);
    });

    test('a password change tells it the new password, never the old',
        () async {
      final (_, session) = await send(
        'POST',
        '/auth/login',
        body: {'username': 'alice-user', 'password': alicePassword},
      );
      heard.events.clear();
      final (status, _) = await send(
        'POST',
        '/auth/password',
        token: session['token'] as String,
        body: {
          'current_password': alicePassword,
          'new_password': 'alice-password-2',
        },
      );
      expect(status, 200);
      expect(heard.events, ['proven alice-user alice-password-2 admin']);
    });

    test('a reset, a switch-off and a new role take it away', () async {
      // Alice is an administrator: with three, each change to her is asked
      // for by one and made when another approves it (Grey 2026-12-31).
      Future<int> made(String method, String path, [Object? body]) async {
        final before = heard.events.length;
        final (status, said) =
            await send(method, path, token: adminToken, body: body);
        if (status != 202) return status;
        expect(heard.events, hasLength(before), reason: 'nothing yet');
        final id = (said['change'] as Map)['id'] as int;
        return (await send(
          'POST',
          '/admin/changes/$id/approve',
          token: secondAdminToken,
          body: const <String, Object?>{},
        ))
            .$1;
      }

      expect(await made('POST', '/admin/users/$aliceId/password'), 200);
      expect(await made('POST', '/admin/users/$aliceId/deactivate'), 200);
      expect(await made('POST', '/admin/users/$aliceId/activate'), 200);
      expect(
        await made('PUT', '/admin/users/$aliceId/role', {'role': 'admin'}),
        200,
      );
      expect(
        await made('PUT', '/admin/users/$aliceId/role', {'role': 'clinician'}),
        200,
      );
      // Switching on and keeping the same role take nothing away.
      expect(heard.events, [
        'withdrawn alice-user admin active',
        'withdrawn alice-user admin inactive',
        'withdrawn alice-user clinician active',
      ]);
    });
  });

  test('a watch that fails does not fail the sign-in', () async {
    await start(_Failing());
    final (ok, body) = await send(
      'POST',
      '/auth/login',
      body: {'username': 'alice-user', 'password': alicePassword},
    );
    expect(ok, 200);
    expect(body['token'], isA<String>());
  });
}
