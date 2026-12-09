import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone's access log reaches the main server (HIPAA 164.308(a)(1)(ii)(D),
/// review of information system activity; the HIPAA review of 2026-12-06 found
/// it never left the phone). Two real servers over HTTPS, the main server's
/// certificate its own as a phone's is, pinned by its fingerprint: the phone's
/// fhirant sends its AuditEvents to the main server's audit feed, signed in as
/// itself (sync/audit_forwarder.dart, auth/client_credentials.dart).

/// The definitions the main server's feed validates against, as audit_feed_test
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
  late FhirAntDb mainServerDb;
  late FhirAntServer mainServer;
  late String mainServerBase;
  late String mainServerCertificate;
  late http.Client toMainServer;
  late String mainServerAdmin;
  late FhirAntDb phoneDb;
  late FhirAntServer phone;
  late Handler phoneHandler;
  late String phoneAdmin;

  setUp(() async {
    mainServerDb = FhirAntDb(NativeDatabase.memory());
    await mainServerDb.initialize();
    await _loadDefinitions(mainServerDb);
    mainServer = FhirAntServer(
      mainServerDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    // A certificate of its own, as a phone's server has
    // (fhirant server_service.dart), for `localhost`: reached at
    // 127.0.0.1 it does not match by name, so only the pin admits it.
    final tls = generateTlsIdentity();
    mainServerCertificate = sha256
        .convert(certificateDer(tls.certificatePem))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
    await mainServer.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    mainServerBase = 'https://127.0.0.1:${mainServer.port}';
    // The main server's own address, the audience its token endpoint takes.
    mainServer.baseUrl = mainServerBase;
    toMainServer = AuditForwarder.pinnedClient(mainServerCertificate);
    mainServerAdmin = await issueTestToken(
      mainServerDb,
      username: 'main-server-admin',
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
    toMainServer.close();
    await mainServer.stop();
    await mainServerDb.close();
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

  /// The AuditEvents on the main server that the phone wrote.
  Future<List<fhir.AuditEvent>> onMainServer(String phoneId) async =>
      (await mainServerDb.getResourcesByType(fhir.R4ResourceType.AuditEvent))
          .whereType<fhir.AuditEvent>()
          .where(
            (e) => e.source.observer.identifier?.value?.valueString == phoneId,
          )
          .toList();

  Future<int> phoneAuditCount() async =>
      (await phoneDb.getResourcesByType(fhir.R4ResourceType.AuditEvent)).length;

  test(
      "the phone's access log reaches the main server once the main server "
      'registers it',
      // The main server validates each record, about 8.5 s apiece on this
      // desktop (tool/audit_feed_speed_2026-12-06/result.txt).
      timeout: const Timeout(Duration(minutes: 5)), () async {
    await useThePhone();
    final status = await onPhone(
      'PUT',
      '/admin/audit-forwarding',
      body: {
        'receiver': mainServerBase,
        'receiver_certificate': mainServerCertificate,
      },
    );
    final phoneId = status['client_id'] as String;
    expect(phoneId, startsWith('urn:uuid:'));
    final waiting = status['waiting'] as int;
    expect(waiting, isPositive);

    // Not registered on the main server yet: nothing goes, the place stays, and
    // the reason is shown.
    final refused = await onPhone('POST', '/admin/audit-forwarding/send');
    expect(refused['sent'], 0);
    expect(refused['error'], contains(phoneId));
    expect(await onMainServer(phoneId), isEmpty);

    // The main server's administrator registers the phone with what its screen
    // shows.
    final registered = await toMainServer.put(
      Uri.parse(
        '$mainServerBase/admin/clients/${Uri.encodeComponent(phoneId)}',
      ),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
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
    final kept = await onMainServer(phoneId);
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
    expect(await onMainServer(phoneId), hasLength(kept.length + more));
    expect(again['sent'], lessThanOrEqualTo(1));
  });

  test('a main server whose certificate is not the pinned one is sent nothing',
      () async {
    await useThePhone();
    await onPhone(
      'PUT',
      '/admin/audit-forwarding',
      body: {'receiver': mainServerBase, 'receiver_certificate': 'ab' * 32},
    );
    final waiting =
        (await onPhone('GET', '/admin/audit-forwarding'))['waiting'] as int;
    final r = await onPhone('POST', '/admin/audit-forwarding/send');
    expect(r['sent'], 0);
    expect(r['error'], contains('could not reach the receiving server'));
    expect((r['status'] as Map)['waiting'], greaterThanOrEqualTo(waiting));
  });

  test('a main server address that is not https is refused', () async {
    final r = await phoneHandler(
      testRequest(
        'PUT',
        '/admin/audit-forwarding',
        body: jsonEncode({'receiver': 'http://127.0.0.1:${mainServer.port}'}),
        headers: {'content-type': 'application/json'},
        authToken: phoneAdmin,
      ),
    );
    expect(r.statusCode, 400);
    expect(await phoneDb.auditForwarding(), isNull);
  });

  test('the retention sweep keeps what the main server has not received',
      () async {
    await useThePhone();
    // The main server is unreachable: nothing is sent.
    await onPhone(
      'PUT',
      '/admin/audit-forwarding',
      body: {'receiver': 'https://127.0.0.1:9'},
    );
    await phone.auditQueue.drain();
    final before = await phoneAuditCount();
    expect(before, greaterThanOrEqualTo(3));
    await phone.hourlyCleanup();
    expect(await phoneAuditCount(), before);
  });

  test(
      'with no receiving server set the retention sweep removes as it always '
      'did', () async {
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
