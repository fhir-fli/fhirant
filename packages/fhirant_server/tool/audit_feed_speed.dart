// Where the time goes when this server validates one AuditEvent from a
// device (audit_feed.dart auditEventInvalid). Loads the whole shipped
// specification into a fresh file store, as a server's first boot does,
// then validates the same sign-in event [runs] times, timing each call the
// validator makes to the store (DbResourceCache). One line per run, written
// as it happens, to the file given as the first argument.
//
//   dart run tool/audit_feed_speed.dart <out-file> [runs] [full|partial] [memo]
//
// full: every file the server ships, as a real server holds. partial: the
// data types, the AuditEvent definition and the value sets, as
// test/integration/audit_feed_test.dart loads.
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_node/fhir_node.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_validation/fhir_r4_validation.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/db_resource_cache.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';

final _ms = <String, int>{};
final _calls = <String, int>{};
void Function(String)? _log;

Future<T> _timed<T>(String name, Future<T> Function() f) async {
  final sw = Stopwatch()..start();
  try {
    return await f();
  } finally {
    final took = sw.elapsedMilliseconds;
    if (took >= 100) _log?.call('  $name took $took ms');
    _ms[name] = (_ms[name] ?? 0) + took;
    _calls[name] = (_calls[name] ?? 0) + 1;
  }
}

class _TimedCache extends DbResourceCache {
  _TimedCache(super.db, {this.memo = false});

  /// Keep the first answer to getStructureDefinitions for this cache's
  /// life (one validation): what a fix would do.
  final bool memo;
  Future<List<FhirNode>>? _all;
  @override
  Future<FhirNode?> getCanonicalResource(String url, [String? version]) =>
      _timed(
        'getCanonicalResource',
        () => super.getCanonicalResource(url, version),
      );
  @override
  Future<FhirNode?> getStructureDefinition(String url) =>
      _timed('getStructureDefinition', () => super.getStructureDefinition(url));
  @override
  Future<List<FhirNode>> getStructureDefinitions() => _timed(
        'getStructureDefinitions',
        memo
            ? () => _all ??= super.getStructureDefinitions()
            : super.getStructureDefinitions,
      );
  @override
  Future<FhirNode?> getCodeSystem(String url, [String? version]) =>
      _timed('getCodeSystem', () => super.getCodeSystem(url, version));
  @override
  Future<List<String>> getResourceNames() =>
      _timed('getResourceNames', super.getResourceNames);
}

const Map<String, Object> _event = {
  'resourceType': 'AuditEvent',
  'type': {
    'system': 'http://dicom.nema.org/resources/ontology/DCM',
    'code': '110114',
    'display': 'User Authentication',
  },
  'subtype': [
    {
      'system': 'http://dicom.nema.org/resources/ontology/DCM',
      'code': '110122',
      'display': 'Login',
    },
  ],
  'action': 'E',
  'recorded': '2026-12-06T08:00:00Z',
  'outcome': '0',
  'agent': [
    {
      'who': {
        'reference': 'Practitioner/on-the-phone',
        'identifier': {
          'system': 'urn:ietf:rfc:3986',
          'value': 'urn:uuid:3f2a9c1e-5b7d-4e8f-9a0b-1c2d3e4f5a6b',
        },
      },
      'requestor': true,
    },
  ],
  'source': {
    'observer': {
      'type': 'Device',
      'identifier': {
        'system': 'urn:ietf:rfc:3986',
        'value': 'urn:uuid:0a1b2c3d-4e5f-4061-8273-94a5b6c7d8e9',
      },
      'display': 'Scarab on this device',
    },
  },
};

Future<void> main(List<String> args) async {
  final out = File(args[0])..writeAsStringSync('');
  final runs = args.length > 1 ? int.parse(args[1]) : 5;
  final full = args.length <= 2 || args[2] == 'full';
  final memo = args.length > 3 && args[3] == 'memo';
  void say(String s) {
    stdout.writeln(s);
    out.writeAsStringSync('$s\n', mode: FileMode.append, flush: true);
  }

  _log = say;

  final dir = Directory.systemTemp.createTempSync('claude-speed-');
  final db = FhirAntDb(NativeDatabase(File('${dir.path}/store.db')));
  var sw = Stopwatch()..start();
  if (full) {
    await loadSpecResources(db, 'assets/fhir_spec');
  } else {
    await _partial(db);
  }
  say('spec (${full ? 'full' : 'partial'}${memo ? ', memo' : ''}) loaded in '
      '${sw.elapsed.inSeconds} s');
  final event = fhir.AuditEvent.fromJson(_event);
  for (var i = 1; i <= runs; i++) {
    _ms.clear();
    _calls.clear();
    sw = Stopwatch()..start();
    final results = await const FhirValidationEngine().validateFhirMap(
      structureToValidate: event.toJson(),
      resourceCache: _TimedCache(db, memo: memo),
    );
    final total = sw.elapsedMilliseconds;
    final store = _ms.values.fold<int>(0, (a, b) => a + b);
    final calls = [
      for (final k in _calls.keys) '$k ${_calls[k]}x ${_ms[k]} ms',
    ].join('; ');
    say(
      'run $i: $total ms total, $store ms in store calls, '
      'errors ${results.hasErrors}; $calls',
    );
  }
  await db.close();
  dir.deleteSync(recursive: true);
}

Future<void> _partial(FhirAntDb db) async {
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
}
