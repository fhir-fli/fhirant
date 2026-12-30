import 'dart:async';

import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' show Patient, R4ResourceType;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 29: what `$sync` remembers about each peer server.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_db_sync_');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  group('sync bookkeeping', () {
    late FhirAntDb db;

    setUp(() async {
      db = FhirAntDb(NativeDatabase.memory());
      await db.initialize();
    });

    tearDown(() => db.close());

    test('a peer never synced has no cursor and no pairs', () async {
      expect(await db.syncCursor('http://peer'), isNull);
      expect(await db.syncPair('http://peer', 'Patient/a'), isNull);
    });

    test('the cursor and pairs are kept per peer and replaced on write',
        () async {
      await db.setSyncCursor(
        'http://a',
        remoteSince: '2026-11-19T10:00:00.000Z',
        localSince: '2026-11-19T10:00:01.000Z',
      );
      await db.setSyncCursor(
        'http://a',
        remoteSince: '2026-11-19T11:00:00.000Z',
        localSince: null,
      );
      expect(
        await db.syncCursor('http://a'),
        (
          remoteSince: '2026-11-19T11:00:00.000Z',
          localSince: null,
        ),
      );
      expect(await db.syncCursor('http://b'), isNull);

      await db.setSyncPair('http://a', 'Patient/x', local: '1', remote: '1');
      await db.setSyncPair('http://a', 'Patient/x', local: '2', remote: '5');
      await db.setSyncPair('http://b', 'Patient/x', local: '9', remote: null);
      expect(
        await db.syncPair('http://a', 'Patient/x'),
        (
          local: '2',
          remote: '5',
          took: null,
          stood: null,
        ),
      );
      expect(
        await db.syncPair('http://b', 'Patient/x'),
        (
          local: '9',
          remote: null,
          took: null,
          stood: null,
        ),
      );
    });

    test(
        'the version taken down is kept until one is given: an upload moves '
        'only what the next version builds on', () async {
      await db.setSyncPair(
        'http://a',
        'Patient/x',
        local: '1',
        remote: '4',
        took: '4',
      );
      await db.setSyncPair('http://a', 'Patient/x', local: '2', remote: '6');
      expect(
        await db.syncPair('http://a', 'Patient/x'),
        (local: '2', remote: '6', took: '4', stood: null),
      );
      await db.setSyncPair(
        'http://a',
        'Patient/x',
        local: '3',
        remote: '7',
        took: '7',
      );
      expect(
        (await db.syncPairs('http://a', ['Patient/x']))['Patient/x'],
        (local: '3', remote: '7', took: '7', stood: null),
      );
    });

    test(
        'the version that last stood above is kept until one is given '
        '(Grey 2026-12-30, the note rule)', () async {
      await db.setSyncPair(
        'http://a',
        'DocumentReference/n',
        local: '1',
        remote: '4',
        took: '4',
        stood: '1',
      );
      // A version sent up that lost there: the pair moves, what stood
      // does not.
      await db.setSyncPair(
        'http://a',
        'DocumentReference/n',
        local: '2',
        remote: '6',
      );
      expect(
        await db.syncPair('http://a', 'DocumentReference/n'),
        (local: '2', remote: '6', took: '4', stood: '1'),
      );
      await db.setSyncPair(
        'http://a',
        'DocumentReference/n',
        local: '3',
        remote: '7',
        stood: '3',
      );
      expect(
        (await db.syncPairs(
            'http://a', ['DocumentReference/n']))['DocumentReference/n'],
        (local: '3', remote: '7', took: '4', stood: '3'),
      );
      expect(await db.syncPair('http://b', 'DocumentReference/n'), isNull);
    });

    test('many pairs are read in one query, by peer', () async {
      await db.setSyncPair('http://a', 'Patient/x', local: '1', remote: '2');
      await db.setSyncPair('http://a', 'Patient/y', local: null, remote: '3');
      await db.setSyncPair('http://b', 'Patient/z', local: '4', remote: '4');
      expect(
        await db.syncPairs('http://a', ['Patient/x', 'Patient/y', 'Patient/z']),
        {
          'Patient/x': (local: '1', remote: '2', took: null, stood: null),
          'Patient/y': (local: null, remote: '3', took: null, stood: null),
        },
      );
      expect(await db.syncPairs('http://a', const []), isEmpty);
      expect(
        () => db.syncPairs('http://a', List.filled(501, 'Patient/x')),
        throwsArgumentError,
      );
    });

    test('the sync tables are server state, not part of the FHIR record', () {
      expect(
        FhirAntDb.serverStateTables,
        containsAll(<String>[
          'sync_peers',
          'sync_pairs',
          'sync_refused',
          'sync_clashes',
        ]),
      );
    });

    test(
        'a clash is kept until reviewed, once; reviewed ones are listed '
        'apart, newest first', () async {
      final t1 = DateTime.utc(2026, 12, 18, 10);
      final t2 = DateTime.utc(2026, 12, 18, 11);
      final ids = await db.addSyncClashes([
        (
          key: 'Patient/p1',
          field: 'birthDate',
          keptFromBelow: false,
          below: '"1991-01-01"',
          above: '"1992-02-02"',
          belowAt: 20,
          aboveAt: 25,
          belowBy: 'Amina Okello',
          aboveBy: null,
          settledAt: null,
          sentBy: 'Ward 3 phone',
        ),
        (
          key: 'Condition/c1',
          field: '(deleted)',
          keptFromBelow: true,
          below: '"edited"',
          above: '"deleted"',
          belowAt: null,
          aboveAt: 5,
          belowBy: null,
          aboveBy: 'Dr Okot',
          settledAt: 'https://cloud.example',
          sentBy: null,
        ),
      ], at: t1);
      expect(ids, hasLength(2));
      var open = await db.syncClashes();
      expect([for (final c in open) c.key], ['Condition/c1', 'Patient/p1']);
      final p = open.last;
      expect(p.id, ids.first);
      expect(p.field, 'birthDate');
      expect(p.keptFromBelow, isFalse);
      expect((p.below, p.above), ('"1991-01-01"', '"1992-02-02"'));
      expect((p.belowAt, p.aboveAt), (20, 25));
      expect((p.belowBy, p.aboveBy), ('Amina Okello', null));
      expect((p.settledAt, p.sentBy), (null, 'Ward 3 phone'));
      expect(p.recorded, t1);
      expect((p.reviewedBy, p.reviewedAt), (null, null));
      expect(open.first.settledAt, 'https://cloud.example');

      expect(await db.markSyncClashReviewed(ids.first, by: 'admin', at: t2),
          isTrue);
      // Once only, and never one that is not there.
      expect(await db.markSyncClashReviewed(ids.first, by: 'other', at: t2),
          isFalse);
      expect(
          await db.markSyncClashReviewed(9999, by: 'admin', at: t2), isFalse);
      open = await db.syncClashes();
      expect([for (final c in open) c.key], ['Condition/c1']);
      final done = await db.syncClashes(reviewed: true);
      expect(done.single.key, 'Patient/p1');
      expect((done.single.reviewedBy, done.single.reviewedAt), ('admin', t2));
      expect(await db.countSyncClashes(), 1);

      // The same clash again (an answer lost and the call made again, or
      // told again from above): kept once, the same id.
      final again = await db.addSyncClashes([
        (
          key: 'Condition/c1',
          field: '(deleted)',
          keptFromBelow: true,
          below: '"edited"',
          above: '"deleted"',
          belowAt: null,
          aboveAt: 5,
          belowBy: 'someone else',
          aboveBy: null,
          settledAt: 'https://cloud.example',
          sentBy: null,
        ),
      ], at: t2);
      expect(again, [ids.last]);
      expect(await db.countSyncClashes(), 1);
    });

    test(
        'a refused change is kept per peer and record until cleared; a new '
        'refusal keeps when it was first refused', () async {
      final t1 = DateTime.utc(2026, 12, 18, 10);
      final t2 = DateTime.utc(2026, 12, 18, 11);
      await db.refuseSync(
        'http://a',
        'Patient/x',
        versionId: '2',
        savedBy: 'urn:uuid:1',
        status: 403,
        answer: 'may not write it',
        at: t1,
      );
      await db.refuseSync(
        'http://a',
        'Observation/o',
        versionId: '1',
        savedBy: null,
        status: 422,
        answer: 'invalid',
        at: t1,
      );
      await db.refuseSync(
        'http://b',
        'Patient/x',
        versionId: '2',
        savedBy: 'urn:uuid:1',
        status: 400,
        answer: 'other peer',
        at: t1,
      );
      await db.refuseSync(
        'http://a',
        'Patient/x',
        versionId: '3',
        savedBy: 'urn:uuid:2',
        status: 409,
        answer: 'again',
        at: t2,
      );
      final a = await db.syncRefused('http://a');
      expect([for (final r in a) r.key], ['Observation/o', 'Patient/x']);
      final x = a.last;
      expect(x.versionId, '3');
      expect(x.savedBy, 'urn:uuid:2');
      expect(x.status, 409);
      expect(x.answer, 'again');
      expect(x.since, t1);
      expect(x.last, t2);
      expect(a.first.savedBy, isNull);
      await db.clearSyncRefused('http://a', ['Patient/x', 'Patient/none']);
      expect(
        [for (final r in await db.syncRefused('http://a')) r.key],
        ['Observation/o'],
      );
      expect(await db.syncRefused('http://b'), hasLength(1));
      expect(await db.syncRefused('http://c'), isEmpty);
    });

    test("a refusal's first issue code and diagnostics are read out", () async {
      final t = DateTime.utc(2026, 12, 19);
      await db.refuseSync(
        'http://a',
        'Patient/p',
        versionId: '1',
        savedBy: null,
        status: 403,
        answer: jsonEncode({
          'resourceType': 'OperationOutcome',
          'issue': [
            {
              'severity': 'error',
              'code': 'forbidden',
              'diagnostics': 'not authorized for PUT Patient/p',
            },
            {'severity': 'warning', 'code': 'informational'},
          ],
        }),
        at: t,
      );
      await db.refuseSync(
        'http://a',
        'Patient/q',
        versionId: '1',
        savedBy: null,
        status: 400,
        answer: 'not JSON',
        at: t,
      );
      final [p, q] = await db.syncRefused('http://a');
      expect(p.code, 'forbidden');
      expect(p.diagnostics, 'not authorized for PUT Patient/p');
      expect(q.code, isNull);
      expect(q.diagnostics, isNull);
      expect(q.answer, 'not JSON');
    });

    test('the newest version id counts a delete', () async {
      expect(await db.latestVersionId('Patient', 'v'), isNull);
      await db.saveResource(
        Patient.fromJson({'resourceType': 'Patient', 'id': 'v'}),
      );
      await db.saveResource(
        Patient.fromJson(
          {'resourceType': 'Patient', 'id': 'v', 'gender': 'male'},
        ),
      );
      expect(await db.latestVersionId('Patient', 'v'), '2');
      await db.deleteResource(R4ResourceType.Patient, 'v');
      expect(await db.latestVersionId('Patient', 'v'), '3');
    });

    test(
        "a sync's delete of a record deleted already is kept as the next "
        'version, with its meta; nothing for one held or never held', () async {
      expect(
        await db.addTombstoneOverDelete(R4ResourceType.Patient, 't'),
        isNull,
      );
      await db.saveResource(
        Patient.fromJson({'resourceType': 'Patient', 'id': 't'}),
      );
      expect(
        await db.addTombstoneOverDelete(R4ResourceType.Patient, 't'),
        isNull,
      );
      await db.deleteResource(R4ResourceType.Patient, 't');
      final meta = {
        'extension': localSaveExtensions('2026-12-20T10:00:00.000Z'),
      };
      final id = await runZoned(
        () => db.addTombstoneOverDelete(
          R4ResourceType.Patient,
          't',
          tombstoneMeta: meta,
        ),
        zoneValues: {keepLocalSaveZoneKey: true},
      );
      expect(id, '3');
      final history = await db.getHistory(R4ResourceType.Patient, 't');
      expect([
        for (final e in history) (e.versionId, e.deleted)
      ], [
        ('3', true),
        ('2', true),
        ('1', false),
      ]);
      expect(localSaveOf({'meta': history.first.meta})?.savedAt,
          '2026-12-20T10:00:00.000Z');
      expect(await db.getResource(R4ResourceType.Patient, 't'), isNull);
    });
  });
}
