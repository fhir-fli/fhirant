import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

void main() {
  test('split: generation, re-index resume, then the rest', () async {
    for (var i = 0; i < 5; i++) {
      final dir = await Directory.systemTemp.createTemp('split3_');
      final db = FhirAntDb(NativeDatabase(File('${dir.path}/s.db')));
      await db.initialize();
      final sw = Stopwatch()..start();
      await db.searchParameterGeneration();
      final gen = sw.elapsedMicroseconds;
      sw.reset();
      db.searchParameterIndexing.resume();
      await db.searchParameterIndexing.idle;
      final resume = sw.elapsedMicroseconds;
      sw.reset();
      await db.customSearchParameters;
      stdout.writeln('run $i generation_first_us $gen resume_us $resume '
          'rest_of_load_us ${sw.elapsedMicroseconds}');
      await db.searchParameterIndexing.idle;
      await db.close();
      await dir.delete(recursive: true);
    }
  });
}
