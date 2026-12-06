import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone's access log reaches the site server (HIPAA 164.308(a)(1)(ii)(D),
/// review of information system activity; the HIPAA review of 2026-12-06
/// found it never left the phone). Two real servers over HTTP: the phone's
/// fhirant sends its AuditEvents to the site's audit feed, signed in as
/// itself (sync/audit_forwarder.dart, auth/client_credentials.dart).

/// The definitions the site's feed validates against, as audit_feed_test
/// loads them.
Future<void> _loadDefinitions(FhirAntDb db) async {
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

void main() {
  late FhirAntDb siteDb;
  late FhirAntServer site;
  late String siteBase;
  late String siteAdmin;
  late FhirAntDb phoneDb;
  late FhirAntServer phone;
  late Handler phoneHandler;
  late String phoneAdmin;

  setUp(() async {
    siteDb = FhirAntDb(NativeDatabase.memory());
    await siteDb.initialize();
    await _loadDefinitions(siteDb);
    site = FhirAntServer(
      siteDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    await site.startHttp(0);
    siteBase = 'http://127.0.0.1:${site.port}';
    siteAdmin = await issueTestToken(
      siteDb,
      username: 'site-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );

    phoneDb = FhirAntDb(NativeDatabase.memory());
    await phoneDb.initialize();
    phone = FhirAntServer(
      phoneDb,
      jwtSecret: testJwtSecret,
      auditRetention: Duration.zero,
      breachedPasswords: null,
    );
    phoneHandler = phone.createHandler(phone.createRouter());
    phoneAdmin = await issueTestToken(
      phoneDb,
      username: 'phone-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
  });
  tearDown(() async {
    await site.stop();
    await siteDb.close();
    await phoneDb.close();
  });

  Future<Map<String, dynamic>> onPhone(
    String method,
    String path, {
    Object? body,
  }) async {
    final r = await phoneHandler(
      testRequest(
        method,
        path,
        body: body == null ? null : jsonEncode(body),
        headers: {'content-type': 'application/json'},
        authToken: phoneAdmin,
      ),
    );
    final text = await r.readAsString();
    expect(r.statusCode, inInclusiveRange(200, 299), reason: text);
    return jsonDecode(text) as Map<String, dynamic>;
  }

  /// Three reads on the phone, each one recorded in its access log.
  Future<void> useThePhone() async {
    for (var i = 0; i < 3; i++) {
      await phoneHandler(
        testRequest('GET', '/Patient', authToken: phoneAdmin),
      );
    }
    await phone.auditQueue.drain();
  }

  /// The AuditEvents on the site that the phone wrote.
  Future<List<fhir.AuditEvent>> onSite(String phoneId) async =>
      (await siteDb.getResourcesByType(fhir.R4ResourceType.AuditEvent))
          .whereType<fhir.AuditEvent>()
          .where(
            (e) => e.source.observer.identifier?.value?.valueString == phoneId,
          )
          .toList();

  Future<int> phoneAuditCount() async =>
      (await phoneDb.getResourcesByType(fhir.R4ResourceType.AuditEvent)).length;

  test("the phone's access log reaches the site once the site registers it",
      // The site validates each record, about 8.5 s apiece on this desktop
      // (tool/audit_feed_speed_2026-12-06/result.txt).
      timeout: const Timeout(Duration(minutes: 5)), () async {
    await useThePhone();
    final status = await onPhone(
      'PUT',
      '/admin/audit-forwarding',
      body: {'site': siteBase},
    );
    final phoneId = status['client_id'] as String;
    expect(phoneId, startsWith('urn:uuid:'));
    final waiting = status['waiting'] as int;
    expect(waiting, greaterThanOrEqualTo(3));

    // Not registered on the site yet: nothing goes, the place stays, and
    // the reason is shown.
    final refused = await onPhone('POST', '/admin/audit-forwarding/send');
    expect(refused['sent'], 0);
    expect(refused['error'], contains(phoneId));
    expect(await onSite(phoneId), isEmpty);

    // The site's administrator registers the phone with what its screen
    // shows.
    final registered = await http.put(
      Uri.parse('$siteBase/admin/clients/${Uri.encodeComponent(phoneId)}'),
      headers: {
        'Authorization': 'Bearer $siteAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'name': 'Ward 3 phone',
        'jwks': status['jwks'],
        'system_scopes': status['system_scopes'],
      }),
    );
    expect(registered.statusCode, 201, reason: registered.body);

    // Everything recorded so far, the refused send's own request included.
    await phone.auditQueue.drain();
    final recorded = await phoneAuditCount();
    final sent = await onPhone('POST', '/admin/audit-forwarding/send');
    expect(sent['error'], isNull, reason: '$sent');
    expect(sent['sent'], recorded);
    final kept = await onSite(phoneId);
    expect(kept, hasLength(sent['sent']));
    expect(
      kept.map((e) => e.source.observer.identifier!.system!.valueString),
      everyElement('urn:ietf:rfc:3986'),
    );
    expect((sent['status'] as Map)['waiting'], 0);
    expect((sent['status'] as Map)['last_error'], isNull);

    // Sent once: a second run sends only what was written since.
    await phone.auditQueue.drain();
    final again = await onPhone('POST', '/admin/audit-forwarding/send');
    final more = again['sent'] as int;
    expect(await onSite(phoneId), hasLength(kept.length + more));
    expect(again['sent'], lessThanOrEqualTo(1));
  });

  test('the retention sweep keeps what the site has not received', () async {
    await useThePhone();
    // The site is unreachable: nothing is sent.
    await onPhone(
      'PUT',
      '/admin/audit-forwarding',
      body: {'site': 'http://127.0.0.1:9'},
    );
    await phone.auditQueue.drain();
    final before = await phoneAuditCount();
    expect(before, greaterThanOrEqualTo(3));
    await phone.hourlyCleanup();
    expect(await phoneAuditCount(), before);
  });

  test('with no site set the retention sweep removes as it always did',
      () async {
    await useThePhone();
    expect(await phoneAuditCount(), greaterThanOrEqualTo(3));
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await phone.hourlyCleanup();
    expect(await phoneAuditCount(), 0);
  });

  test('every record the phone writes names the phone as its observer',
      () async {
    await useThePhone();
    final status = await onPhone('GET', '/admin/audit-forwarding');
    final events =
        (await phoneDb.getResourcesByType(fhir.R4ResourceType.AuditEvent))
            .whereType<fhir.AuditEvent>();
    expect(events, isNotEmpty);
    for (final e in events) {
      expect(
        e.source.observer.identifier?.value?.valueString,
        status['client_id'],
      );
    }
  });
}
