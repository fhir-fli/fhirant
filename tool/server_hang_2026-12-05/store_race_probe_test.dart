import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

fhir.Patient p(String id) => fhir.Patient.fromJson({
      'resourceType': 'Patient',
      'id': id,
      'name': [
        {'family': 'Okello'},
      ],
    });

Future<String> outcome(Future<void> f) => f
    .then((_) => 'completed')
    .timeout(const Duration(seconds: 10), onTimeout: () => 'TIMEOUT 10 s');

void main() {
  for (final background in [false, true]) {
    final how = background ? 'createInBackground' : 'same isolate';
    group(how, () {
      late Directory dir;
      late FhirAntDb db;
      setUp(() async {
        dir = await Directory.systemTemp.createTemp('hang_probe_');
        final file = File('${dir.path}/s.db');
        db = FhirAntDb(background
            ? NativeDatabase.createInBackground(file)
            : NativeDatabase(file));
        await db.initialize();
      });
      tearDown(() async {
        await db.close();
        await dir.delete(recursive: true);
      });

      test('control: transaction save alone, fresh connection', () async {
        final r = await outcome(
            db.transaction(() async => db.saveResource(p('a'))));
        stdout.writeln('$how control: $r');
        expect(r, 'completed');
      });

      test('warm registry, then the same race', () async {
        await db.customSearchParameters;
        final outside = db.saveResource(p('o'));
        final tx = db.transaction(() async => db.saveResource(p('t')));
        final r = await outcome(tx);
        final o = await outcome(outside);
        stdout.writeln('$how warm: tx $r, outside $o');
        expect(r, 'completed');
      });

      test('registry load outside, then transaction save', () async {
        final outside = db.customSearchParameters;
        final tx = db.transaction(() async => db.saveResource(p('t')));
        final r = await outcome(tx);
        final o = await outcome(outside);
        stdout.writeln('$how load-then-tx: tx $r, outside $o');
        expect(r, 'completed');
      });

      test('save outside, then transaction save, no gap', () async {
        final outside = db.saveResource(p('o'));
        final tx = db.transaction(() async => db.saveResource(p('t')));
        final r = await outcome(tx);
        final o = await outcome(outside);
        stdout.writeln('$how outside-then-tx: tx $r, outside $o');
        expect(r, 'completed');
      });
    });
  }
}
