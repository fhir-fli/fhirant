// Memory one decoded copy of every StructureDefinition the server ships
// takes: resident size before and after decoding them all and holding the
// list. Run from packages/fhirant_server; writes its lines to the file given.
//
//   dart run tool/sd_memory.dart <out-file>
import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;

Future<void> main(List<String> args) async {
  final out = File(args[0])..writeAsStringSync('');
  void say(String s) {
    stdout.writeln(s);
    out.writeAsStringSync('$s\n', mode: FileMode.append, flush: true);
  }

  final texts = <String>[];
  for (final f in Directory('assets/fhir_spec').listSync()) {
    if (!f.path.endsWith('.ndjson')) continue;
    for (final line in File(f.path).readAsLinesSync()) {
      if (line.contains('"resourceType":"StructureDefinition"')) {
        texts.add(line);
      }
    }
  }
  final bytes = texts.fold<int>(0, (a, t) => a + utf8.encode(t).length);
  // Settle the heap before the baseline.
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  final before = ProcessInfo.currentRss;
  final held = [
    for (final t in texts)
      fhir.StructureDefinition.fromJson(jsonDecode(t) as Map<String, dynamic>),
  ];
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(const Duration(seconds: 1));
  }
  final after = ProcessInfo.currentRss;
  say('${held.length} StructureDefinitions, ${bytes ~/ 1000000} MB of JSON; '
      'resident ${before ~/ 1000000} MB before, ${after ~/ 1000000} MB '
      'holding them: ${(after - before) ~/ 1000000} MB');
}
