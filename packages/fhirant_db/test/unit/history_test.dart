import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

void main() {
  group('FhirAntDb - Resource History', () {
    late FhirAntDb db;

    setUp(() async {
      db = FhirAntDb(NativeDatabase.memory());
      await db.initialize();
    });

    tearDown(() async {
      await db.close();
    });

    test('getResourceHistory returns versions in descending order', () async {
      // Save initial patient
      final patient1 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-1',
        'name': [
          {'family': 'First'},
        ],
      });
      await db.saveResource(patient1);

      await Future<void>.delayed(const Duration(milliseconds: 1100));

      // Update with same ID, different name
      final patient2 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-1',
        'name': [
          {'family': 'Second'},
        ],
      });
      await db.saveResource(patient2);

      await Future<void>.delayed(const Duration(milliseconds: 1100));

      // Update again with same ID, different name
      final patient3 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-1',
        'name': [
          {'family': 'Third'},
        ],
      });
      await db.saveResource(patient3);

      final history = await db.getResourceHistory(
        fhir.R4ResourceType.Patient,
        'hist-1',
      );

      expect(history.length, equals(3));

      // Verify descending order: first entry should have the latest lastUpdated
      final timestamps = history.map((r) => r.meta!.lastUpdated!).toList();
      for (var i = 0; i < timestamps.length - 1; i++) {
        expect(
          timestamps[i]
              .valueDateTime!
              .isAfter(timestamps[i + 1].valueDateTime!),
          isTrue,
          reason: 'Entry $i should have a later timestamp than entry ${i + 1}',
        );
      }
    });

    test('getResourceHistory returns empty for non-existent resource',
        () async {
      final history = await db.getResourceHistory(
        fhir.R4ResourceType.Patient,
        'non-existent-id',
      );

      expect(history, isEmpty);
    });

    test('getResourceHistory tracks distinct version IDs', () async {
      final patient1 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-2',
        'name': [
          {'family': 'VersionA'},
        ],
      });
      await db.saveResource(patient1);

      await Future<void>.delayed(const Duration(milliseconds: 1100));

      final patient2 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-2',
        'name': [
          {'family': 'VersionB'},
        ],
      });
      await db.saveResource(patient2);

      await Future<void>.delayed(const Duration(milliseconds: 1100));

      final patient3 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-2',
        'name': [
          {'family': 'VersionC'},
        ],
      });
      await db.saveResource(patient3);

      final history = await db.getResourceHistory(
        fhir.R4ResourceType.Patient,
        'hist-2',
      );

      expect(history.length, equals(3));

      final versionIds =
          history.map((r) => r.meta!.versionId!.valueString!).toSet();
      expect(
        versionIds.length,
        equals(3),
        reason: 'All 3 version IDs should be distinct',
      );
    });

    test('getResourceHistory contains both original and updated data',
        () async {
      final original = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-3',
        'name': [
          {'family': 'Original'},
        ],
      });
      await db.saveResource(original);

      await Future<void>.delayed(const Duration(milliseconds: 1100));

      final updated = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-3',
        'name': [
          {'family': 'Updated'},
        ],
      });
      await db.saveResource(updated);

      final history = await db.getResourceHistory(
        fhir.R4ResourceType.Patient,
        'hist-3',
      );

      expect(history.length, equals(2));

      final familyNames = history
          .map((r) => (r as fhir.Patient).name!.first.family!.valueString!)
          .toList();
      expect(familyNames, contains('Original'));
      expect(familyNames, contains('Updated'));
    });

    test('delete does not remove history entries', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'hist-4',
        'name': [
          {'family': 'ToDelete'},
        ],
      });
      await db.saveResource(patient);

      // Verify the resource exists in the main table
      final before =
          await db.getResource(fhir.R4ResourceType.Patient, 'hist-4');
      expect(before, isNotNull);

      // Delete the resource from the main table
      final deleted =
          await db.deleteResource(fhir.R4ResourceType.Patient, 'hist-4');
      expect(deleted, isTrue);

      // Verify it is gone from the main table
      final after = await db.getResource(fhir.R4ResourceType.Patient, 'hist-4');
      expect(after, isNull);

      // The history keeps the original and the deletion tombstone. The
      // tombstone is an entry with no resource; the resource-only view
      // leaves it out rather than failing to parse it.
      final history = await db.getHistory(
        fhir.R4ResourceType.Patient,
        'hist-4',
      );
      expect(history.map((e) => e.deleted).toList(), [true, false]);
      expect(history.first.resource, isNull);
      expect(history.last.resource, isA<fhir.Patient>());
      expect(
        await db.getResourceHistory(fhir.R4ResourceType.Patient, 'hist-4'),
        hasLength(1),
      );
    });
  });
  group('schema 30: history pages in one total order', () {
    late FhirAntDb db;

    setUp(() async {
      db = FhirAntDb(NativeDatabase.memory());
      await db.initialize();
    });

    tearDown(() async => db.close());

    test('a new store pages history with the history order indexes', () async {
      await db.saveResource(fhir.Patient(id: 'a'.toFhirId));
      final plan = await db
          .customSelect(
            'EXPLAIN QUERY PLAN SELECT rowid FROM resources '
            'ORDER BY last_updated DESC, stamp DESC, version_id DESC, '
            'resource_type DESC, id DESC',
          )
          .get();
      expect(
        plan.map((r) => r.read<String>('detail')).join('; '),
        contains('idx_resources_order'),
      );
      final indexes = (await db
              .customSelect(
                "SELECT name FROM sqlite_master WHERE type = 'index'",
              )
              .get())
          .map((r) => r.read<String>('name'));
      expect(
        indexes,
        containsAll(['idx_resources_history_order', 'idx_resources_order']),
      );
    });

    test(
        'versions sharing a millisecond and a version id are paged in save, '
        'type and id order, none repeated or skipped', () async {
      // One call, so most share a millisecond; each a first version.
      await db.saveResources([
        for (var i = 0; i < 12; i++)
          fhir.Patient(id: 'p${i.toString().padLeft(2, '0')}'.toFhirId),
        for (var i = 0; i < 8; i++) fhir.Organization(id: 'o$i'.toFhirId),
      ]);
      // An update, so a page draws from both halves of the versions.
      await db.saveResource(
        fhir.Patient(id: 'p03'.toFhirId, active: true.toFhirBoolean),
      );

      for (final type in [null, 'Patient']) {
        final paged = <PagedVersion>[];
        for (var offset = 0;; offset += 3) {
          final page = type == null
              ? await db.getSystemHistory(count: 3, offset: offset)
              : await db.getTypeHistory(
                  fhir.R4ResourceType.Patient,
                  count: 3,
                  offset: offset,
                );
          if (page.isEmpty) break;
          paged.addAll(page);
        }
        final all = type == null
            ? await db.getSystemHistory()
            : await db.getTypeHistory(fhir.R4ResourceType.Patient);
        String key(HistoryEntry e) =>
            '${e.resourceType}/${e.id}/${e.versionId}';
        final expected = [...all]..sort((a, b) {
            final byTime = b.lastUpdated.compareTo(a.lastUpdated);
            if (byTime != 0) return byTime;
            final byStamp = b.stamp.compareTo(a.stamp);
            if (byStamp != 0) return byStamp;
            final byVersion = b.versionId.compareTo(a.versionId);
            if (byVersion != 0) return byVersion;
            final byType = b.resourceType.compareTo(a.resourceType);
            if (byType != 0) return byType;
            return b.id.compareTo(a.id);
          });
        expect(paged.map(key).toList(), expected.map(key).toList());
        expect(paged.map(key).toSet(), hasLength(type == null ? 21 : 13));

        // The same pages by position: each starts after the last row of
        // the one before.
        final byPosition = <PagedVersion>[];
        HistoryPosition? after;
        for (;;) {
          final page = type == null
              ? await db.getSystemHistory(count: 3, after: after)
              : await db.getTypeHistory(
                  fhir.R4ResourceType.Patient,
                  count: 3,
                  after: after,
                );
          if (page.isEmpty) break;
          byPosition.addAll(page);
          after = HistoryPosition.of(page.last);
        }
        expect(byPosition.map(key).toList(), expected.map(key).toList());
      }
    });

    test(
        'versions sharing a save time to the microsecond are paged by '
        'version id, type and id, none repeated or skipped', () async {
      await db.saveResources([
        for (var i = 0; i < 12; i++)
          fhir.Patient(id: 'p${i.toString().padLeft(2, '0')}'.toFhirId),
        for (var i = 0; i < 8; i++) fhir.Organization(id: 'o$i'.toFhirId),
      ]);
      await db.saveResource(
        fhir.Patient(id: 'p03'.toFhirId, active: true.toFhirBoolean),
      );
      // fhir_db gives every save its own microsecond; rows copied in from
      // another store by a restore can share one. Put every row on one.
      final stamp = DateTime.utc(2026, 12, 28).microsecondsSinceEpoch;
      for (final table in ['resources', 'resources_history']) {
        await db.customStatement(
          'UPDATE $table SET stamp = $stamp, last_updated = ${stamp ~/ 1000}',
        );
      }

      String key(HistoryEntry e) => '${e.resourceType}/${e.id}/${e.versionId}';
      for (final type in [null, 'Patient']) {
        Future<List<PagedVersion>> page({
          int? count,
          int? offset,
          HistoryPosition? after,
        }) =>
            type == null
                ? db.getSystemHistory(
                    count: count,
                    offset: offset,
                    after: after,
                  )
                : db.getTypeHistory(
                    fhir.R4ResourceType.Patient,
                    count: count,
                    offset: offset,
                    after: after,
                  );
        final all = await page();
        expect(all.map((e) => e.stamp).toSet(), {stamp});
        final expected = [...all]..sort((a, b) {
            final byVersion = b.versionId.compareTo(a.versionId);
            if (byVersion != 0) return byVersion;
            final byType = b.resourceType.compareTo(a.resourceType);
            if (byType != 0) return byType;
            return b.id.compareTo(a.id);
          });
        expect(all.map(key).toList(), expected.map(key).toList());
        expect(all.map(key).toSet(), hasLength(type == null ? 21 : 13));

        final byOffset = <PagedVersion>[];
        for (var offset = 0;; offset += 3) {
          final p = await page(count: 3, offset: offset);
          if (p.isEmpty) break;
          byOffset.addAll(p);
        }
        expect(byOffset.map(key).toList(), expected.map(key).toList());

        final byPosition = <PagedVersion>[];
        HistoryPosition? after;
        for (;;) {
          final p = await page(count: 3, after: after);
          if (p.isEmpty) break;
          byPosition.addAll(p);
          after = HistoryPosition.of(p.last);
        }
        expect(byPosition.map(key).toList(), expected.map(key).toList());
      }

      // The other page query (the one `_at` and a compartment use): the
      // current version of each record, in the same order.
      final at = DateTime.utc(2100);
      final current = await db.getSystemHistory(at: at);
      final currentExpected = [...current]..sort((a, b) {
          final byVersion = b.versionId.compareTo(a.versionId);
          if (byVersion != 0) return byVersion;
          final byType = b.resourceType.compareTo(a.resourceType);
          if (byType != 0) return byType;
          return b.id.compareTo(a.id);
        });
      expect(current.map(key).toList(), currentExpected.map(key).toList());
      expect(current.map(key).toSet(), hasLength(20));
      final currentPaged = <PagedVersion>[];
      for (var offset = 0;; offset += 3) {
        final p = await db.getSystemHistory(at: at, count: 3, offset: offset);
        if (p.isEmpty) break;
        currentPaged.addAll(p);
      }
      expect(
        currentPaged.map(key).toList(),
        currentExpected.map(key).toList(),
      );
    });

    test('a position pages with _since, and not with _at or an offset',
        () async {
      await db.saveResource(fhir.Patient(id: 'old'.toFhirId));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final since = DateTime.now().toUtc();
      await db.saveResources([
        for (var i = 0; i < 5; i++) fhir.Patient(id: 'new$i'.toFhirId),
      ]);
      final first = await db.getSystemHistory(since: since, count: 2);
      final rest = await db.getSystemHistory(
        since: since,
        after: HistoryPosition.of(first.last),
      );
      expect(
        [...first, ...rest].map((e) => e.id).toSet(),
        {for (var i = 0; i < 5; i++) 'new$i'},
      );
      expect(first.length + rest.length, 5);
      final position = HistoryPosition.of(first.last);
      expect(
        () => db.getSystemHistory(at: since, after: position),
        throwsArgumentError,
      );
      expect(
        () => db.getSystemHistory(offset: 2, after: position),
        throwsArgumentError,
      );
    });
  });

  // R4B http.html §3.1.0.12 (hl7.org/fhir/R4B/http.html, read 2026-12-28):
  // history is "sorted with oldest versions last". `last_updated` holds
  // milliseconds and the version id is text, so the versions of one record
  // saved in one millisecond listed 9 above 10, and `_at` gave each of
  // them as current. fhir_db 0.17.0 keeps `stamp`, the save time in
  // microseconds; type and system history order by it here.
  group('schema 52: history keeps save order inside one millisecond', () {
    late FhirAntDb db;

    setUp(() async {
      db = FhirAntDb(NativeDatabase.memory());
      await db.initialize();
    });

    tearDown(() async => db.close());

    fhir.Patient patient(int n) => fhir.Patient(
          id: 'a'.toFhirId,
          name: [fhir.HumanName(family: 'Version $n'.toFhirString)],
        );

    // The next stamps fall a microsecond apart just after a millisecond
    // starts (the store clock never runs back), so the saves that follow
    // share that millisecond.
    Future<void> clockAtMillisecondStart() => db.customStatement(
          'UPDATE store_clock SET last_stamp = '
          '${DateTime.utc(2099).microsecondsSinceEpoch}',
        );

    List<String> versions(Iterable<HistoryEntry> history) => [
          for (final e in history)
            if (e.deleted) 'deleted ${e.versionId}' else e.versionId,
        ];

    Future<void> twelveInOneMillisecond() async {
      await db.saveResource(fhir.Organization(id: 'before'.toFhirId));
      await clockAtMillisecondStart();
      for (var n = 1; n <= 12; n++) {
        await db.saveResource(patient(n));
      }
      final shared = await db
          .customSelect(
            'SELECT count(DISTINCT last_updated) AS ms, '
            'count(DISTINCT stamp) AS us FROM (SELECT last_updated, stamp '
            "FROM resources WHERE resource_type = 'Patient' UNION ALL "
            'SELECT last_updated, stamp FROM resources_history '
            "WHERE resource_type = 'Patient')",
          )
          .getSingle();
      expect(shared.read<int>('ms'), 1, reason: 'one millisecond');
      expect(shared.read<int>('us'), 12, reason: 'twelve save times');
    }

    final newestFirst = [for (var n = 12; n >= 1; n--) '$n'];

    test('twelve versions of one record list newest first, whole and paged',
        () async {
      await twelveInOneMillisecond();
      expect(versions(await db.getSystemHistory()), [...newestFirst, '1']);
      expect(
        versions(await db.getTypeHistory(fhir.R4ResourceType.Patient)),
        newestFirst,
      );

      final byOffset = <PagedVersion>[];
      for (var offset = 0;; offset += 5) {
        final page = await db.getTypeHistory(
          fhir.R4ResourceType.Patient,
          count: 5,
          offset: offset,
        );
        if (page.isEmpty) break;
        byOffset.addAll(page);
      }
      expect(versions(byOffset), newestFirst);

      final byPosition = <PagedVersion>[];
      HistoryPosition? after;
      for (;;) {
        final page = await db.getSystemHistory(count: 5, after: after);
        if (page.isEmpty) break;
        byPosition.addAll(page);
        after = HistoryPosition.of(page.last);
      }
      expect(versions(byPosition), [...newestFirst, '1']);
    });

    test('a compartment page lists them newest first too', () async {
      await twelveInOneMillisecond();
      expect(
        versions(
          await db.getTypeHistory(
            fhir.R4ResourceType.Patient,
            compartment: const CompartmentScope('Patient', 'a'),
          ),
        ),
        newestFirst,
      );
    });

    test('_at gives one current version of each record', () async {
      await twelveInOneMillisecond();
      final at = DateTime.utc(2100);
      final now = await db.getTypeHistory(fhir.R4ResourceType.Patient, at: at);
      expect(versions(now), ['12']);
      expect(
        await db.countTypeHistory(fhir.R4ResourceType.Patient, at: at),
        1,
      );
      final all = await db.getSystemHistory(at: at);
      expect(
        [for (final e in all) '${e.resourceType}/${e.id}/${e.versionId}'],
        unorderedEquals(['Patient/a/12', 'Organization/before/1']),
      );
      expect(await db.countSystemHistory(at: at), 2);
    });

    test('_at cuts at the microsecond', () async {
      await twelveInOneMillisecond();
      final all = await db.getTypeHistory(fhir.R4ResourceType.Patient);
      final second = all.singleWhere((e) => e.versionId == '2');
      // Version 2's own microsecond: version 3, a microsecond later in the
      // same millisecond, was not yet saved.
      final then = await db.getTypeHistory(
        fhir.R4ResourceType.Patient,
        at: DateTime.fromMicrosecondsSinceEpoch(second.stamp, isUtc: true),
      );
      expect(versions(then), ['2']);
      // The same cut inside a compartment.
      final inCompartment = await db.getTypeHistory(
        fhir.R4ResourceType.Patient,
        at: DateTime.fromMicrosecondsSinceEpoch(second.stamp, isUtc: true),
        compartment: const CompartmentScope('Patient', 'a'),
      );
      expect(versions(inCompartment), ['2']);
      expect(
        await db.countTypeHistory(
          fhir.R4ResourceType.Patient,
          at: DateTime.fromMicrosecondsSinceEpoch(second.stamp, isUtc: true),
          compartment: const CompartmentScope('Patient', 'a'),
        ),
        1,
      );
      // A patient outside the compartment, current at a later time, is
      // left out of it.
      await db.saveResource(fhir.Patient(id: 'b'.toFhirId));
      final later = DateTime.utc(2100);
      expect(
        [
          for (final e in await db.getTypeHistory(
            fhir.R4ResourceType.Patient,
            at: later,
          ))
            '${e.id}/${e.versionId}',
        ],
        unorderedEquals(['a/12', 'b/1']),
      );
      expect(
        [
          for (final e in await db.getTypeHistory(
            fhir.R4ResourceType.Patient,
            at: later,
            compartment: const CompartmentScope('Patient', 'a'),
          ))
            '${e.id}/${e.versionId}',
        ],
        ['a/12'],
      );
      expect(
        await db.countTypeHistory(
          fhir.R4ResourceType.Patient,
          at: later,
          compartment: const CompartmentScope('Patient', 'a'),
        ),
        1,
      );
    });

    test('a second delete record written here in that millisecond lists first',
        () async {
      await clockAtMillisecondStart();
      for (var n = 1; n <= 10; n++) {
        await db.saveResource(patient(n));
      }
      await db.deleteResource(fhir.R4ResourceType.Patient, 'a');
      expect(
        await db.addTombstoneOverDelete(fhir.R4ResourceType.Patient, 'a'),
        '12',
      );
      expect(
        versions(await db.getTypeHistory(fhir.R4ResourceType.Patient)),
        ['deleted 12', 'deleted 11', for (var n = 10; n >= 1; n--) '$n'],
      );
    });
  });

  group('schema 23: the current version is stored once', () {
    late FhirAntDb db;

    setUp(() async {
      db = FhirAntDb(NativeDatabase.memory());
      await db.initialize();
    });
    tearDown(() => db.close());

    fhir.Patient patient(String id, [String family = 'A']) =>
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': id,
          'name': [
            {'family': family},
          ],
        });

    test(
        'type and system history list every version once, the current '
        'one from `resources`', () async {
      await db.saveResource(patient('h1'));
      await db.saveResource(patient('h1', 'B'));
      await db.saveResource(patient('h2'));
      await db.saveResource(
        fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': 'o1',
          'status': 'final',
          'code': {
            'coding': [
              {'system': 'http://loinc.org', 'code': '8480-6'},
            ],
          },
          'subject': {'reference': 'Patient/h2'},
        }),
      );
      await db.deleteResource(fhir.R4ResourceType.Patient, 'h2');

      // The table holds only what a save replaced, plus tombstones.
      final rows = await db
          .customSelect(
            'SELECT id, version_id, deleted FROM resources_history '
            'ORDER BY id, version_id',
          )
          .get();
      expect(
        rows
            .map(
              (r) => '${r.read<String>('id')}/${r.read<String>('version_id')}'
                  '${r.read<bool>('deleted') ? '-tombstone' : ''}',
            )
            .toList(),
        ['h1/1', 'h2/1', 'h2/2-tombstone'],
      );

      // Type history: h1 v2 (current), h1 v1, h2 tombstone, h2 v1.
      final type = await db.getTypeHistory(fhir.R4ResourceType.Patient);
      expect(
        type.map((h) => '${h.id}/${h.versionId}${h.deleted ? '-t' : ''}'),
        unorderedEquals(['h1/2', 'h1/1', 'h2/2-t', 'h2/1']),
      );
      expect(await db.countTypeHistory(fhir.R4ResourceType.Patient), 4);
      expect(type.first.lastUpdated.isAfter(type.last.lastUpdated), isTrue);

      // System history adds the Observation's current version.
      expect(await db.countSystemHistory(), 5);
      final system = await db.getSystemHistory();
      expect(system.map((h) => h.id), contains('o1'));

      // Paging cuts the same ordered set.
      final page = await db.getSystemHistory(count: 2, offset: 1);
      expect(page, hasLength(2));
      expect(
        page.map((h) => '${h.id}/${h.versionId}'),
        system.sublist(1, 3).map((h) => '${h.id}/${h.versionId}'),
      );

      // `_at` before the update: h1 at version 1, from the history table.
      final beforeUpdate =
          (await db.getHistory(fhir.R4ResourceType.Patient, 'h1'))
              .last
              .lastUpdated;
      final at = await db.getTypeHistory(
        fhir.R4ResourceType.Patient,
        at: beforeUpdate,
      );
      expect(at.map((h) => '${h.id}/${h.versionId}'), ['h1/1']);

      // The compartment: h2's record, from both tables.
      final inH2 = await db.getSystemHistory(
        compartment: const CompartmentScope('Patient', 'h2'),
      );
      expect(
        inH2.map((h) => '${h.resourceType}/${h.id}/${h.versionId}'),
        unorderedEquals(['Patient/h2/2', 'Patient/h2/1', 'Observation/o1/1']),
      );
    });
  });
}
