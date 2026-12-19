import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// The values that lost to a later save, for an administrator to review
/// (Grey 2026-12-18; as ODK Central flags a parallel update for a project
/// manager to review and mark resolved).
///
/// `GET /admin/sync-clashes` (`?reviewed=true` for those reviewed) and
/// `POST /admin/sync-clashes/<clashId>/reviewed`.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String admin;
  late String clinician;
  late List<int> ids;

  setUp(() async {
    final s = await createTestServer();
    db = s.db;
    handler = s.handler;
    admin = await issueTestToken(
      db,
      username: 'ground-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    clinician = await issueTestToken(db, username: 'nurse');
    ids = await db.addSyncClashes(
      [
        (
          key: 'Patient/p1',
          field: 'birthDate',
          keptFromBelow: false,
          below: '"1991-01-01"',
          above: '"1992-02-02"',
          belowAt: 1797639865785,
          aboveAt: 1797639865792,
          belowBy: 'Amina Okello',
          aboveBy: 'Okot Ojok',
          settledAt: null,
          sentBy: 'Ward 3 phone',
        ),
        (
          key: 'Condition/c1',
          field: '(deleted)',
          keptFromBelow: true,
          below: '"edited"',
          above: '"deleted"',
          belowAt: null,
          aboveAt: null,
          belowBy: null,
          aboveBy: null,
          settledAt: 'https://cloud.example',
          sentBy: null,
        ),
      ],
      at: DateTime.utc(2026, 12, 18, 10),
    );
  });

  tearDown(() => db.close());

  Future<(int, Map<String, dynamic>)> call(
    String method,
    String path,
    String token,
  ) async {
    final r = await handler(
      testRequest(method, path, authToken: token, body: '{}'),
    );
    final body = await r.readAsString();
    return (
      r.statusCode,
      body.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(body) as Map<String, dynamic>,
    );
  }

  test('an administrator sees each clash with both values, who and when',
      () async {
    final (status, body) = await call('GET', '/admin/sync-clashes', admin);
    expect(status, 200);
    expect(body['count'], 2);
    final list = (body['clashes'] as List).cast<Map<String, dynamic>>();
    final p = list.singleWhere((c) => c['key'] == 'Patient/p1');
    expect(p['id'], ids.first);
    expect(p['field'], 'birthDate');
    expect(p['kept'], 'above');
    expect(p['keptValue'], '1992-02-02');
    expect(p['lostValue'], '1991-01-01');
    expect(p['keptBy'], 'Okot Ojok');
    expect(p['lostBy'], 'Amina Okello');
    expect(p['keptAt'], '2026-12-19T00:24:25.792Z');
    expect(p['lostAt'], '2026-12-19T00:24:25.785Z');
    expect(p['settledAt'], 'here');
    expect(p['sentBy'], 'Ward 3 phone');
    expect(p['recorded'], '2026-12-18T10:00:00.000Z');
    final c = list.singleWhere((c) => c['key'] == 'Condition/c1');
    expect(c['kept'], 'below');
    expect((c['keptValue'], c['lostValue']), ('edited', 'deleted'));
    expect(c['settledAt'], 'https://cloud.example');
    expect(c.containsKey('keptBy'), isFalse);
    expect(c.containsKey('keptAt'), isFalse);
  });

  test('marking one reviewed records who and when, once', () async {
    var (status, body) =
        await call('POST', '/admin/sync-clashes/${ids.first}/reviewed', admin);
    expect(status, 200);
    expect(body['reviewedBy'], 'ground-admin');
    (status, _) =
        await call('POST', '/admin/sync-clashes/${ids.first}/reviewed', admin);
    expect(status, 409);
    (status, _) =
        await call('POST', '/admin/sync-clashes/9999/reviewed', admin);
    expect(status, 404);
    (status, _) = await call('POST', '/admin/sync-clashes/x/reviewed', admin);
    expect(status, 404);
    (status, body) = await call('GET', '/admin/sync-clashes', admin);
    expect(body['count'], 1);
    (status, body) =
        await call('GET', '/admin/sync-clashes?reviewed=true', admin);
    final done = (body['clashes'] as List).single as Map<String, dynamic>;
    expect(done['key'], 'Patient/p1');
    expect(done['reviewedBy'], 'ground-admin');
    expect(done['reviewedAt'], isA<String>());
  });

  test(
      'reading the list is in the audit trail as a read of each record '
      'listed; marking one reviewed names its record', () async {
    // ISO 27789: the record of an access identifies the subject of care.
    // The list shows values from each listed record, so each is recorded
    // as read, as a Bundle's entries are (audit_middleware.dart).
    Future<List<String>> entities(bool Function(fhir.AuditEvent) which) async {
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      var out = <String>[];
      while (DateTime.now().isBefore(deadline)) {
        out = [
          for (final e
              in (await db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
                  .whereType<fhir.AuditEvent>()
                  .where(which))
            for (final en in e.entity ?? const <fhir.AuditEventEntity>[])
              if (en.what?.reference?.valueString case final String r) r,
        ];
        if (out.isNotEmpty) break;
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      return out;
    }

    bool isRead(fhir.AuditEvent e) =>
        e.subtype?.any((c) => c.code?.valueString == 'read') ?? false;
    await call('GET', '/admin/sync-clashes', admin);
    expect(
      (await entities(isRead)).toSet(),
      containsAll(<String>['Patient/p1', 'Condition/c1']),
    );
    await call('POST', '/admin/sync-clashes/${ids.first}/reviewed', admin);
    expect(
      await entities((e) => e.action?.valueString == 'U'),
      contains('Patient/p1'),
    );
  });

  test('anyone but an administrator is refused', () async {
    expect((await call('GET', '/admin/sync-clashes', clinician)).$1, 403);
    expect(
      (await call(
        'POST',
        '/admin/sync-clashes/${ids.first}/reviewed',
        clinician,
      ))
          .$1,
      403,
    );
    expect((await db.syncClashes()).length, 2);
  });
}
