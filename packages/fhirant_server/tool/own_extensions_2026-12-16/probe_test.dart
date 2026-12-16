// Does `$validate` refuse a Subscription carrying fhirant's own extensions?
// Run from the package: dart test tool/own_extensions_2026-12-16/probe_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/validate_handler.dart';
import 'package:fhirant_server/src/services/subscription_service.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  test('probe', timeout: const Timeout(Duration(minutes: 5)), () async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    const dir = 'assets/fhir_spec';
    Stream<String> lines(String f) => Stream.fromIterable(
          File('$dir/$f').readAsLinesSync().where((l) => l.trim().isNotEmpty),
        );
    await loadSpecLines(db, lines('profiles-types.ndjson'), 'types');
    await loadSpecLines(db, lines('profiles-resources.ndjson'), 'resources');
    await loadSpecLines(db, lines('valuesets.ndjson'), 'valuesets');
    final out = File(Platform.environment['PROBE_OUT']!);
    for (final (name, ext) in [
      ('none', <Object>[]),
      (
        'failures',
        [
          {
            'url': SubscriptionService.failureCountExtensionUrl,
            'valueInteger': 2,
          },
        ]
      ),
      (
        'compartment',
        [
          {
            'url': SubscriptionService.compartmentExtensionUrl,
            'valueReference': {'reference': 'Patient/p1'},
          },
        ]
      ),
    ]) {
      final body = {
        'resourceType': 'Subscription',
        'status': 'active',
        'reason': 'probe',
        'criteria': 'Observation?code=1234-5',
        'channel': {'type': 'rest-hook', 'endpoint': 'https://example.org/h'},
        if (ext.isNotEmpty) 'extension': ext,
      };
      final r = await validateHandler(
        Request(
          'POST',
          Uri.parse(r'http://localhost/Subscription/$validate'),
          body: jsonEncode(body),
          headers: {'content-type': 'application/fhir+json'},
        ),
        db,
        'Subscription',
      );
      final o = jsonDecode(await r.readAsString()) as Map<String, dynamic>;
      final issues = [
        for (final i
            in (o['issue'] as List? ?? const []).cast<Map<String, dynamic>>())
          '${i['severity']}: ${i['diagnostics']}',
      ];
      out.writeAsStringSync(
        '$name ${r.statusCode}\n  ${issues.join('\n  ')}\n',
        mode: FileMode.append,
        flush: true,
      );
    }
    await db.close();
  });
}
