import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/services/backup_service.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The administrators protect themselves (Grey 2026-12-31): with two or
/// more who count, a change that gives or takes administrator control is
/// asked for by one (202) and made when another approves it. The one who
/// asked may not approve; the account it is about may, as its consent;
/// any administrator cancels; a change ends after 24 hours. With one
/// administrator, they act alone.
///
/// NIST SP 800-53 Rev 5 AC-5, AC-6(5), AC-2(7); AWS Multi-party approval
/// ("self-protecting", "24-hour workflow"), read 2026-12-31.
void main() {
  late ({FhirAntDb db, Handler handler, FhirAntServer server}) s;
  late String asha;
  late String ben;

  setUp(() async {
    s = await createTestServer(maxRequests: 100000);
    asha = await issueTestToken(s.db, username: 'asha', role: 'admin');
    ben = await issueTestToken(s.db, username: 'ben', role: 'admin');
  });

  tearDown(() async {
    await s.server.stop();
    await s.db.close();
  });

  Future<Response> send(
    String method,
    String path,
    String? token, [
    Object? body,
  ]) async =>
      s.handler(
        testRequest(
          method,
          path,
          authToken: token,
          headers: {'content-type': 'application/json'},
          body: body == null ? null : jsonEncode(body),
        ),
      );

  Future<Map<String, dynamic>> json(Response r) async =>
      jsonDecode(await r.readAsString()) as Map<String, dynamic>;

  Future<User> user(String username) async =>
      (await s.db.getUserByUsername(username))!;

  Future<List<Map<String, dynamic>>> waiting(String token) async {
    final r = await send('GET', '/admin/changes', token);
    expect(r.statusCode, 200);
    return ((await json(r))['changes'] as List).cast<Map<String, dynamic>>();
  }

  Future<Response> approve(String token, int id) =>
      send('POST', '/admin/changes/$id/approve', token, const {});

  /// The owner of [username] sends a password; the code they are shown.
  Future<String> claim(String username) async {
    final r = await send('POST', '/auth/claim', null, {
      'username': username,
      'new_password': 'Own-pass-of-$username-7q',
    });
    final said = await r.readAsString();
    expect(r.statusCode, 202, reason: said);
    return (jsonDecode(said) as Map)['code'] as String;
  }

  /// An account made by [by] with [role], waiting for its owner.
  Future<void> register(String by, String username, String role) async {
    final r = await send('POST', '/auth/register', by, {
      'username': username,
      'role': role,
    });
    expect(r.statusCode, 201, reason: await r.readAsString());
  }

  /// One path that gives or takes administrator control: its name, how
  /// [by] starts it, whether it was made, and whether the account it is
  /// about is an administrator who counts (then, beside asha, two count
  /// and it waits even when ben is gone).
  final paths = <(
    String,
    Future<void> Function() setup,
    Future<Response> Function(String by) start,
    Future<bool> Function() made,
    bool,
  )>[
    (
      'make a clinician an administrator',
      () => issueTestToken(s.db, username: 'nurse'),
      (by) async => send(
            'PUT',
            '/admin/users/${(await user('nurse')).id}/role',
            by,
            {'role': 'admin'},
          ),
      () async => (await user('nurse')).role == 'admin',
      false
    ),
    (
      'make an administrator a clinician',
      () => issueTestToken(s.db, username: 'carol', role: 'admin'),
      (by) async => send(
            'PUT',
            '/admin/users/${(await user('carol')).id}/role',
            by,
            {'role': 'clinician'},
          ),
      () async => (await user('carol')).role == 'clinician',
      true
    ),
    (
      'switch an administrator off',
      () => issueTestToken(s.db, username: 'carol', role: 'admin'),
      (by) async => send(
            'POST',
            '/admin/users/${(await user('carol')).id}/deactivate',
            by,
          ),
      () async => !(await user('carol')).active,
      true
    ),
    (
      'switch an administrator on',
      () async {
        await issueTestToken(s.db, username: 'carol', role: 'admin');
        await s.db.deactivateUser((await user('carol')).id);
      },
      (by) async =>
          send('POST', '/admin/users/${(await user('carol')).id}/activate', by),
      () async => (await user('carol')).active,
      false
    ),
    (
      "reset an administrator's password",
      () => issueTestToken(s.db, username: 'carol', role: 'admin'),
      (by) async =>
          send('POST', '/admin/users/${(await user('carol')).id}/password', by),
      () async => (await user('carol')).awaitingOwnerUntil != null,
      true
    ),
    (
      "approve the password an administrator's owner sent",
      () async {
        await register(asha, 'carol', 'admin');
      },
      (by) async {
        final code = await claim('carol');
        return send(
          'POST',
          '/admin/users/${(await user('carol')).id}/approve',
          by,
          {'code': code},
        );
      },
      () async => (await user('carol')).awaitingOwnerUntil == null,
      false
    ),
    (
      'let a phone sync as a new administrator',
      () async {
        await s.db.askPersonOnPhone('urn:uuid:p-carol', 'phone-1', 'Carol');
      },
      (by) => send('POST', '/admin/phone-people/approve', by, {
            'person_id': 'urn:uuid:p-carol',
            'client_id': 'phone-1',
            'role': 'admin',
          }),
      () async =>
          (await s.db.personPhone('urn:uuid:p-carol', 'phone-1'))!.status ==
          PersonPhoneStatus.approved,
      false
    ),
    (
      'let another phone sync as a person who is an administrator',
      () async {
        // A phone registered as a device: Carol signs in by it.
        await s.db.putOAuthClient(
          'phone-1',
          name: 'Carol phone',
          redirectUris: const [],
          device: true,
        );
        await s.db.askPersonOnPhone('urn:uuid:p-carol', 'phone-1', 'Carol');
        await s.db.approvePersonPhone(
          'urn:uuid:p-carol',
          'phone-1',
          passwordHash: 'x',
          salt: 'y',
          role: 'admin',
        );
        await s.db.askPersonOnPhone('urn:uuid:p-carol', 'phone-2', 'Carol');
      },
      (by) => send('POST', '/admin/phone-people/approve', by, {
            'person_id': 'urn:uuid:p-carol',
            'client_id': 'phone-2',
            // Ignored for a person with an account: theirs stands.
            'role': 'clinician',
          }),
      () async =>
          (await s.db.personPhone('urn:uuid:p-carol', 'phone-2'))!.status ==
          PersonPhoneStatus.approved,
      true
    ),
  ];

  for (final (name, setup, start, made, targetCounts) in paths) {
    group('$name:', () {
      test(
          'with two administrators it is asked for and waits; the one who '
          'asked cannot approve it; another does, and it is made', () async {
        await setup();
        final asked = await start(asha);
        final body = await json(asked);
        expect(asked.statusCode, 202, reason: '$body');
        expect(await made(), isFalse);
        final change = body['change'] as Map<String, dynamic>;
        expect(change['requested_by'], 'asha');
        expect(change['detail'], isNot(contains('code')));
        final id = change['id'] as int;
        expect([for (final c in await waiting(ben)) c['id']], [id]);

        final own = await approve(asha, id);
        expect(own.statusCode, 403, reason: await own.readAsString());
        expect(await made(), isFalse);
        expect(await waiting(ben), hasLength(1));

        final other = await approve(ben, id);
        expect(other.statusCode, 200, reason: await other.readAsString());
        expect(await made(), isTrue);
        expect(await waiting(ben), isEmpty);
        // Made once: approving again finds nothing.
        expect((await approve(ben, id)).statusCode, 404);
      });

      if (!targetCounts) {
        test('with one administrator, they make it alone', () async {
          await s.db.deactivateUser((await user('ben')).id);
          await setup();
          final r = await start(asha);
          expect(r.statusCode, 200, reason: await r.readAsString());
          expect(await made(), isTrue);
          expect(await waiting(asha), isEmpty);
        });
      } else {
        test(
            'with that administrator the only other, it waits, and that '
            'administrator may approve it', () async {
          await s.db.deactivateUser((await user('ben')).id);
          await setup();
          final r = await start(asha);
          final body = await json(r);
          expect(r.statusCode, 202, reason: '$body');
          final id = (body['change'] as Map)['id'] as int;
          // The administrator it is about: carol, or the phone's person.
          final target = await s.db.getUserByUsername('carol') ??
              (await s.db.getUserByPersonId('urn:uuid:p-carol'))!;
          final carol = await issueTestToken(s.db, username: target.username);
          final yes = await approve(carol, id);
          expect(yes.statusCode, 200, reason: await yes.readAsString());
          expect(await made(), isTrue);
        });
      }
    });
  }

  test(
      'the measured hole is closed: an administrator registers two '
      'administrators, and neither can sign in until another approves its '
      'password', () async {
    await register(asha, 'sock-1', 'admin');
    await register(asha, 'sock-2', 'admin');
    for (final sock in ['sock-1', 'sock-2']) {
      final code = await claim(sock);
      final r = await send(
        'POST',
        '/admin/users/${(await user(sock)).id}/approve',
        asha,
        {'code': code},
      );
      expect(r.statusCode, 202, reason: await r.readAsString());
      expect((await user(sock)).awaitingOwnerUntil, isNotNull);
    }
    expect(await s.db.countedAdministrators(), 2);
  });

  test(
      'what does not give or take administrator control is made at once '
      'with two administrators', () async {
    await issueTestToken(s.db, username: 'nurse');
    final id = (await user('nurse')).id;
    for (final (method, path, body) in [
      ('PUT', '/admin/users/$id/role', {'role': 'registration'}),
      ('POST', '/admin/users/$id/deactivate', null),
      ('POST', '/admin/users/$id/activate', null),
      ('POST', '/admin/users/$id/password', null),
    ]) {
      final r = await send(method, path, asha, body);
      expect(r.statusCode, 200, reason: '$path ${await r.readAsString()}');
    }
    final code = await claim('nurse');
    final r = await send('POST', '/admin/users/$id/approve', asha, {
      'code': code,
    });
    expect(r.statusCode, 200, reason: await r.readAsString());
    // An administrator's own role given again is no change of control.
    final same = await send(
      'PUT',
      '/admin/users/${(await user('ben')).id}/role',
      asha,
      {'role': 'admin'},
    );
    expect(same.statusCode, 200);
    expect(await waiting(asha), isEmpty);
  });

  test(
      'the account a change is about may approve it, as its consent: an '
      'administrator steps down', () async {
    final asked = await send(
      'PUT',
      '/admin/users/${(await user('ben')).id}/role',
      asha,
      {'role': 'clinician'},
    );
    expect(asked.statusCode, 202);
    final id = ((await json(asked))['change'] as Map)['id'] as int;
    final r = await approve(ben, id);
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect((await user('ben')).role, 'clinician');
  });

  // Review 2026-12-31: the last-administrator rule counted an
  // administrator nobody can sign in as.
  test(
      'beside an administrator waiting for its owner, the one who counts '
      'cannot demote or switch off themself, nor be reset', () async {
    await s.db.deactivateUser((await user('ben')).id);
    await register(asha, 'carol', 'admin');
    expect(await s.db.countedAdministrators(), 1);
    final id = (await user('asha')).id;
    for (final (method, path, body) in [
      ('PUT', '/admin/users/$id/role', {'role': 'clinician'}),
      ('POST', '/admin/users/$id/deactivate', null),
    ]) {
      final r = await send(method, path, asha, body);
      expect(r.statusCode, 409, reason: '$path ${await r.readAsString()}');
    }
    expect(
      await s.db.awaitOwner(id, 'h', 's', DateTime.now().add(Duration.zero)),
      isFalse,
    );
    expect(await s.db.countedAdministrators(), 1);
  });

  test(
      'two changes that together would leave no administrator: the second '
      'is refused when approved', () async {
    final offBen = await send(
      'POST',
      '/admin/users/${(await user('ben')).id}/deactivate',
      asha,
    );
    final offAsha = await send(
      'POST',
      '/admin/users/${(await user('asha')).id}/deactivate',
      ben,
    );
    final idBen = ((await json(offBen))['change'] as Map)['id'] as int;
    final idAsha = ((await json(offAsha))['change'] as Map)['id'] as int;
    // Asha approves being switched off herself; Ben is left.
    expect((await approve(asha, idAsha)).statusCode, 200);
    final r = await approve(ben, idBen);
    expect(r.statusCode, 409, reason: await r.readAsString());
    expect((await user('ben')).active, isTrue);
  });

  test(
      'any administrator cancels; a cancelled, ended or unknown change is '
      '404', () async {
    await issueTestToken(s.db, username: 'nurse');
    final path = '/admin/users/${(await user('nurse')).id}/role';
    final a = await send('PUT', path, asha, {'role': 'admin'});
    final id = ((await json(a))['change'] as Map)['id'] as int;
    expect((await send('DELETE', '/admin/changes/$id', ben)).statusCode, 200);
    expect((await approve(ben, id)).statusCode, 404);
    expect((await send('DELETE', '/admin/changes/$id', ben)).statusCode, 404);

    final b = await send('PUT', path, asha, {'role': 'admin'});
    final id2 = ((await json(b))['change'] as Map)['id'] as int;
    expect(id2, greaterThan(id));
    await s.db.customStatement(
      'UPDATE admin_change SET requested_at = requested_at - 86401',
    );
    expect(await waiting(ben), isEmpty);
    expect((await approve(ben, id2)).statusCode, 404);
    expect((await user('nurse')).role, 'clinician');
    expect((await approve(ben, 999)).statusCode, 404);
    expect((await approve(ben, 0)).statusCode, 404);
    expect(
      (await send('POST', '/admin/changes/x/approve', ben, const {}))
          .statusCode,
      404,
    );
  });

  test(
      'who is not another administrator: a clinician, an administrator '
      'switched off, one waiting for its owner', () async {
    await issueTestToken(s.db, username: 'nurse');
    final path = '/admin/users/${(await user('nurse')).id}/role';
    final a = await send('PUT', path, asha, {'role': 'admin'});
    final id = ((await json(a))['change'] as Map)['id'] as int;
    final clinician = await issueTestToken(s.db, username: 'doc');
    for (final r in [
      await approve(clinician, id),
      await send('GET', '/admin/changes', clinician),
      await send('DELETE', '/admin/changes/$id', clinician),
    ]) {
      expect(r.statusCode, 403);
    }
    await register(asha, 'new-admin', 'admin');
    expect(
      (await s.db.takeAdminChange(id, by: (await user('new-admin')).accountKey))
          .outcome,
      AdminChangeTake.notAnother,
    );
    await s.db.deactivateUser((await user('ben')).id);
    expect(
      (await s.db.takeAdminChange(id, by: (await user('ben')).accountKey))
          .outcome,
      AdminChangeTake.notAnother,
    );
    expect(await s.db.adminChanges(), hasLength(1));
  });

  test(
      "an administrator's password approval: the code is checked when it "
      'is asked; a code from before the owner sent again drops nothing',
      () async {
    await register(asha, 'carol', 'admin');
    final id = (await user('carol')).id;
    final dropped = await claim('carol');
    final wrong = await send('POST', '/admin/users/$id/approve', asha, {
      'code': dropped == 'BCDFGHJK' ? 'BCDFGHJL' : 'BCDFGHJK',
    });
    expect(wrong.statusCode, 400, reason: await wrong.readAsString());
    expect(await waiting(ben), isEmpty);
    // What the owner sent is dropped, as for any account: its code is
    // refused now.
    final late =
        await send('POST', '/admin/users/$id/approve', asha, {'code': dropped});
    expect(late.statusCode, 409);

    final first = await claim('carol');
    final asked =
        await send('POST', '/admin/users/$id/approve', asha, {'code': first});
    expect(asked.statusCode, 202);
    final change = ((await json(asked))['change'] as Map)['id'] as int;
    final second = await claim('carol');
    final r = await approve(ben, change);
    expect(r.statusCode, 409, reason: await r.readAsString());
    expect((await user('carol')).awaitingOwnerUntil != null, isTrue);
    // What the owner sent last still waits, and its own code approves it.
    final again =
        await send('POST', '/admin/users/$id/approve', asha, {'code': second});
    expect(again.statusCode, 202);
    final id2 = ((await json(again))['change'] as Map)['id'] as int;
    expect((await approve(ben, id2)).statusCode, 200);
    expect((await user('carol')).awaitingOwnerUntil != null, isFalse);
  });

  test('the access log says which change was asked for and approved', () async {
    await issueTestToken(s.db, username: 'nurse');
    final a = await send(
        'PUT', '/admin/users/${(await user('nurse')).id}/role', asha, {
      'role': 'admin',
    });
    final id = ((await json(a))['change'] as Map)['id'] as int;
    expect((await approve(ben, id)).statusCode, 200);
    await s.server.auditQueue.drain();
    final said = [
      for (final e in await s.db.getResourcesByType(
        fhir.R4ResourceType.AuditEvent,
      ))
        (e as fhir.AuditEvent).outcomeDesc?.valueString,
    ].whereType<String>().toList();
    expect(said, contains('Asked change $id: make nurse an administrator'));
    expect(
      said,
      contains('Approved change $id, asked by asha: make nurse an '
          'administrator (made)'),
    );
  });

  test(
      'an approval first tries to send the access log to the receiving '
      'server, so the ask is there before the change is made', () async {
    // Nothing listens at port 1: the send is tried and fails, and the
    // store keeps the try.
    await s.db.setAuditForwardingReceiver('https://127.0.0.1:1');
    await issueTestToken(s.db, username: 'nurse');
    final a = await send(
        'PUT', '/admin/users/${(await user('nurse')).id}/role', asha, {
      'role': 'admin',
    });
    final id = ((await json(a))['change'] as Map)['id'] as int;
    await s.server.auditQueue.drain();
    expect((await s.db.auditForwarding())!.lastAttempt, isNull);
    expect((await approve(ben, id)).statusCode, 200);
    final tried = await s.db.auditForwarding();
    expect(tried!.lastAttempt, isNotNull);
    expect(tried.lastError, isNotNull);
  });

  test(
      'a change past 24 hours cannot be approved, though nobody listed '
      'what waits first', () async {
    await issueTestToken(s.db, username: 'nurse');
    final a = await send(
        'PUT', '/admin/users/${(await user('nurse')).id}/role', asha, {
      'role': 'admin',
    });
    final id = ((await json(a))['change'] as Map)['id'] as int;
    await s.db.customStatement(
      'UPDATE admin_change SET requested_at = requested_at - 86401',
    );
    expect((await approve(ben, id)).statusCode, 404);
    expect((await user('nurse')).role, 'clinician');
  });

  group('an administrator a phone approval made:', () {
    /// Registers [client] as a phone: a person signs in by it only while
    /// it is a device (client_credentials.dart).
    Future<void> phone(String client) => s.db.putOAuthClient(
          client,
          name: 'Phone $client',
          redirectUris: const [],
          device: true,
        );

    Future<void> phoneAdmin() async {
      await phone('phone-1');
      await s.db.askPersonOnPhone('urn:uuid:p-carol', 'phone-1', 'Carol');
      await s.db.approvePersonPhone(
        'urn:uuid:p-carol',
        'phone-1',
        passwordHash: 'x',
        salt: 'y',
        role: 'admin',
      );
    }

    test('counts while its phone is approved', () async {
      await phoneAdmin();
      expect(await s.db.countedAdministrators(), 3);
    });

    test(
        'counts no more once its only phone is refused: nobody can sign in '
        'as it, and the two others are not held up by it', () async {
      await phoneAdmin();
      await s.db.refusePersonPhone('urn:uuid:p-carol', 'phone-1');
      expect(await s.db.countedAdministrators(), 2);
      await s.db.deactivateUser((await user('ben')).id);
      expect(await s.db.countedAdministrators(), 1);
      // Asha is the one administrator who counts: she acts alone.
      final r = await send(
        'PUT',
        '/admin/users/${(await user('Carol')).id}/role',
        asha,
        {'role': 'clinician'},
      );
      expect(r.statusCode, 200, reason: await r.readAsString());
    });

    // Review 2026-12-31: refusing or removing that phone took carol out
    // of the count with no second administrator; asha then acted alone.
    for (final (how, take) in [
      (
        'refusing its only phone',
        (String token) => send('POST', '/admin/phone-people/refuse', token, {
              'person_id': 'urn:uuid:p-carol',
              'client_id': 'phone-1',
            }),
      ),
      (
        'removing its only phone',
        (String token) => send('DELETE', '/admin/clients/phone-1', token),
      ),
    ]) {
      test(
          'with asha and it the two who count, $how waits for another '
          'administrator; it may approve it, as its consent', () async {
        await s.db.deactivateUser((await user('ben')).id);
        await s.db.putOAuthClient(
          'phone-1',
          name: 'Carol phone',
          redirectUris: const [],
          device: true,
        );
        await phoneAdmin();
        expect(await s.db.countedAdministrators(), 2);
        final r = await take(asha);
        final body = await json(r);
        expect(r.statusCode, 202, reason: '$body');
        expect(await s.db.countedAdministrators(), 2);
        expect(
          (await s.db.personPhone('urn:uuid:p-carol', 'phone-1'))!.status,
          PersonPhoneStatus.approved,
        );
        final id = (body['change'] as Map)['id'] as int;
        expect((await approve(asha, id)).statusCode, 403);
        final carol = await issueTestToken(s.db, username: 'Carol');
        final yes = await approve(carol, id);
        expect(
          yes.statusCode,
          anyOf(200, 204),
          reason: await yes.readAsString(),
        );
        expect(await s.db.countedAdministrators(), 1);
      });

      test('$how of the only administrator who counts is refused', () async {
        await s.db.putOAuthClient(
          'phone-1',
          name: 'Carol phone',
          redirectUris: const [],
          device: true,
        );
        await phoneAdmin();
        await s.db.deactivateUser((await user('ben')).id);
        await s.db.deactivateUser((await user('asha')).id);
        expect(await s.db.countedAdministrators(), 1);
        final carol = await issueTestToken(s.db, username: 'Carol');
        final r = await take(carol);
        expect(r.statusCode, 409, reason: await r.readAsString());
        expect(await s.db.countedAdministrators(), 1);
      });
    }

    test("a phone that is no administrator's only one is refused at once",
        () async {
      await phoneAdmin();
      await phone('phone-2');
      await s.db.askPersonOnPhone('urn:uuid:p-carol', 'phone-2', 'Carol');
      await s.db.approvePersonPhone(
        'urn:uuid:p-carol',
        'phone-2',
        passwordHash: 'x',
        salt: 'y',
      );
      final r = await send('POST', '/admin/phone-people/refuse', asha, {
        'person_id': 'urn:uuid:p-carol',
        'client_id': 'phone-1',
      });
      expect(r.statusCode, 200, reason: await r.readAsString());
      expect(await s.db.countedAdministrators(), 3);
    });

    test('counts again once the recovery gives it a password', () async {
      await phoneAdmin();
      await s.db.refusePersonPhone('urn:uuid:p-carol', 'phone-1');
      expect(await s.db.countedAdministrators(), 2);
      await s.db.recoverPassword((await user('Carol')).id, 'h', 's');
      expect(await s.db.countedAdministrators(), 3);
    });

    test(
        'counts again once its owner sets a password of their own, though '
        'no phone is approved', () async {
      await phoneAdmin();
      await s.db.refusePersonPhone('urn:uuid:p-carol', 'phone-1');
      await s.db.deactivateUser((await user('ben')).id);
      final id = (await user('Carol')).id;
      expect(
        (await send('POST', '/admin/users/$id/password', asha)).statusCode,
        200,
      );
      final code = await claim('Carol');
      final r = await send('POST', '/admin/users/$id/approve', asha, {
        'code': code,
      });
      expect(r.statusCode, 200, reason: await r.readAsString());
      expect(await s.db.countedAdministrators(), 2);
    });
  });

  // Review 2026-12-31: an administrator approved their own device alone
  // as a clinician's phone, then asked to make the clinician an
  // administrator; the other approved "make … an administrator" with no
  // word of the phone.
  group(
      'making an account an administrator, with the phones it signs in '
      'by:', () {
    Future<User> phoneClinician() async {
      await s.db.putOAuthClient(
        'device-e',
        name: 'Ward 3 tablet',
        redirectUris: const [],
        device: true,
      );
      await s.db.askPersonOnPhone('urn:uuid:p-dan', 'device-e', 'Dan');
      return s.db.approvePersonPhone(
        'urn:uuid:p-dan',
        'device-e',
        passwordHash: 'x',
        salt: 'y',
      );
    }

    test('the ask and the access log name each phone', () async {
      final dan = await phoneClinician();
      final r = await send('PUT', '/admin/users/${dan.id}/role', asha, {
        'role': 'admin',
      });
      final body = await json(r);
      expect(r.statusCode, 202, reason: '$body');
      final change = body['change'] as Map;
      final phones = (change['detail'] as Map)['phones'] as List;
      expect(phones, hasLength(1));
      expect((phones.single as Map)['client_id'], 'device-e');
      expect((phones.single as Map)['name'], 'Ward 3 tablet');
      await s.server.auditQueue.drain();
      final said = [
        for (final e in await s.db.getResourcesByType(
          fhir.R4ResourceType.AuditEvent,
        ))
          (e as fhir.AuditEvent).outcomeDesc?.valueString,
      ].whereType<String>().join('\n');
      expect(said, contains('Ward 3 tablet (device-e)'));
    });

    test(
        'a phone approved for it after the ask: the approval is refused, to '
        'be asked again', () async {
      final dan = await phoneClinician();
      final r = await send('PUT', '/admin/users/${dan.id}/role', asha, {
        'role': 'admin',
      });
      final id = ((await json(r))['change'] as Map)['id'] as int;
      await s.db.putOAuthClient(
        'device-f',
        name: 'Another',
        redirectUris: const [],
        device: true,
      );
      await s.db.askPersonOnPhone('urn:uuid:p-dan', 'device-f', 'Dan');
      await s.db.approvePersonPhone(
        'urn:uuid:p-dan',
        'device-f',
        passwordHash: 'x',
        salt: 'y',
      );
      final yes = await approve(ben, id);
      expect(yes.statusCode, 409, reason: await yes.readAsString());
      expect((await s.db.getUserById(dan.id))!.role, 'clinician');
    });

    test('the same phones when approved: it is made', () async {
      final dan = await phoneClinician();
      final r = await send('PUT', '/admin/users/${dan.id}/role', asha, {
        'role': 'admin',
      });
      final id = ((await json(r))['change'] as Map)['id'] as int;
      expect((await approve(ben, id)).statusCode, 200);
      expect((await s.db.getUserById(dan.id))!.role, 'admin');
    });
  });

  group('a restore:', () {
    late Directory dir;
    late String path;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('admin_change');
      final from = FhirAntDb(NativeDatabase.memory());
      await from.initialize();
      await issueTestToken(from, username: 'from-backup', role: 'admin');
      await issueTestToken(from, username: 'nurse-from-backup');
      path = '${dir.path}/b.sqlite';
      await from.copyEncrypted(path, 'correct horse');
      await from.close();
    });

    tearDown(() => dir.deleteSync(recursive: true));

    Future<void> restore(FhirAntDb db, {Restorer? by}) =>
        BackupService.restoreFile(
          db,
          path,
          passphrase: 'correct horse',
          restoredBy: by,
        );

    Future<Restorer> as(String username) async {
      final u = await user(username);
      return Restorer(accountKey: u.accountKey, name: u.username);
    }

    test(
        'with two administrators, an administrator it brings comes switched '
        'off, and switching it on waits for another', () async {
      await restore(s.db, by: await as('asha'));
      expect((await user('from-backup')).active, isFalse);
      expect((await user('nurse-from-backup')).active, isTrue);
      final changes = await waiting(ben);
      expect(changes.single['kind'], 'active');
      expect(changes.single['target'], 'from-backup');
      expect(changes.single['requested_by'], 'asha');
      final id = changes.single['id'] as int;
      expect((await approve(asha, id)).statusCode, 403);
      expect((await approve(ben, id)).statusCode, 200);
      expect((await user('from-backup')).active, isTrue);
    });

    test('with one administrator restoring, it stands', () async {
      await s.db.deactivateUser((await user('ben')).id);
      await restore(s.db, by: await as('asha'));
      expect((await user('from-backup')).active, isTrue);
      expect(await s.db.adminChanges(), isEmpty);
    });

    test(
        'with one administrator, a restore by no administrator brings it '
        'switched off, asking nothing; that administrator switches it on',
        () async {
      await s.db.deactivateUser((await user('ben')).id);
      await restore(s.db);
      expect((await user('from-backup')).active, isFalse);
      expect(await s.db.adminChanges(), isEmpty);
      final on = await send(
        'POST',
        '/admin/users/${(await user('from-backup')).id}/activate',
        asha,
      );
      expect(on.statusCode, 200, reason: await on.readAsString());
      expect((await user('from-backup')).active, isTrue);
    });

    // Review 2026-12-31: an administrator registered an app with system
    // scopes, restored an administrator of their own through it, and
    // approved the change asked in nobody's name alone.
    for (final (who, by) in [
      (
        'no account',
        () async => const Restorer(
              accountKey: Restorer.nobody,
              name: 'a restore by no account here',
            )
      ),
      (
        'a clinician',
        () async {
          await issueTestToken(s.db, username: 'doc');
          return as('doc');
        }
      ),
      (
        'an administrator switched off',
        () async {
          await issueTestToken(s.db, username: 'carol', role: 'admin');
          await s.db.deactivateUser((await user('carol')).id);
          return as('carol');
        }
      ),
    ]) {
      test(
          'with two administrators, a restore by $who brings it switched '
          'off, asking nothing: switching it on is asked by one and approved '
          'by the other', () async {
        await restore(s.db, by: await by());
        expect((await user('from-backup')).active, isFalse);
        expect(await s.db.adminChanges(), isEmpty);
        final on = await send(
          'POST',
          '/admin/users/${(await user('from-backup')).id}/activate',
          asha,
        );
        final body = await json(on);
        expect(on.statusCode, 202, reason: '$body');
        final id = (body['change'] as Map)['id'] as int;
        expect((await approve(asha, id)).statusCode, 403);
        expect((await user('from-backup')).active, isFalse);
        expect((await approve(ben, id)).statusCode, 200);
        expect((await user('from-backup')).active, isTrue);
      });
    }

    test('onto a store with no administrator, it stands', () async {
      final empty = FhirAntDb(NativeDatabase.memory());
      await empty.initialize();
      addTearDown(empty.close);
      await BackupService.restoreFile(
        empty,
        path,
        passphrase: 'correct horse',
      );
      expect((await empty.getUserByUsername('from-backup'))!.active, isTrue);
      expect(await empty.adminChanges(), isEmpty);
    });

    test(
        'a phone it lets sync as an administrator here asks again; one '
        'already approved here stays', () async {
      await s.db.askPersonOnPhone('urn:uuid:p-asha', 'phone-1', 'Asha');
      await s.db.customStatement(
        "UPDATE users SET person_id = 'urn:uuid:p-asha' WHERE username = "
        "'asha'",
      );
      await s.db.customStatement(
        "UPDATE person_phones SET status = 'approved'",
      );
      final from = FhirAntDb(NativeDatabase.memory());
      await from.initialize();
      addTearDown(from.close);
      await from.askPersonOnPhone('urn:uuid:p-asha', 'phone-1', 'Asha');
      await from.askPersonOnPhone('urn:uuid:p-asha', 'planted', 'Asha');
      await from.customStatement(
        "UPDATE person_phones SET status = 'approved'",
      );
      final planted = '${dir.path}/p.sqlite';
      await from.copyEncrypted(planted, 'correct horse');
      await BackupService.restoreFile(
        s.db,
        planted,
        passphrase: 'correct horse',
        restoredBy: await as('ben'),
      );
      expect(
        (await s.db.personPhone('urn:uuid:p-asha', 'planted'))!.status,
        PersonPhoneStatus.waiting,
      );
      expect(
        (await s.db.personPhone('urn:uuid:p-asha', 'phone-1'))!.status,
        PersonPhoneStatus.approved,
      );
    });

    test('a backup carries no waiting change', () async {
      final from = FhirAntDb(NativeDatabase.memory());
      await from.initialize();
      addTearDown(from.close);
      await from.askAdminChange(
        kind: AdminChangeKind.role,
        targetKey: 'k',
        targetName: 'planted',
        detail: const {'role': 'admin'},
        by: 'someone',
        byName: 'someone',
      );
      final planted = '${dir.path}/c.sqlite';
      await from.copyEncrypted(planted, 'correct horse');
      await BackupService.restoreFile(
        s.db,
        planted,
        passphrase: 'correct horse',
        restoredBy: await as('asha'),
      );
      expect(await s.db.adminChanges(), isEmpty);
    });
  });
}
