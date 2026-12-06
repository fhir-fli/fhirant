// Where the audit feed's per-entry time goes: one AuditEvent validated
// against the store's definitions, timed, with lookups to the store
// counted and timed. Run from packages/fhirant_server:
//   dart run tool/audit_feed_speed_2026-12-06/measure.dart
// Writes one line per step to stdout, flushed.
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_node/fhir_node.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_validation/fhir_r4_validation.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/db_resource_cache.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';

class Counting extends DbResourceCache {
  Counting(super.db);
  int calls = 0;
  final watch = Stopwatch();
  final urls = <String, int>{};
  @override
  Future<FhirNode?> getCanonicalResource(String url, [String? version]) async {
    calls++;
    urls[url] = (urls[url] ?? 0) + 1;
    watch.start();
    try {
      return await super.getCanonicalResource(url, version);
    } finally {
      watch.stop();
    }
  }

  @override
  Future<FhirNode?> getStructureDefinition(String url) async {
    calls++;
    urls[url] = (urls[url] ?? 0) + 1;
    watch.start();
    try {
      return await super.getStructureDefinition(url);
    } finally {
      watch.stop();
    }
  }
}

void say(String s) => stdout.writeln(s);

Future<void> main() async {
  final db = FhirAntDb(NativeDatabase.memory());
  await db.initialize();
  const dir = 'assets/fhir_spec';
  Stream<String> lines(String file, [bool Function(String)? keep]) =>
      Stream.fromIterable(
        File('$dir/$file')
            .readAsLinesSync()
            .where((l) => l.trim().isNotEmpty && (keep?.call(l) ?? true)),
      );
  await loadSpecLines(db, lines('profiles-types.ndjson'), 'types');
  await loadSpecLines(
    db,
    lines(
      'profiles-resources.ndjson',
      (l) => l.contains(
        '"url":"http://hl7.org/fhir/StructureDefinition/AuditEvent"',
      ),
    ),
    'resources',
  );
  await loadSpecLines(db, lines('valuesets.ndjson'), 'valuesets');
  final event = fhir.AuditEvent.fromJson({
    'resourceType': 'AuditEvent',
    'type': {
      'system': 'http://terminology.hl7.org/CodeSystem/audit-event-type',
      'code': 'rest',
    },
    'action': 'R',
    'recorded': '2026-12-06T08:00:00Z',
    'outcome': '0',
    'agent': [
      {
        'who': {
          'identifier': {'system': 'urn:fhirant:users', 'value': '1'},
          'display': 'nurse',
        },
        'requestor': true,
      },
    ],
    'source': {
      'observer': {
        'identifier': {
          'system': 'urn:ietf:rfc:3986',
          'value': 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d',
        },
        'display': 'FHIRant Server',
      },
    },
  });
  final shared = Counting(db);
  for (var i = 0; i < 3; i++) {
    for (final fresh in [true, false]) {
      final cache = fresh ? Counting(db) : shared;
      final calls0 = cache.calls;
      final t0 = cache.watch.elapsedMilliseconds;
      final w = Stopwatch()..start();
      final r = await const FhirValidationEngine().validateFhirMap(
        structureToValidate: event.toJson(),
        resourceCache: cache,
      );
      say('run $i ${fresh ? 'fresh cache ' : 'shared cache'}: '
          '${w.elapsedMilliseconds} ms total, '
          '${cache.calls - calls0} lookups, '
          '${cache.watch.elapsedMilliseconds - t0} ms in lookups, '
          'errors ${r.hasErrors}');
    }
  }
  final top = shared.urls.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  for (final e in top.take(10)) {
    say('lookup ${e.value}x ${e.key}');
  }
  await db.close();
}
