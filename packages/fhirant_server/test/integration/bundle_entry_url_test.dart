import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// REVIEW-2026-09-17 Q7. A Bundle entry URL was split on `/` and its first
/// two segments taken, so `GET Patient/p1/_history` in a batch answered the
/// Patient, and so did `Patient/p1/$everything`. This server processes
/// `[type]` and `[type]/[id]`, either with a query, and
/// `GET [type]/[id]/_history` inside a Bundle. The history entry follows
/// R4B http.html §3.1.0.11 (local copy of hl7.org/fhir/R4B/http.html, read
/// 2026-12-09, verbatim): "In the case of a batch each entry is treated as
/// if an individual interaction or operation". Any other shape is refused
/// as unsupported, entry by entry.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String token;
  late Directory exportDir;

  setUp(() async {
    exportDir = await Directory.systemTemp.createTemp('entry-url');
    final server = await createTestServer(exportDir: exportDir.path);
    db = server.db;
    handler = server.handler;
    token = await issueTestToken(
      db,
      username: 'admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    await db.saveResource(fhir.Patient(id: 'p1'.toFhirString));
  });

  tearDown(() async {
    await db.close();
    await exportDir.delete(recursive: true);
  });

  Future<List<Map<String, dynamic>>> batch(List<String> urls) async {
    final r = await handler(
      testRequest(
        'POST',
        '/',
        authToken: token,
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': 'batch',
          'entry': [
            for (final url in urls)
              {
                'request': {'method': 'GET', 'url': url},
              },
          ],
        }),
      ),
    );
    final text = await r.readAsString();
    expect(r.statusCode, 200, reason: text);
    return ((jsonDecode(text) as Map<String, dynamic>)['entry'] as List)
        .cast<Map<String, dynamic>>();
  }

  test('a URL that is not [type] or [type]/[id] is refused, not truncated',
      () async {
    final entries = await batch([
      r'Patient/p1/$everything',
      r'Patient/$validate',
      'Patient/_history',
      'Patient/p1/Observation',
      'Patient/p1',
    ]);
    for (final entry in entries.take(4)) {
      expect(
        (entry['response'] as Map)['status'],
        '400',
        reason: jsonEncode(entry),
      );
      expect(entry, isNot(contains('resource')));
      expect(
        jsonEncode((entry['response'] as Map)['outcome']),
        contains('not an interaction this server processes inside a Bundle'),
      );
    }
    final read = entries.last;
    expect((read['response'] as Map)['status'], '200');
    expect((read['resource'] as Map)['id'], 'p1');
  });

  test("a resource's history is answered as GET [type]/[id]/_history is",
      () async {
    await db.saveResource(
      fhir.Patient(id: 'p1'.toFhirString, active: true.toFhirBoolean),
    );
    final entries = await batch([
      'Patient/p1/_history',
      'Patient/none/_history',
      'Patient/p1/_history?_count=1',
    ]);
    final rest = await handler(
      testRequest('GET', '/Patient/p1/_history', authToken: token),
    );
    final restBundle =
        jsonDecode(await rest.readAsString()) as Map<String, dynamic>;

    final history = entries[0];
    expect((history['response'] as Map)['status'], '200');
    final bundle = history['resource'] as Map<String, dynamic>;
    expect(bundle['type'], 'history');
    expect(bundle['total'], 2);
    List<Object?> versions(Map<String, dynamic> b) => [
          for (final e in (b['entry'] as List).cast<Map<String, dynamic>>())
            ((e['resource'] as Map)['meta'] as Map)['versionId'],
        ];
    expect(versions(bundle), versions(restBundle));

    expect((entries[1]['response'] as Map)['status'], '404');

    final paged = entries[2]['resource'] as Map<String, dynamic>;
    expect(paged['entry'], hasLength(1));
    expect(
      [for (final l in paged['link'] as List) (l as Map)['relation']],
      contains('next'),
    );
  });

  test("a patient's token reads no other patient's history in a batch",
      () async {
    await db.saveResource(fhir.Patient(id: 'p2'.toFhirString));
    token = await issueTestToken(
      db,
      username: 'patient-p2',
      role: 'patient',
      scopes: ['patient/*.rs'],
      patientId: 'p2',
    );
    final entries = await batch(['Patient/p1/_history', 'Patient/p2/_history']);
    expect((entries[0]['response'] as Map)['status'], '404');
    expect(entries[0], isNot(contains('resource')));
    expect((entries[1]['response'] as Map)['status'], '200');
  });
}
