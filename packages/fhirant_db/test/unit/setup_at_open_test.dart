import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// A save outside any transaction and a transaction sent together to a
/// store just opened, as the phone's server gets a search and a
/// transaction Bundle just after Start. On fhir_db 0.16.4, whose setup ran
/// at first use, neither finished; the phone's server froze 8 of 8 times
/// (tool/server_hang_2026-12-05). fhir_db 0.16.5 runs the setup while the
/// store opens (`prepareStore`), which this store's own `migration` wires.
void main() {
  fhir.Patient patient(String id) => fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': id,
        'name': [
          {'family': 'Okello'},
        ],
      });

  Future<String> finishes(Future<void> f) => f
      .then((_) => 'finished')
      .timeout(const Duration(seconds: 10), onTimeout: () => 'waited 10 s');

  for (final background in [false, true]) {
    group(background ? 'own isolate' : 'same isolate', () {
      late Directory dir;
      late FhirAntDb db;

      setUp(() async {
        dir = await Directory.systemTemp.createTemp('fhirant_db_open_');
        final file = File('${dir.path}/fhirant.db');
        db = FhirAntDb(
          background
              ? NativeDatabase.createInBackground(file)
              : NativeDatabase(file),
        );
        await db.initialize();
      });

      tearDown(() async {
        await db.searchParameterIndexing.idle;
        await db.close();
        await dir.delete(recursive: true);
      });

      test('a save and a transaction sent together both finish', () async {
        final outside = db.saveResource(patient('outside'));
        final inside =
            db.transaction(() async => db.saveResource(patient('inside')));
        expect(await finishes(inside), 'finished');
        expect(await finishes(outside), 'finished');
      });

      test('the uploaded search parameters are read while opening', () {
        expect(db.customSearchParametersIfLoaded, isNotNull);
      });
    });
  }
}
