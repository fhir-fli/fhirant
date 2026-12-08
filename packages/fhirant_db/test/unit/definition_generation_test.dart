import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// The count a server compares before it reuses its decoded
/// StructureDefinitions (schema 38, `definition_generation`). It must move
/// on every write of one, through every path and every connection, and on
/// nothing else; a missed write would leave validation reading an old
/// definition. A restore is checked where the cipher is
/// (fhirant_server test/services/backup_file_test.dart).
void main() {
  late Directory dir;
  late File file;
  late FhirAntDb db;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_db_defgen_');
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

  test('a new, changed or deleted StructureDefinition moves the count',
      () async {
    final start = await db.structureDefinitionGeneration();
    await db.saveResource(definition('one'));
    final created = await db.structureDefinitionGeneration();
    expect(created, greaterThan(start));
    await db.saveResource(definition('one', title: 'B'));
    final changed = await db.structureDefinitionGeneration();
    expect(changed, greaterThan(created));
    await db.deleteResource(fhir.R4ResourceType.StructureDefinition, 'one');
    expect(await db.structureDefinitionGeneration(), greaterThan(changed));
  });

  test('a write of any other type leaves the count alone', () async {
    final start = await db.structureDefinitionGeneration();
    await db.saveResource(
      fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p1'}),
    );
    await db.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    expect(await db.structureDefinitionGeneration(), start);
  });

  test('a write through another connection to the file moves the count',
      () async {
    final other = FhirAntDb(NativeDatabase(file));
    await other.initialize();
    try {
      final start = await db.structureDefinitionGeneration();
      await other.saveResource(definition('two'));
      expect(await db.structureDefinitionGeneration(), greaterThan(start));
    } finally {
      await other.close();
    }
  });

  test('a store from schema 37 gets the count on opening', () async {
    await db.customStatement('DROP TABLE definition_generation');
    for (final e in ['insert', 'update', 'delete']) {
      await db.customStatement('DROP TRIGGER definition_generation_$e');
    }
    await db.customStatement('PRAGMA user_version = 37');
    await db.close();
    db = FhirAntDb(NativeDatabase(file));
    await db.initialize();
    final start = await db.structureDefinitionGeneration();
    await db.saveResource(definition('four'));
    expect(await db.structureDefinitionGeneration(), greaterThan(start));
  });
}
