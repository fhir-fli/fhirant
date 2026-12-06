import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

void main() {
  test('cold registry load time, empty store, 5 fresh stores', () async {
    for (var i = 0; i < 5; i++) {
      final dir = await Directory.systemTemp.createTemp('load_time_');
      final db = FhirAntDb(NativeDatabase(File('${dir.path}/s.db')));
      await db.initialize();
      final sw = Stopwatch()..start();
      await db.customSearchParameters;
      final cold = sw.elapsedMicroseconds;
      sw.reset();
      await db.customSearchParameters;
      stdout.writeln('run $i cold_us $cold warm_us ${sw.elapsedMicroseconds}');
      await db.close();
      await dir.delete(recursive: true);
    }
  });
}
