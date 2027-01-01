import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/services/backup_service.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The receiving server (the level above: the cloud server from the main
/// server, the main server from a phone running fhirant) is stored once
/// and changed only with a second administrator (Grey 2026-12-30). This
/// server sends it every record and takes what it sends down as the
/// level above's, so one administrator alone must not be able to name
/// another: not by changing the stored address, not by clearing it and
/// setting it again, not through an account they stand behind.
///
/// NIST SP 800-53 Rev 5 (read 2026-12-28): CA-3 (exchanges between
/// systems are approved), CM-5 (access restrictions for change), AC-5
/// (separation of duties).
void main() {
  const first = 'https://cloud.example.org';
  const next = 'https://other.example.org';
  const pin = 'ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:'
      'ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89';

  late ({FhirAntDb db, Handler handler, FhirAntServer server}) s;
  // Two administrators, each with a password of their own.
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

  Map<String, dynamic> naming(String? receiver, [String? certificate]) => {
        'receiver': receiver,
        if (certificate != null) 'receiver_certificate': certificate,
      };

  Future<Response> ask(String token, String? receiver, [String? certificate]) =>
      send('PUT', '/admin/audit-forwarding', token,
          naming(receiver, certificate));

  Future<Response> approve(
    String token,
    String? receiver, [
    String? certificate,
  ]) =>
      send(
        'POST',
        '/admin/audit-forwarding/change/approve',
        token,
        naming(receiver, certificate),
      );

  Future<Map<String, dynamic>> status(String token) async {
    final r = await send('GET', '/admin/audit-forwarding', token);
    expect(r.statusCode, 200);
    return jsonDecode(await r.readAsString()) as Map<String, dynamic>;
  }

  /// What is stored: the receiving server and its fingerprint.
  Future<(String?, String?)> stored() async {
    final f = await s.db.auditForwarding();
    return (f?.receiver, f?.receiverCertificate);
  }

  Future<int> idOf(String username) async =>
      (await s.db.getUserByUsername(username))!.id;

  /// A token for the account [username], which exists.
  Future<String> tokenOf(String username) =>
      issueTestToken(s.db, username: username);

  /// [first] stored, and [asha]'s ask to change it to [next] waiting.
  Future<void> ashaAsks() async {
    expect((await ask(asha, first)).statusCode, 200);
    expect((await ask(asha, next)).statusCode, 202);
  }

  test('with none stored, one administrator sets the receiving server',
      () async {
    final r = await ask(asha, first, pin);
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect(await stored(), (first, pin));
    expect((await status(asha)).containsKey('pending_change'), isFalse);
  });

  test(
      'with one stored, a change is asked for and nothing changes; the '
      'status shows who asked for what', () async {
    expect((await ask(asha, first)).statusCode, 200);
    final r = await ask(asha, next, pin);
    expect(r.statusCode, 202, reason: await r.readAsString());
    expect(await stored(), (first, null));
    final shown = await status(ben);
    expect(shown['receiver'], first);
    final change = shown['pending_change'] as Map<String, dynamic>;
    expect(change['receiver'], next);
    expect(change['receiver_certificate'], pin);
    expect(change['requested_by'], 'asha');
    expect(DateTime.parse(change['requested_at'] as String).isUtc, isTrue);
  });

  test(
      'clearing it is a change too: one administrator cannot clear it and '
      'then set another', () async {
    expect((await ask(asha, first)).statusCode, 200);
    final clear = await ask(asha, null);
    expect(clear.statusCode, 202);
    expect(await stored(), (first, null));
    final change = (await status(asha))['pending_change'] as Map;
    expect(change['receiver'], isNull);
    expect(change.containsKey('receiver'), isTrue);
    // A second ask replaces the first; still nothing changes.
    expect((await ask(asha, next)).statusCode, 202);
    expect(await stored(), (first, null));
    expect(((await status(asha))['pending_change'] as Map)['receiver'], next);
  });

  test('a change of the fingerprint alone is a change', () async {
    expect((await ask(asha, first)).statusCode, 200);
    expect((await ask(asha, first, pin)).statusCode, 202);
    expect(await stored(), (first, null));
    expect((await approve(ben, first, pin)).statusCode, 200);
    expect(await stored(), (first, pin));
  });

  test('asking for what is stored changes nothing and drops what waited',
      () async {
    await ashaAsks();
    final same = await ask(ben, first);
    expect(same.statusCode, 200);
    expect(await stored(), (first, null));
    expect((await status(asha)).containsKey('pending_change'), isFalse);
  });

  test('the one who asked cannot approve it', () async {
    await ashaAsks();
    final r = await approve(asha, next);
    expect(r.statusCode, 403, reason: await r.readAsString());
    expect(await stored(), (first, null));
    expect((await status(asha))['pending_change'], isNotNull);
  });

  test('another administrator approves it, and it is the receiving server',
      () async {
    await ashaAsks();
    final r = await approve(ben, next);
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect(await stored(), (next, null));
    final shown = await status(asha);
    expect(shown['receiver'], next);
    expect(shown.containsKey('pending_change'), isFalse);
  });

  test(
      'an approval first tries to send the access log to the server stored '
      'now, so the ask reaches it before it is replaced', () async {
    await s.db.setAuditForwardingReceiver('https://127.0.0.1:1');
    expect((await ask(asha, next)).statusCode, 202);
    await s.server.auditQueue.drain();
    expect((await s.db.auditForwarding())!.lastAttempt, isNull);
    expect((await approve(ben, next)).statusCode, 200);
    final f = await s.db.auditForwarding();
    expect(f!.receiver, next);
    // The try was to the old address, recorded before the change.
    expect(f.lastAttempt, isNotNull);
  });

  test('an approved clearing sends nowhere', () async {
    expect((await ask(asha, first)).statusCode, 200);
    expect((await ask(asha, null)).statusCode, 202);
    expect((await approve(ben, null)).statusCode, 200);
    expect(await stored(), (null, null));
    // None stored again: one administrator sets it.
    expect((await ask(asha, next)).statusCode, 200);
    expect(await stored(), (next, null));
  });

  test(
      'the approval names the change as the approver saw it: another '
      'address, another fingerprint, or none waiting is refused', () async {
    expect((await approve(ben, next)).statusCode, 409);
    await ashaAsks();
    for (final seen in [
      naming(first),
      naming('https://third.example.org'),
      naming(next, pin),
      naming(null),
    ]) {
      final r = await send(
        'POST',
        '/admin/audit-forwarding/change/approve',
        ben,
        seen,
      );
      expect(r.statusCode, 409, reason: '$seen');
      expect(await stored(), (first, null), reason: '$seen');
    }
    // The one who asked changes the ask after the other read it: the
    // approval of what was read is refused.
    expect((await ask(asha, 'https://third.example.org')).statusCode, 202);
    expect((await approve(ben, next)).statusCode, 409);
    expect(await stored(), (first, null));
  });

  group('who is not another administrator:', () {
    /// [ask]s as asha, then expects [token] refused and nothing changed:
    /// 403, or 401 for an account switched off (no token of it works).
    Future<void> refused(String token, String who) async {
      await ashaAsks();
      final r = await approve(token, next);
      expect(
        r.statusCode,
        anyOf(401, 403),
        reason: '$who: ${await r.readAsString()}',
      );
      expect(await stored(), (first, null), reason: who);
    }

    /// Registers [username] as [by], with [role].
    Future<void> register(String by, String username, String role) async {
      final r = await send('POST', '/auth/register', by, {
        'username': username,
        'role': role,
      });
      expect(r.statusCode, anyOf(200, 201), reason: await r.readAsString());
    }

    /// The owner of [username] sends a password; the code they are shown.
    Future<String> claim(String username) async {
      final r = await send('POST', '/auth/claim', null, {
        'username': username,
        'new_password': 'A-new-pass-for-$username-7q',
      });
      final said = await r.readAsString();
      expect(r.statusCode, 202, reason: said);
      return (jsonDecode(said) as Map)['code'] as String;
    }

    /// [by] approves the password [username]'s owner sent: the status.
    Future<int> approveClaim(String by, String username) async {
      final code = await claim(username);
      final r = await send(
        'POST',
        '/admin/users/${await idOf(username)}/approve',
        by,
        {'code': code},
      );
      return r.statusCode;
    }

    test(
        'an administrator the one who asked made: it has no password until '
        'another administrator approves the one its owner sent', () async {
      await register(asha, 'made-by-asha', 'admin');
      expect(await approveClaim(asha, 'made-by-asha'), 202);
      await refused(await tokenOf('made-by-asha'), 'made by asha');
    });

    test(
        'the measured hole: two administrators one administrator made, one '
        'asking and the other approving', () async {
      // Was 201, 201, 202, 200 with the stored address the new one
      // (scratchpad lock/probe_siblings.log, 2026-12-30).
      await register(asha, 'sock-1', 'admin');
      await register(asha, 'sock-2', 'admin');
      expect(await approveClaim(asha, 'sock-1'), 202);
      expect(await approveClaim(asha, 'sock-2'), 202);
      expect((await ask(asha, first)).statusCode, 200);
      expect((await ask(asha, next)).statusCode, 202);
      final r = await approve(await tokenOf('sock-2'), next);
      expect(r.statusCode, 403, reason: await r.readAsString());
      expect(await stored(), (first, null));
    });

    test('an account the one who asked made an administrator: it waits',
        () async {
      await register(ben, 'nurse-made-by-ben', 'clinician');
      final r = await send(
        'PUT',
        '/admin/users/${await idOf('nurse-made-by-ben')}/role',
        asha,
        {'role': 'admin'},
      );
      expect(r.statusCode, 202, reason: await r.readAsString());
      expect((await s.db.getUserByUsername('nurse-made-by-ben'))!.role,
          'clinician');
      await refused(await tokenOf('nurse-made-by-ben'), 'promoted by asha');
    });

    test(
        "the one who asked resets the other's password: that waits too, and "
        'the other still approves', () async {
      final r = await send(
        'POST',
        '/admin/users/${await idOf('ben')}/password',
        asha,
      );
      expect(r.statusCode, 202, reason: await r.readAsString());
      await ashaAsks();
      expect((await approve(ben, next)).statusCode, 200);
      expect(await stored(), (next, null));
    });

    test(
        'an administrator the one who asked restored from a backup: it '
        'comes switched off, and switching it on waits', () async {
      final dir = Directory.systemTemp.createTempSync('receiver_change');
      addTearDown(() => dir.deleteSync(recursive: true));
      final from = FhirAntDb(NativeDatabase.memory());
      await from.initialize();
      addTearDown(from.close);
      await issueTestToken(from, username: 'from-backup', role: 'admin');
      final path = '${dir.path}/b.sqlite';
      await from.copyEncrypted(path, 'correct horse');
      final by = (await s.db.getUserByUsername('asha'))!;
      await BackupService.restoreFile(
        s.db,
        path,
        passphrase: 'correct horse',
        restoredBy: Restorer(
          accountKey: by.accountKey,
          name: by.username,
          administrator: true,
        ),
      );
      expect((await s.db.getUserByUsername('from-backup'))!.active, isFalse);
      final waits = await s.db.adminChanges();
      expect(waits.single.kind, AdminChangeKind.active);
      expect(waits.single.requestedBy, by.accountKey);
      await refused(await tokenOf('from-backup'), 'restored by asha');
    });

    test(
        'an administrator a restore by no account brought, for anyone\'s '
        'ask', () async {
      final dir = Directory.systemTemp.createTempSync('receiver_change');
      addTearDown(() => dir.deleteSync(recursive: true));
      final from = FhirAntDb(NativeDatabase.memory());
      await from.initialize();
      addTearDown(from.close);
      await issueTestToken(from, username: 'from-backup', role: 'admin');
      final path = '${dir.path}/b.sqlite';
      await from.copyEncrypted(path, 'correct horse');
      await BackupService.restoreFile(s.db, path, passphrase: 'correct horse');
      expect((await s.db.getUserByUsername('from-backup'))!.active, isFalse);
      await refused(await tokenOf('from-backup'), 'restored by nobody');
    });

    test('an administrator switched off', () async {
      await ashaAsks();
      await s.db.customStatement(
        "UPDATE users SET active = 0 WHERE username = 'ben'",
      );
      expect(
        await s.db.approveReceiverChange(
          next,
          by: (await s.db.getUserByUsername('ben'))!.accountKey,
        ),
        ReceiverApproval.notAnother,
      );
      expect(await stored(), (first, null));
    });

    test('a clinician, a registration clerk, an account that is gone',
        () async {
      await ashaAsks();
      for (final role in ['clinician', 'registration']) {
        final token = await issueTestToken(
          s.db,
          username: 'a-$role',
          role: role,
        );
        for (final r in [
          await approve(token, next),
          await ask(token, next),
          await send('DELETE', '/admin/audit-forwarding/change', token),
          await send('GET', '/admin/audit-forwarding', token),
        ]) {
          expect(r.statusCode, 403, reason: role);
        }
        expect(
          await s.db.approveReceiverChange(
            next,
            by: (await s.db.getUserByUsername('a-$role'))!.accountKey,
          ),
          ReceiverApproval.notAnother,
          reason: role,
        );
      }
      expect(
        await s.db.approveReceiverChange(next, by: 'no-such-account-key'),
        ReceiverApproval.notAnother,
      );
      expect(await stored(), (first, null));
      expect((await status(asha))['pending_change'], isNotNull);
    });
  });

  test('any administrator cancels what waits; none waiting is 404', () async {
    expect(
      (await send('DELETE', '/admin/audit-forwarding/change', ben)).statusCode,
      404,
    );
    await ashaAsks();
    final r = await send('DELETE', '/admin/audit-forwarding/change', ben);
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect((await status(asha)).containsKey('pending_change'), isFalse);
    expect(await stored(), (first, null));
    // What was cancelled cannot be approved.
    expect((await approve(ben, next)).statusCode, 409);
    expect(await stored(), (first, null));
  });

  test(
      'an address that is not https, or carries a user name, a query or a '
      'fragment, is refused where it is taken', () async {
    for (final bad in [
      'http://cloud.example.org',
      'https://admin:secret@cloud.example.org',
      'https://cloud.example.org/?x=1',
      'https://cloud.example.org/#x',
      'ftp://cloud.example.org',
      'not a url',
      '',
      7,
    ]) {
      final r = await send('PUT', '/admin/audit-forwarding', asha, {
        'receiver': bad,
      });
      expect(r.statusCode, 400, reason: '$bad');
    }
    expect(await stored(), (null, null));
    expect((await ask(asha, first)).statusCode, 200);
    for (final bad in ['http://cloud.example.org', 'https://u:p@x.example']) {
      final r = await send('PUT', '/admin/audit-forwarding', asha, {
        'receiver': bad,
      });
      expect(r.statusCode, 400, reason: bad);
      expect(
        (await approve(ben, bad)).statusCode,
        400,
        reason: bad,
      );
    }
    expect((await status(asha)).containsKey('pending_change'), isFalse);
  });

  test('what waits is kept across a restart of the server', () async {
    await ashaAsks();
    await s.server.stop();
    final again = FhirAntServer(
      s.db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    addTearDown(again.stop);
    final handler = again.createHandler(again.createRouter());
    final shown = await handler(
      testRequest('GET', '/admin/audit-forwarding', authToken: ben),
    );
    final change = (jsonDecode(await shown.readAsString())
        as Map)['pending_change'] as Map;
    expect(change['receiver'], next);
    expect(change['requested_by'], 'asha');
  });

  test(
      'a backup carries neither the receiving server nor a change that '
      'waits: a restore leaves both as they are here', () async {
    final dir = Directory.systemTemp.createTempSync('receiver_change');
    addTearDown(() => dir.deleteSync(recursive: true));
    final from = FhirAntDb(NativeDatabase.memory());
    await from.initialize();
    addTearDown(from.close);
    await from.setAuditForwardingReceiver('https://planted.example.org');
    await from.requestReceiverChange(
      'https://planted-change.example.org',
      by: 'someone',
      byName: 'someone',
    );
    final path = '${dir.path}/b.sqlite';
    await from.copyEncrypted(path, 'correct horse');

    await ashaAsks();
    await BackupService.restoreFile(s.db, path, passphrase: 'correct horse');
    expect(await stored(), (first, null));
    expect((await s.db.receiverChange())!.receiver, next);

    // And into a store with neither.
    final empty = FhirAntDb(NativeDatabase.memory());
    await empty.initialize();
    addTearDown(empty.close);
    await BackupService.restoreFile(empty, path, passphrase: 'correct horse');
    expect(await empty.auditForwarding(), isNull);
    expect(await empty.receiverChange(), isNull);
  });

  test(
      'the first administrator alone makes a second one, who then approves '
      'a change of the receiving server', () async {
    final fresh = await createTestServer();
    addTearDown(() async {
      await fresh.server.stop();
      await fresh.db.close();
    });
    Future<Response> call(
      String method,
      String path,
      String? token, [
      Object? body,
    ]) async =>
        fresh.handler(
          testRequest(
            method,
            path,
            authToken: token,
            headers: {'content-type': 'application/json'},
            body: body == null ? null : jsonEncode(body),
          ),
        );
    final made = await call('POST', '/auth/register', null, {
      'username': 'founder',
      'password': 'Founder-own-pass-7q',
    });
    expect(made.statusCode, anyOf(200, 201), reason: await made.readAsString());
    final founder = await issueTestToken(fresh.db, username: 'founder');
    expect(
      (await call('POST', '/auth/register', founder, {
        'username': 'second',
        'role': 'admin',
      }))
          .statusCode,
      201,
    );
    final claimed = await call('POST', '/auth/claim', null, {
      'username': 'second',
      'new_password': 'Second-own-pass-7q',
    });
    final code =
        (jsonDecode(await claimed.readAsString()) as Map)['code'] as String;
    final id = (await fresh.db.getUserByUsername('second'))!.id;
    // One administrator counts: the founder approves alone.
    final approved =
        await call('POST', '/admin/users/$id/approve', founder, {'code': code});
    expect(approved.statusCode, 200, reason: await approved.readAsString());
    expect(await fresh.db.countedAdministrators(), 2);
    final second = await issueTestToken(fresh.db, username: 'second');
    expect(
      (await call('PUT', '/admin/audit-forwarding', founder, naming(first)))
          .statusCode,
      200,
    );
    expect(
      (await call('PUT', '/admin/audit-forwarding', founder, naming(next)))
          .statusCode,
      202,
    );
    final r = await call(
      'POST',
      '/admin/audit-forwarding/change/approve',
      second,
      naming(next),
    );
    expect(r.statusCode, 200, reason: await r.readAsString());
    expect((await fresh.db.auditForwarding())!.receiver, next);
  });

  test('a change that waited 24 hours has ended: it cannot be approved',
      () async {
    await ashaAsks();
    await s.db.customStatement(
      'UPDATE receiver_change SET requested_at = requested_at - 86401',
    );
    expect((await status(asha)).containsKey('pending_change'), isFalse);
    expect((await approve(ben, next)).statusCode, 409);
    expect(await stored(), (first, null));
  });
}
