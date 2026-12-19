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
        ),
      );
      expect(
        await db.syncPair('http://b', 'Patient/x'),
        (
          local: '9',
          remote: null,
        ),
      );
    });

    test('many pairs are read in one query, by peer', () async {
      await db.setSyncPair('http://a', 'Patient/x', local: '1', remote: '2');
      await db.setSyncPair('http://a', 'Patient/y', local: null, remote: '3');
      await db.setSyncPair('http://b', 'Patient/z', local: '4', remote: '4');
      expect(
        await db.syncPairs('http://a', ['Patient/x', 'Patient/y', 'Patient/z']),
        {
          'Patient/x': (local: '1', remote: '2'),
          'Patient/y': (local: null, remote: '3'),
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
        containsAll(<String>['sync_peers', 'sync_pairs', 'sync_refused']),
      );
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

    test('field times are kept per version, read by key, replaced on write',
        () async {
      await db.setSyncTimes(
        'Patient/x',
        '1',
        contentHash: 'h1',
        times: '{"f":{"gender":1}}',
      );
      await db.setSyncTimes(
        'Patient/x',
        '2',
        contentHash: 'h2',
        times: '{"f":{"gender":2}}',
      );
      await db.setSyncTimes(
        'Patient/x',
        '2',
        contentHash: 'h2b',
        times: '{"f":{"gender":3}}',
      );
      await db.setSyncTimes(
        'Patient/y',
        '1',
        contentHash: 'h',
        times: '{}',
      );
      final rows = await db.syncTimes(['Patient/x', 'Patient/z']);
      expect(rows.keys, ['Patient/x']);
      expect(
        rows['Patient/x']!['1'],
        (hash: 'h1', times: '{"f":{"gender":1}}'),
      );
      expect(
        rows['Patient/x']!['2'],
        (hash: 'h2b', times: '{"f":{"gender":3}}'),
      );
      // More keys than one query's 400.
      final many = await db.syncTimes([
        for (var i = 0; i < 900; i++) 'Patient/n$i',
        'Patient/y',
      ]);
      expect(many.keys, ['Patient/y']);
    });

    test(
        'field times travel with a backup: neither device-only nor '
        'server state', () {
      expect(FhirAntDb.deviceOnlyTables, isNot(contains('sync_times')));
      expect(FhirAntDb.serverStateTables, isNot(contains('sync_times')));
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
  });
}
