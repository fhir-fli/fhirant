import 'dart:async';

import 'package:drift/drift.dart' show TableUpdateQuery;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// A write by raw statement tells drift's watchers, as an ordinary save
/// does: drift's `customStatement` does not (drift 2.36.0
/// connection_user.dart), and Scarab's open chart kept showing records
/// [FhirAntDb.removeLocally] had taken off (Scarab security, measured
/// 2026-12-27).
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() => db.close());

  /// The tables named in each `tableUpdates` event on [names] while [act]
  /// runs, and for a moment after.
  Future<Set<String>> announced(
    List<String> names,
    Future<void> Function() act,
  ) async {
    final seen = <String>{};
    final sub = db
        .tableUpdates(TableUpdateQuery.any())
        .listen((updates) => seen.addAll(updates.map((u) => u.table)));
    await act();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await sub.cancel();
    return seen.intersection(names.toSet());
  }

  test('a save is announced (control)', () async {
    expect(
      await announced(
        ['resources'],
        () => db.saveResource(fhir.Patient(id: fhir.FhirId('p1'))),
      ),
      {'resources'},
    );
  });

  test('taking a record off is announced', () async {
    await db.saveResource(fhir.Patient(id: fhir.FhirId('p1')));
    await db.saveResource(fhir.Patient(id: fhir.FhirId('p1')));
    expect(
      await announced(
        ['resources', 'resources_history'],
        () => db.removeLocally(['Patient/p1']),
      ),
      {'resources', 'resources_history'},
    );
    expect(await db.getResource(fhir.R4ResourceType.Patient, 'p1'), isNull);
  });

  test('a tombstone over a delete is announced', () async {
    await db.saveResource(fhir.Patient(id: fhir.FhirId('p1')));
    await db.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    expect(
      await announced(
        ['resources_history'],
        () async => expect(
          await db.addTombstoneOverDelete(fhir.R4ResourceType.Patient, 'p1'),
          isNotNull,
        ),
      ),
      {'resources_history'},
    );
  });

  test('nothing taken off, nothing announced', () async {
    expect(
      await announced(
        ['resources', 'resources_history'],
        () => db.removeLocally(const []),
      ),
      isEmpty,
    );
  });
}
