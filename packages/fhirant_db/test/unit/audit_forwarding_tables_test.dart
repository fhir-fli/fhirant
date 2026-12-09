import 'dart:io';

import 'package:drift/drift.dart' show Variable;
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
      final left =
          await db.customSelect('SELECT jti FROM client_assertion_jtis').get();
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

    test(
        'forwarding keeps its place for the same receiving server and '
        'restarts for a new one', () async {
      await db.setAuditForwardingReceiver(
        'https://main-server',
        certificate: 'aa:bb',
      );
      await db.recordAuditForwarding('https://main-server', sentThrough: 1000);
      var held = await db.auditForwarding();
      expect(held!.sentThrough, 1000);
      expect(held.receiverCertificate, 'aa:bb');
      expect(held.lastSuccess, isNotNull);
      expect(held.lastError, isNull);

      await db.setAuditForwardingReceiver(
        'https://main-server',
        certificate: 'cc:dd',
      );
      held = await db.auditForwarding();
      expect(held!.sentThrough, 1000);
      expect(held.receiverCertificate, 'cc:dd');

      await db.recordAuditForwarding(
        'https://main-server',
        sentThrough: 1000,
        error: 'unreachable',
      );
      held = await db.auditForwarding();
      expect(held!.lastError, 'unreachable');

      await db.setAuditForwardingReceiver('https://other');
      held = await db.auditForwarding();
      expect(held!.receiver, 'https://other');
      expect(held.sentThrough, 0);
      expect(held.receiverCertificate, isNull);
      expect(held.lastError, isNull);

      // A send to the old receiving server, finishing after the change, moves
      // nothing.
      await db.recordAuditForwarding('https://main-server', sentThrough: 5000);
      expect((await db.auditForwarding())!.sentThrough, 0);

      await db.setAuditForwardingReceiver(null);
      expect(await db.auditForwarding(), isNull);
    });

    test('one send at a time holds the right to send', () async {
      const hold = Duration(minutes: 10);
      expect(
        await db.claimAuditForwarding(hold),
        isFalse,
        reason: 'no receiving server',
      );
      await db.setAuditForwardingReceiver('https://main-server');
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

    test('AuditEvents are read in the order written, after a place', () async {
      // Ids that sort against the order written.
      for (final id in ['z', 'a', 'm']) {
        await db.saveResource(_event(id));
      }
      final all = await db.auditEventsAfter(0);
      expect(all.map((r) => r.id), ['z', 'a', 'm']);
      final rest = await db.auditEventsAfter(all[0].seq);
      expect(rest.map((r) => r.id), ['a', 'm']);
      expect(await db.countAuditEventsAfter(all[0].seq), 2);
      expect(await db.oldestAuditEventAfter(all[0].seq), all[1].lastUpdated);
      expect(await db.oldestAuditEventAfter(all[2].seq), isNull);
      expect(rest.first.json, contains('"resourceType":"AuditEvent"'));
      // Not other types.
      await db.saveResource(
        fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p'}),
      );
      expect(await db.countAuditEventsAfter(0), 3);
    });

    test(
        'records sharing one millisecond after the clock was set back are '
        'all after the place (review 2026-12-06)', () async {
      // The store's clock 30 s ahead of the device's, as after the
      // device's clock is set back: every later stamp is the last + 1 us.
      // Set to the start of a millisecond, so the 45 stamps after it share
      // one: from anywhere in it, 45 us crossed into the next 4.5% of the
      // time (seen once in a full run; a start at +990 us failed 1 of 1).
      await db.saveResource(_event('first'));
      await db.customStatement(
        'UPDATE store_clock '
        'SET last_stamp = ((last_stamp + 30000000) / 1000) * 1000',
      );
      for (var i = 0; i < 5; i++) {
        await db.saveResource(_event('early-$i'));
      }
      final place = (await db.auditEventsAfter(0)).last.seq;
      for (var i = 0; i < 40; i++) {
        await db.saveResource(_event('b-later-$i'));
      }
      final after = await db.auditEventsAfter(place, limit: 1000);
      expect(after, hasLength(40));
      // The condition a time-and-id place lost records on: they share a
      // millisecond with the place.
      final early = (await db.auditEventsAfter(0)).firstWhere(
        (r) => r.id == 'early-4',
      );
      expect(
        after.where((r) => r.lastUpdated == early.lastUpdated),
        hasLength(40),
      );
      // The place the forwarder used to keep, `last_updated` then id, finds
      // none of them: each id sorts before 'early-4'.
      final byTime = await db.customSelect(
        'SELECT count(*) AS c FROM resources WHERE resource_type = ? '
        'AND (last_updated > ? OR (last_updated = ? AND id > ?))',
        variables: [
          Variable.withString('AuditEvent'),
          Variable.withInt(early.lastUpdated),
          Variable.withInt(early.lastUpdated),
          Variable.withString(early.id),
        ],
      ).getSingle();
      expect(byTime.read<int>('c'), 0);
    });

    test('a new version of an AuditEvent takes a new place', () async {
      await db.saveResource(_event('a'));
      await db.saveResource(_event('b'));
      final before = await db.auditEventsAfter(0);
      await db.saveResource(_event('a', display: 'changed'));
      final after = await db.auditEventsAfter(0);
      expect(after.map((r) => r.id), ['b', 'a']);
      expect(after.last.seq, greaterThan(before.last.seq));
    });

    test('places of removed AuditEvents are pruned', () async {
      await db.saveResource(_event('a'));
      await db.saveResource(_event('b'));
      await db.customStatement(
        "DELETE FROM resources WHERE resource_type = 'AuditEvent' AND id = 'a'",
      );
      await db.pruneAuditOutbox();
      final left = await db.customSelect('SELECT id FROM audit_outbox').get();
      expect(left.map((r) => r.read<String>('id')), ['b']);
    });

    test('the identity and the forwarding stay on the device', () {
      expect(
        FhirAntDb.deviceOnlyTables,
        containsAll(<String>[
          'device_identity',
          'audit_forwarding',
          'audit_outbox',
          'client_assertion_jtis',
        ]),
      );
    });
  });
}

fhir.AuditEvent _event(String id, {String display = 'x'}) =>
    fhir.AuditEvent.fromJson({
      'resourceType': 'AuditEvent',
      'id': id,
      'type': {'code': 'rest'},
      'recorded': '2026-12-06T00:00:00Z',
      'agent': [
        {'requestor': true},
      ],
      'source': {
        'observer': {'display': display},
      },
    });
