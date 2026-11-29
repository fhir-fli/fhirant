// Real Argon2id hashes at sign-in.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_db/fhir_db.dart'
    show SearchParameterIndexState, SearchParameterIndexStatus;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// The Search index tab's route, `GET /admin/search-parameters`, against a
/// real store: every stored SearchParameter, what the store does with it,
/// and its indexing record (fhir_db `SearchParameterIndexing.status`). The
/// definitions follow custom_search_parameter tests in fhir_r4_db (US Core
/// `SearchParameter-us-core-race` shape: code, base Patient, token).
void main() {
  const adminName = 'admin-one';
  const adminPassword = 'Admin-own-pass-7q';
  const raceUrl =
      'http://hl7.org/fhir/us/core/StructureDefinition/us-core-race';

  late FhirAntDb db;
  late DeviceConsole console;
  late DeviceSession admin;

  Map<String, dynamic> parameter({
    required String id,
    required String code,
    String type = 'token',
    String status = 'active',
    String expression =
        "Patient.extension.where(url = '$raceUrl').extension.value.code",
  }) =>
      {
        'resourceType': 'SearchParameter',
        'id': id,
        'url': 'http://example.org/SearchParameter/$id',
        'name': id,
        'status': status,
        'description': 'test',
        'code': code,
        'base': ['Patient'],
        'type': type,
        'expression': expression,
      };

  Map<String, dynamic> patient(String id, List<String> families) => {
        'resourceType': 'Patient',
        'id': id,
        'extension': [
          {
            'url': raceUrl,
            'extension': [
              {
                'url': 'ombCategory',
                'valueCoding': {
                  'system': 'urn:oid:2.16.840.1.113883.6.238',
                  'code': '2028-9',
                },
              },
            ],
          },
        ],
        'name': [
          for (final f in families) {'family': f},
        ],
      };

  Future<void> put(Map<String, dynamic> resource) async {
    final r = await console.send(
      'PUT',
      '/${resource['resourceType']}/${resource['id']}',
      token: admin.token,
      body: resource,
    );
    expect(r.status, anyOf(200, 201), reason: r.text);
  }

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await AdminProvisioning.createInitialAdmin(db, adminName, adminPassword);
    console = DeviceConsole(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    admin = (await console.signIn(adminName, adminPassword)).value!;
  });

  tearDown(() async {
    await console.close();
    await db.searchParameterIndexing.idle;
    await db.close();
  });

  test('only an administrator reads it', () async {
    expect(
      (await console.send('GET', '/admin/search-parameters')).status,
      401,
    );
    final nurse = await issueTestToken(db, username: 'nurse-a');
    expect(
      (await console.send(
        'GET',
        '/admin/search-parameters',
        token: nurse,
      ))
          .status,
      403,
    );
  });

  test('an empty store lists nothing', () async {
    final r = await console.searchParameters(admin);
    expect(r.ok, isTrue);
    expect(r.value!.parameters, isEmpty);
    expect(r.value!.removed, isEmpty);
    expect(r.value!.busy, isFalse);
  });

  test(
      'each stored parameter: indexed and done, indexed and failed, '
      'inactive, rejected', () async {
    await put(patient('two', ['Shaw', 'Okello']));
    await put(parameter(id: 'race', code: 'race'));
    // `single()` over a patient with two family names: the run fails
    // (fhir_r4_db search_parameter_change_test).
    await put(
      parameter(
        id: 'family-one',
        code: 'family-one',
        type: 'string',
        expression: 'Patient.name.family.single()',
      ),
    );
    await put(parameter(id: 'draft', code: 'draft', status: 'draft'));
    // A definition the store cannot register, stored before uploads were
    // checked (fhir_db `rejected`): written to the table directly, as an
    // older store holds it. `base` is not an R4 resource type.
    await db.customStatement(
      'INSERT INTO resources (resource_type, id, resource, last_updated, '
      "version_id) VALUES ('SearchParameter', 'old', ?, 0, '1')",
      [
        jsonEncode({
          ...parameter(id: 'old', code: 'old'),
          'base': ['NotAType'],
        }),
      ],
    );
    await db.searchParameterIndexing.idle;

    final report = (await console.searchParameters(admin)).value!;
    final byId = {for (final p in report.parameters) p.id: p};
    expect(byId.keys, ['draft', 'family-one', 'old', 'race']);

    final race = byId['race']!;
    expect(race.use, 'indexed');
    expect(race.code, 'race');
    expect(race.type, 'token');
    expect(race.bases, ['Patient']);
    expect(race.expression, contains(raceUrl));
    expect(race.indexing!.state, 'done');
    expect(race.indexing!.resourcesRead, 1);
    expect(race.indexing!.finished, isNotNull);
    expect(race.indexing!.error, isNull);

    final failed = byId['family-one']!;
    expect(failed.use, 'indexed');
    expect(failed.indexing!.state, 'failed');
    expect(failed.indexing!.error, isNotEmpty);
    expect(failed.indexing!.resourcesRead, isNull);

    final draft = byId['draft']!;
    expect(draft.use, 'inactive');
    expect(draft.status, 'draft');
    expect(draft.type, isNull);
    expect(draft.indexing, isNull);

    final old = byId['old']!;
    expect(old.use, 'rejected');
    expect(old.reason, contains('NotAType'));
    expect(old.indexing, isNull);

    expect(report.removed, isEmpty);
    expect(report.busy, isFalse);
  });

  test('a deleted parameter leaves its code under removed', () async {
    await put(patient('one', ['Shaw']));
    await put(parameter(id: 'race', code: 'race'));
    await db.searchParameterIndexing.idle;
    final r = await console.send(
      'DELETE',
      '/SearchParameter/race',
      token: admin.token,
    );
    expect(r.status, anyOf(200, 204), reason: r.text);
    await db.searchParameterIndexing.idle;

    final report = (await console.searchParameters(admin)).value!;
    expect(report.parameters, isEmpty);
    expect(report.removed.map((x) => x.code), ['race']);
    expect(report.removed.single.indexing.state, 'done');
  });

  test('every indexing state is written as the store gives it', () {
    final at = DateTime.utc(2026, 11, 28, 9, 30);
    for (final (state, name) in [
      (SearchParameterIndexState.waiting, 'waiting'),
      (SearchParameterIndexState.running, 'running'),
      (SearchParameterIndexState.done, 'done'),
      (SearchParameterIndexState.failed, 'failed'),
    ]) {
      final json = indexingJson(
        SearchParameterIndexStatus(code: 'c', state: state, queued: at),
      );
      expect(json['state'], name);
      expect(json['interrupted'], isFalse);
      expect(json['queued'], '2026-11-28T09:30:00.000Z');
      expect(json.containsKey('error'), isFalse);
    }
    // A run whose process ended: waiting, interrupted, when it began.
    final cut = IndexingRecord.fromJson(
      indexingJson(
        SearchParameterIndexStatus(
          code: 'c',
          state: SearchParameterIndexState.waiting,
          queued: at,
          interrupted: true,
          runningSince: at.add(const Duration(minutes: 1)),
        ),
      ),
    );
    expect(cut.state, 'waiting');
    expect(cut.interrupted, isTrue);
    expect(cut.runningSince, at.add(const Duration(minutes: 1)));
  });

  test('busy while any code waits or runs', () {
    Map<String, dynamic> row(String state) => {
          'id': state,
          'use': 'indexed',
          'indexing': {'state': state, 'queued': '2026-11-28T09:30:00Z'},
        };
    for (final (state, busy) in [
      ('waiting', true),
      ('running', true),
      ('done', false),
      ('failed', false),
    ]) {
      expect(
        SearchIndexReport.fromJson({
          'parameters': [row(state)],
        }).busy,
        busy,
        reason: state,
      );
      expect(
        SearchIndexReport.fromJson({
          'removed': [
            {'code': 'gone', 'state': state, 'queued': '2026-11-28T09:30:00Z'},
          ],
        }).busy,
        busy,
        reason: 'removed $state',
      );
    }
  });
}
