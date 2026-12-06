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

final parameter = fhir.SearchParameter.fromJson({
  'resourceType': 'SearchParameter',
  'id': 'sex',
  'url': 'http://example.org/SearchParameter/sex',
  'name': 'sex',
  'status': 'active',
  'description': 'test',
  'code': 'sex',
  'base': ['Patient'],
  'type': 'token',
  'expression': 'Patient.gender',
});

Future<String> outcome(Future<void> f) => f
    .then((_) => 'completed')
    .timeout(const Duration(seconds: 3), onTimeout: () => "TIMEOUT");

void main() {
  late Directory dir;
  late FhirAntDb a;
  late FhirAntDb b;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reload_probe_');
    final file = File('${dir.path}/s.db');
    a = FhirAntDb(NativeDatabase(file));
    await a.initialize();
    b = FhirAntDb(NativeDatabase(file));
    await b.initialize();
    // Both connections have built their list: the start-up case is over.
    await a.customSearchParameters;
    await b.customSearchParameters;
    await a.saveResource(p('warm'));
  });
  tearDown(() async {
    await a.searchParameterIndexing.idle;
    await b.searchParameterIndexing.idle;
    await a.close();
    await b.close();
    await dir.delete(recursive: true);
  });

  test('A: race after each of 30 uploads through B', () async {
    var frozen = 0;
    for (var i = 0; i < 30; i++) {
      final json = parameter.toJson()..['description'] = 'test $i';
      await b.saveResource(fhir.SearchParameter.fromJson(json));
      await b.searchParameterIndexing.idle;
      await a.searchParameterIndexing.idle;
      final gen = await a.searchParameterGeneration();
      final before = a.customSearchParametersIfLoaded;
      final outside = a.saveResource(p('o$i'));
      final tx = a.transaction(() async => a.saveResource(p('t$i')));
      final r = await outcome(tx);
      final o = await outcome(outside);
      final desc = identical(before, a.customSearchParametersIfLoaded)
          ? 'same' : 'rebuilt';
      stdout.writeln('reload $i gen $gen tx $r outside $o A-registry $desc');
      if (r != 'completed') {
        frozen++;
        break;
      }
    }
    stdout.writeln('frozen $frozen');
  });
}
