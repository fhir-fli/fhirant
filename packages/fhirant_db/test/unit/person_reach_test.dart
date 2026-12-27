import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 51: what each person a phone synced as may do above, and where
/// their own take-down stopped; and taking records off a phone whose
/// people may no longer read them.
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() => db.close());

  test('each person keeps their own reach and place, per main server',
      () async {
    final start = await db.leftMark();
    expect(await db.personReach('https://a', 'p1'), isNull);
    expect(
      await db.setPersonScopes(
        'https://a',
        'p1',
        scopes: ['user/Patient.crus'],
        since: start,
      ),
      isTrue,
    );
    await db.setPersonScopes('https://a', 'p2',
        scopes: ['user/*.rs'], since: start);
    await db.setPersonScopes('https://b', 'p1',
        scopes: ['user/*.rs'], since: start);
    // A place read under the scopes recorded is kept.
    await db.setPersonPlace(
      'https://a',
      'p1',
      remoteSince: '2026-12-26T10:00:00.000Z',
      readWith: ['user/Patient.crus'],
      since: start,
    );
    final r = await db.personReach('https://a', 'p1');
    expect(r!.scopes, ['user/Patient.crus']);
    expect(r.remoteSince, '2026-12-26T10:00:00.000Z');
    // The same scopes again keep the place.
    await db.setPersonScopes(
      'https://a',
      'p1',
      scopes: ['user/Patient.crus'],
      since: start,
    );
    expect(
      (await db.personReach('https://a', 'p1'))!.remoteSince,
      '2026-12-26T10:00:00.000Z',
    );
    expect(await db.peopleReach('https://a'), {
      'p1': ['user/Patient.crus'],
      'p2': ['user/*.rs'],
    });
    // Other scopes start the place again; a place read under the old ones
    // is not kept.
    await db.setPersonScopes('https://a', 'p1',
        scopes: ['user/*.rs'], since: start);
    expect((await db.personReach('https://a', 'p1'))!.remoteSince, isNull);
    await db.setPersonPlace(
      'https://a',
      'p1',
      remoteSince: '2026-12-26T11:00:00.000Z',
      readWith: ['user/Patient.crus'],
      since: start,
    );
    expect((await db.personReach('https://a', 'p1'))!.remoteSince, isNull);
    // One who left is recorded by no run that began before they left.
    await db.personLeft('p1');
    expect(await db.peopleReach('https://a'), {
      'p2': ['user/*.rs'],
    });
    expect(await db.peopleReach('https://b'), isEmpty);
    expect(
      await db.setPersonScopes(
        'https://a',
        'p1',
        scopes: ['user/*.rs'],
        since: start,
      ),
      isFalse,
    );
    await db.setPersonPlace(
      'https://a',
      'p1',
      remoteSince: '2026-12-26T12:00:00.000Z',
      readWith: ['user/*.rs'],
      since: start,
    );
    expect(await db.personReach('https://a', 'p1'), isNull);
    // A run begun after is.
    expect(
      await db.setPersonScopes(
        'https://a',
        'p1',
        scopes: ['user/*.rs'],
        since: await db.leftMark(),
      ),
      isTrue,
    );
    // Lost access at one main server stops only runs there.
    final mark = await db.leftMark();
    await db.personLeft('p2', peer: 'https://a');
    expect(
      await db.setPersonScopes('https://b', 'p2',
          scopes: ['user/*.rs'], since: mark),
      isTrue,
    );
    expect(
      await db.setPersonScopes('https://a', 'p2',
          scopes: ['user/*.rs'], since: mark),
      isFalse,
    );
    expect(
      FhirAntDb.serverStateTables,
      containsAll(['sync_person_reach', 'sync_person_left']),
    );
  });

  test(
      'a record taken off leaves no version, index row or sync bookkeeping, '
      'and no delete; others stay', () async {
    for (final id in ['o1', 'o2']) {
      await db.saveResource(
        fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': id,
          'status': 'final',
          'code': {'text': 'Weight $id'},
          'contained': [
            {'resourceType': 'Patient', 'id': 'c', 'gender': 'female'},
          ],
        }),
      );
    }
    await db.saveResource(
      fhir.Observation.fromJson({
        'resourceType': 'Observation',
        'id': 'o1',
        'status': 'amended',
        'code': {'text': 'Weight o1'},
      }),
    );
    await db.setSyncPair(
      'https://a',
      'Observation/o1',
      local: '2',
      remote: '5',
    );
    await db.setSyncWaiting('https://a', {'Observation/o1'});
    for (final key in ['Observation/o1', 'Observation/o2']) {
      await db.addSyncClashes(
        [
          (
            key: key,
            field: 'valueString',
            keptFromBelow: false,
            below: '"positive"',
            above: '"negative"',
            belowAt: 1,
            aboveAt: 2,
            belowBy: null,
            aboveBy: null,
            settledAt: 'https://a',
            sentBy: null,
          ),
        ],
        at: DateTime.utc(2026, 12, 26),
      );
    }
    expect(
      await db.keysOfTypes({'Observation', 'Patient'}),
      {'Observation/o1', 'Observation/o2'},
    );
    Future<int> indexRows(String id) async {
      var n = 0;
      for (final table in FhirDb.searchTableNames) {
        final row = await db.customSelect(
          'SELECT COUNT(*) AS n FROM "$table" WHERE id = ? OR id LIKE ?',
          variables: [
            Variable.withString(id),
            Variable.withString('Observation/$id#%'),
          ],
        ).getSingle();
        n += row.read<int>('n');
      }
      return n;
    }

    expect(await indexRows('o1'), greaterThan(0));
    expect(await indexRows('o2'), greaterThan(0));
    await db.removeLocally(['Observation/o1']);
    expect(
      await db.getResource(fhir.R4ResourceType.Observation, 'o1'),
      isNull,
    );
    expect(await db.getHistory(fhir.R4ResourceType.Observation, 'o1'), isEmpty);
    expect(await db.latestVersionId('Observation', 'o1'), isNull);
    expect(await indexRows('o1'), 0);
    expect(await db.syncPair('https://a', 'Observation/o1'), isNull);
    expect(await db.syncWaiting('https://a'), isEmpty);
    // The values that lost to a later save are the record's own fields.
    expect([for (final c in await db.syncClashes()) c.key], ['Observation/o2']);
    expect(
      await db.getResource(fhir.R4ResourceType.Observation, 'o2'),
      isNotNull,
    );
    expect(await indexRows('o2'), greaterThan(0));
    expect(await db.keysOfTypes({'Observation'}), {'Observation/o2'});
  });
}
