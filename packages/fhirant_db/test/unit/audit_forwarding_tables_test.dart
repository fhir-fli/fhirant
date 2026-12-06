import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 34: apps that sign in as themselves (a registered key set, the
/// system scopes they may hold, the assertion ids already used), this
/// device's own identity, and where its access log goes.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_db_fwd_');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('a schema-33 store gains the columns and tables when it is opened',
      () async {
    final file = File('${dir.path}/fhirant.sqlite');
    final first = FhirAntDb(NativeDatabase(file));
    await first.putOAuthClient(
      'app-before',
      name: 'Before',
      redirectUris: const ['https://app.example/cb'],
    );
    // Back to the schema-33 shape: no key columns, none of the new tables.
    for (final column in ['jwks', 'jwks_uri', 'system_scopes']) {
      await first.customStatement(
        'ALTER TABLE oauth_clients DROP COLUMN $column',
      );
    }
    for (final table in [
      'client_assertion_jtis',
      'device_identity',
      'audit_forwarding',
    ]) {
      await first.customStatement('DROP TABLE $table');
    }
    await first.customStatement('PRAGMA user_version = 33');
    await first.close();

    final second = FhirAntDb(NativeDatabase(file));
    final kept = await second.getOAuthClient('app-before');
    expect(kept!.redirectUris, ['https://app.example/cb']);
    expect(kept.signsInAsItself, isFalse);
    expect(kept.systemScopes, isEmpty);
    await second.putOAuthClient(
      'app-before',
      name: 'Before',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
    );
    final changed = await second.getOAuthClient('app-before');
    expect(changed!.jwks, '{"keys":[]}');
    expect(changed.systemScopes, ['system/AuditEvent.c']);
    expect(
      await second.claimAssertionJti(
        'app-before',
        'j1',
        DateTime.now().add(const Duration(minutes: 5)),
      ),
      isTrue,
    );
    expect(await second.auditForwarding(), isNull);
    await second.close();
  });

  group('on a fresh store', () {
    late FhirAntDb db;

    setUp(() {
      db = FhirAntDb(NativeDatabase.memory());
    });

    tearDown(() => db.close());

    test('an assertion id is accepted once per app', () async {
      final exp = DateTime.now().add(const Duration(minutes: 5));
      expect(await db.claimAssertionJti('a', 'j', exp), isTrue);
      expect(await db.claimAssertionJti('a', 'j', exp), isFalse);
      expect(await db.claimAssertionJti('b', 'j', exp), isTrue);
    });

    test('a lapsed assertion id is dropped', () async {
      final past = DateTime.now().subtract(const Duration(minutes: 1));
      expect(await db.claimAssertionJti('a', 'old', past), isTrue);
      await db.claimAssertionJti(
        'a',
        'other',
        DateTime.now().add(const Duration(minutes: 5)),
      );
      final left = await db
          .customSelect('SELECT jti FROM client_assertion_jtis')
          .get();
      expect(left.map((r) => r.read<String>('jti')), ['other']);
    });

    test('the device identity is made once and kept', () async {
      var made = 0;
      ({String clientId, String privateJwk}) create() {
        made++;
        return (clientId: 'urn:uuid:$made', privateJwk: '{"k":$made}');
      }

      final first = await db.deviceIdentity(create);
      final second = await db.deviceIdentity(create);
      expect(first.clientId, 'urn:uuid:1');
      expect(second.clientId, 'urn:uuid:1');
      expect(made, 1);
    });

    test('forwarding keeps its place for the same site and restarts for a new '
        'one', () async {
      await db.setAuditForwardingSite('https://site');
      await db.recordAuditForwarding(
        'https://site',
        sentThrough: 1000,
        sentThroughId: 'x',
      );
      var held = await db.auditForwarding();
      expect(held!.sentThrough, 1000);
      expect(held.lastSuccess, isNotNull);
      expect(held.lastError, isNull);

      await db.setAuditForwardingSite('https://site');
      expect((await db.auditForwarding())!.sentThrough, 1000);

      await db.recordAuditForwarding(
        'https://site',
        sentThrough: 1000,
        sentThroughId: 'x',
        error: 'unreachable',
      );
      held = await db.auditForwarding();
      expect(held!.lastError, 'unreachable');

      await db.setAuditForwardingSite('https://other');
      held = await db.auditForwarding();
      expect(held!.site, 'https://other');
      expect(held.sentThrough, 0);
      expect(held.sentThroughId, '');
      expect(held.lastError, isNull);

      // A send to the old site, finishing after the change, moves nothing.
      await db.recordAuditForwarding(
        'https://site',
        sentThrough: 5000,
        sentThroughId: 'z',
      );
      expect((await db.auditForwarding())!.sentThrough, 0);

      await db.setAuditForwardingSite(null);
      expect(await db.auditForwarding(), isNull);
    });

    test('one send at a time holds the right to send', () async {
      const hold = Duration(minutes: 10);
      expect(await db.claimAuditForwarding(hold), isFalse, reason: 'no site');
      await db.setAuditForwardingSite('https://site');
      expect(await db.claimAuditForwarding(hold), isTrue);
      expect(await db.claimAuditForwarding(hold), isFalse);
      await db.releaseAuditForwarding();
      expect(await db.claimAuditForwarding(hold), isTrue);
      // A hold that ran out (a send whose process died) is taken over.
      await db.customStatement(
        "UPDATE audit_forwarding SET busy_until = strftime('%s', 'now') - 1",
      );
      expect(await db.claimAuditForwarding(hold), isTrue);
    });

    test('resources are read in the order written, after a place', () async {
      for (final id in ['a', 'b', 'c']) {
        await db.saveResource(
          fhir.AuditEvent.fromJson({
            'resourceType': 'AuditEvent',
            'id': id,
            'type': {'code': 'rest'},
            'recorded': '2026-12-06T00:00:00Z',
            'agent': [
              {'requestor': true},
            ],
            'source': {
              'observer': {'display': 'x'},
            },
          }),
        );
      }
      final all = await db.resourcesWrittenAfter('AuditEvent', 0, '');
      expect(all.map((r) => r.id), ['a', 'b', 'c']);
      final rest = await db.resourcesWrittenAfter(
        'AuditEvent',
        all[0].lastUpdated,
        all[0].id,
      );
      expect(rest.map((r) => r.id), ['b', 'c']);
      expect(
        await db.countResourcesWrittenAfter(
          'AuditEvent',
          all[0].lastUpdated,
          all[0].id,
        ),
        2,
      );
      expect(rest.first.json, contains('"resourceType":"AuditEvent"'));
    });

    test('the identity and the forwarding stay on the device', () {
      expect(
        FhirAntDb.deviceOnlyTables,
        containsAll(<String>[
          'device_identity',
          'audit_forwarding',
          'client_assertion_jtis',
        ]),
      );
    });
  });
}
