import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Type and system history pages are found from where the page before
/// ended, carried in the `next` link as `_cursor`, not counted from the
/// start with `_offset`: on the 1,868,395 versions of a synced MIMIC-IV
/// store a page at depth 1.87 million took 395 ms by offset and 1 ms by
/// position (measured 2026-11-20,
/// tool/sync_cost_2026-11-20/results_history_keyset.txt). R4B http.html
/// §3.1.0.14 (hl7.org/fhir/R4B/http.html, read 2026-11-20): "A server MAY
/// add additional state tracking parameters to the links"; "The client
/// must use the server supplied links in order to traverse the pages."
void main() {
  late FhirAntDb db;
  late Handler handler;

  setUp(() async {
    final server = await createTestServer(devMode: true);
    db = server.db;
    handler = server.handler;
    // One call, so most share a millisecond; and an update.
    await db.saveResources([
      for (var i = 0; i < 7; i++) fhir.Patient(id: 'p$i'.toFhirId),
      for (var i = 0; i < 3; i++) fhir.Organization(id: 'o$i'.toFhirId),
    ]);
    await db.saveResource(
      fhir.Patient(id: 'p2'.toFhirId, active: true.toFhirBoolean),
    );
  });

  tearDown(() => db.close());

  Future<Map<String, dynamic>> get(String url, {int status = 200}) async {
    final r = await handler(
      testRequest('GET', url, headers: {'accept': 'application/fhir+json'}),
    );
    final body = await r.readAsString();
    expect(r.statusCode, status, reason: body);
    return jsonDecode(body) as Map<String, dynamic>;
  }

  String? link(Map<String, dynamic> bundle, String relation) {
    for (final l in (bundle['link'] as List? ?? const [])) {
      if ((l as Map)['relation'] == relation) return l['url'] as String;
    }
    return null;
  }

  String key(Object? entry) {
    final e = entry! as Map;
    final r = e['resource'] as Map;
    return '${r['resourceType']}/${r['id']}/'
        '${(r['meta'] as Map)['versionId']}';
  }

  for (final (level, expected) in [
    ('/_history', 11),
    ('/Patient/_history', 8),
  ]) {
    test(
        '$level: following next links returns every version once, in the '
        'order one unpaged request gives', () async {
      final whole = await get(level);
      final all = (whole['entry'] as List).map(key).toList();
      expect(all, hasLength(expected));

      final paged = <String>[];
      var url = '$level?_count=3';
      var pages = 0;
      for (;;) {
        final page = await get(url);
        pages++;
        paged.addAll((page['entry'] as List? ?? const []).map(key));
        if (pages == 1) {
          expect(page['total'], expected);
        } else {
          // Counting every version again for each page is what a position
          // saves; the total is given once (http.html §3.1.0.14: "A server
          // MAY inform the client of the total").
          expect(page['total'], isNull);
        }
        final next = link(page, 'next');
        if (next == null) break;
        expect(Uri.parse(next).queryParameters, contains('_cursor'));
        expect(Uri.parse(next).queryParameters, isNot(contains('_offset')));
        final u = Uri.parse(next);
        url = '${u.path}?${u.query}';
      }
      expect(paged, all);
      expect(pages, (expected / 3).ceil());
    });
  }

  test('a cursor the server could not have given is refused', () async {
    for (final bad in [
      'x',
      '1|2|Patient',
      // Without the save time in microseconds.
      '1|1|Patient|p1',
      'nan|1|1|Patient|p1',
      '1|nan|1|Patient|p1',
      // A millisecond past the last one a date holds.
      '8640000000000001|1|1|Patient|p1',
      '99999999999999999999|1|1|Patient|p1',
      '1|99999999999999999999|1|Patient|p1',
      // Numbers the server never writes this way.
      '-1|1|1|Patient|p1',
      '+1|1|1|Patient|p1',
      ' 1|1|1|Patient|p1',
      '0x10|1|1|Patient|p1',
      '1|-1|1|Patient|p1',
      '1|0x10|1|Patient|p1',
      '1|1|1|NotAType|p1',
      '1|1|1|Patient|bad id',
      '1|1|bad version|Patient|p1',
    ]) {
      final out = await get(
        '/_history?_cursor=${Uri.encodeQueryComponent(bad)}',
        status: 400,
      );
      expect(out['resourceType'], 'OperationOutcome', reason: bad);
    }
  });

  // R4B http.html §3.1.0.12 (read 2026-12-28): history is "sorted with
  // oldest versions last". Twelve versions of one record saved in one
  // millisecond listed 9 above 10: the version id is text.
  test('versions of one record saved in one millisecond page newest first',
      () async {
    // The next stamps fall a microsecond apart just after a millisecond
    // starts, so these saves share it.
    await db.customStatement(
      'UPDATE store_clock SET last_stamp = '
      '${DateTime.utc(2099).microsecondsSinceEpoch}',
    );
    for (var n = 1; n <= 12; n++) {
      await db.saveResource(
        fhir.Patient(
          id: 'same'.toFhirId,
          name: [fhir.HumanName(family: 'Version $n'.toFhirString)],
        ),
      );
    }
    final paged = <String>[];
    String? secondSavedAt;
    var url = '/Patient/_history?_count=5';
    for (;;) {
      final page = await get(url);
      for (final e in page['entry'] as List? ?? const []) {
        if (key(e) == 'Patient/same/2') {
          final meta = ((e as Map)['resource'] as Map)['meta'] as Map;
          secondSavedAt = meta['lastUpdated'] as String;
        }
      }
      paged.addAll(
        (page['entry'] as List? ?? const [])
            .map(key)
            .where((k) => k.startsWith('Patient/same/')),
      );
      final next = link(page, 'next');
      if (next == null) break;
      final u = Uri.parse(next);
      url = '${u.path}?${u.query}';
    }
    expect(paged, [for (var n = 12; n >= 1; n--) 'Patient/same/$n']);

    final at = await get(
      '/Patient/_history?_at=${Uri.encodeQueryComponent('2100-01-01T00:00:00Z')}',
    );
    expect(
      (at['entry'] as List)
          .map(key)
          .where((k) => k.startsWith('Patient/same/')),
      ['Patient/same/12'],
    );

    // At version 2's own save time, version 3, saved a microsecond later
    // in the same millisecond, does not exist yet.
    final then = await get(
      '/Patient/_history?_at=${Uri.encodeQueryComponent(secondSavedAt!)}',
    );
    expect(
      (then['entry'] as List)
          .map(key)
          .where((k) => k.startsWith('Patient/same/')),
      ['Patient/same/2'],
    );
  });

  test('a cursor with _offset or _at is refused', () async {
    final first = await get('/_history?_count=2');
    final cursor = Uri.parse(link(first, 'next')!).queryParameters['_cursor']!;
    final c = Uri.encodeQueryComponent(cursor);
    await get('/_history?_cursor=$c&_offset=2', status: 400);
    await get('/_history?_cursor=$c&_at=2026-01-01T00:00:00Z', status: 400);
    await get('/_history?_cursor=$c&_cursor=$c', status: 400);
  });
}
