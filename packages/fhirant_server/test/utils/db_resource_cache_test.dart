import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/db_resource_cache.dart';
import 'package:test/test.dart';

/// The store's StructureDefinitions are read and decoded once and kept
/// until one is written (db_resource_cache.dart `_DecodedDefinitions`).
/// Read on every ask, one AuditEvent took 18.7 minutes to validate
/// (tool/audit_feed_speed_2026-12-08). Kept past a write, validation would
/// read an old definition, so every write path must be seen.
void main() {
  late Directory dir;
  late File file;
  late FhirAntDb db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_defs_');
    file = File('${dir.path}/fhirant.sqlite');
    db = FhirAntDb(NativeDatabase(file));
    await db.initialize();
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  fhir.StructureDefinition definition(String id, {String title = 'A'}) =>
      fhir.StructureDefinition.fromJson({
        'resourceType': 'StructureDefinition',
        'id': id,
        'url': 'http://example.org/StructureDefinition/$id',
        'name': id,
        'title': title,
        'status': 'active',
        'kind': 'resource',
        'abstract': false,
        'type': 'Patient',
        'baseDefinition': 'http://hl7.org/fhir/StructureDefinition/Patient',
        'derivation': 'constraint',
      });

  Future<List<String>> titles(FhirAntDb store) async => [
        for (final sd in await DbResourceCache(store).getStructureDefinitions())
          (sd as fhir.StructureDefinition).title!.valueString!,
      ]..sort();

  test(
      'eighty asks, from new caches as each request makes, read the store '
      'once', () async {
    await db.saveResource(definition('one'));
    final before = structureDefinitionReads;
    for (var i = 0; i < 80; i++) {
      expect(await titles(db), ['A']);
    }
    expect(structureDefinitionReads - before, 1);
  });

  test('a changed definition is read again at the next ask', () async {
    await db.saveResource(definition('one'));
    expect(await titles(db), ['A']);
    await db.saveResource(definition('one', title: 'B'));
    expect(await titles(db), ['B']);
  });

  test('a deleted definition is gone at the next ask', () async {
    await db.saveResource(definition('one'));
    await db.saveResource(definition('two', title: 'B'));
    expect(await titles(db), ['A', 'B']);
    await db.deleteResource(fhir.R4ResourceType.StructureDefinition, 'one');
    expect(await titles(db), ['B']);
  });

  test(
      'a definition saved through another connection to the file is seen '
      "at this connection's next ask", () async {
    expect(await titles(db), isEmpty);
    final other = FhirAntDb(NativeDatabase(file));
    await other.initialize();
    try {
      await other.saveResource(definition('one'));
    } finally {
      await other.close();
    }
    expect(await titles(db), ['A']);
  });

  test('two stores keep their own lists', () async {
    final second = FhirAntDb(NativeDatabase.memory());
    await second.initialize();
    try {
      await db.saveResource(definition('one'));
      await second.saveResource(definition('two', title: 'B'));
      expect(await titles(db), ['A']);
      expect(await titles(second), ['B']);
    } finally {
      await second.close();
    }
  });
}
