import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:fhir_r4_path/fhir_r4_path.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

void main() {
  test('split of the first load: engine, then the SELECT', () async {
    final sw = Stopwatch()..start();
    await FHIRPathEngine.create(WorkerContext());
    stdout.writeln('engine_first_us ${sw.elapsedMicroseconds}');
    for (var i = 0; i < 4; i++) {
      sw.reset();
      await FHIRPathEngine.create(WorkerContext());
      stdout.writeln('engine_again_us ${sw.elapsedMicroseconds}');
    }
    final dir = await Directory.systemTemp.createTemp('split_');
    final db = FhirAntDb(NativeDatabase(File('${dir.path}/s.db')));
    await db.initialize();
    for (var i = 0; i < 5; i++) {
      sw.reset();
      await db.customSelect(
        'SELECT * FROM resources WHERE resource_type = ?',
        variables: [Variable.withString('SearchParameter')],
      ).get();
      stdout.writeln('select_us ${sw.elapsedMicroseconds}');
    }
    sw.reset();
    await db.customSearchParameters;
    stdout.writeln('whole_load_after_engine_warm_us ${sw.elapsedMicroseconds}');
    await db.close();
    await dir.delete(recursive: true);
  });
}
