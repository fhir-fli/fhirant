import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/audit_feed.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone's access log reaches the cloud server through the server on the
/// ground (HIPAA review 2026-12-08: the phones' logs stopped at the ground
/// server). The ground server is an Audit Record Forwarder: IHE ITI
/// Supplement "Add RESTful ATNA (Query and Feed)" Rev. 3.6 (PDF read
/// 2026-12-08), 3.20.4.2.4: it "shall: apply filtering rules ... forward
/// all AuditEvent Resources that match filters to their configured
/// destinations". Three real servers: the phone (in process), the ground
/// server and the cloud server over HTTPS with pinned certificates.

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

/// A server on HTTPS with a certificate of its own, as a phone's is.
class _Https {
  _Https(this.db, this.server, this.base, this.certificate, this.admin);

  final FhirAntDb db;
  final FhirAntServer server;
  final String base;
  final String certificate;
  final String admin;

  static Future<_Https> start(String name) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await _loadDefinitions(db);
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    final tls = generateTlsIdentity();
    final certificate = sha256
        .convert(certificateDer(tls.certificatePem))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
    await server.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    final base = 'https://127.0.0.1:${server.port}';
    server.baseUrl = base;
    final admin = await issueTestToken(
      db,
      username: '$name-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    return _Https(db, server, base, certificate, admin);
  }

  Future<Map<String, dynamic>> call(
    String method,
    String path, {
    Object? body,
    int? expect,
  }) async {
    final client = AuditForwarder.pinnedClient(certificate);
    try {
      final request = http.Request(method, Uri.parse('$base$path'))
        ..headers.addAll({
          'Authorization': 'Bearer $admin',
          'Content-Type': 'application/json',
        });
      if (body != null) request.body = jsonEncode(body);
      final r = await http.Response.fromStream(await client.send(request));
      if (expect != null && r.statusCode != expect) {
        fail('$method $path answered ${r.statusCode}: ${r.body}');
      }
      return r.body.isEmpty
          ? const {}
          : jsonDecode(r.body) as Map<String, dynamic>;
    } finally {
      client.close();
    }
  }

  /// The AuditEvents held here that name [device] as their observer.
  Future<List<fhir.AuditEvent>> naming(String device) async =>
      (await db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
          .whereType<fhir.AuditEvent>()
          .where(
            (e) => e.source.observer.identifier?.value?.valueString == device,
          )
          .toList();

  Future<void> stop() async {
    await server.stop();
    await db.close();
  }
}

void main() {
  late _Https ground;
  late _Https cloud;
  late FhirAntDb phoneDb;
  late FhirAntServer phone;
  late Handler phoneHandler;
  late String phoneAdmin;

  setUp(() async {
    ground = await _Https.start('ground');
    cloud = await _Https.start('cloud');
    phoneDb = FhirAntDb(NativeDatabase.memory());
    await phoneDb.initialize();
    phone = FhirAntServer(
      phoneDb,
      jwtSecret: testJwtSecret,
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
    await ground.stop();
    await cloud.stop();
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

  /// The phone's log on the ground server: the phone used, registered at
  /// the ground server as a device, and its log sent. Returns the phone's
  /// device id.
  Future<String> phoneLogOnTheGround() async {
    for (var i = 0; i < 2; i++) {
      await phoneHandler(testRequest('GET', '/Patient', authToken: phoneAdmin));
    }
    await phone.auditQueue.drain();
    final status = await onPhone(
      'PUT',
      '/admin/audit-forwarding',
      body: {
        'receiver': ground.base,
        'receiver_certificate': ground.certificate,
      },
    );
    final phoneId = status['client_id'] as String;
    await ground.call(
      'PUT',
      '/admin/clients/${Uri.encodeComponent(phoneId)}',
      body: {
        'name': 'Ward 3 phone',
        'jwks': status['jwks'],
        'system_scopes': status['system_scopes'],
        'device': true,
      },
      expect: 201,
    );
    final sent = await onPhone('POST', '/admin/audit-forwarding/send');
    expect(sent['error'], isNull, reason: '$sent');
    expect(await ground.naming(phoneId), hasLength(sent['sent']));
    return phoneId;
  }

  /// The ground server set to send to the cloud, and registered there as
  /// [forwarder] or not. Returns the ground server's status.
  Future<Map<String, dynamic>> groundToCloud({required bool forwarder}) async {
    final status = await ground.call(
      'PUT',
      '/admin/audit-forwarding',
      body: {
        'receiver': cloud.base,
        'receiver_certificate': cloud.certificate,
      },
      expect: 200,
    );
    await cloud.call(
      'PUT',
      '/admin/clients/${Uri.encodeComponent(status['client_id'] as String)}',
      body: {
        'name': 'Ground server',
        'jwks': status['jwks'],
        'system_scopes': status['system_scopes'],
        if (forwarder) 'audit_forwarder': true,
      },
      expect: 201,
    );
    return status;
  }

  test(
      "the phones' access logs reach the cloud server through the ground "
      'server, as the ground server holds them',
      timeout: const Timeout(Duration(minutes: 10)), () async {
    final phoneId = await phoneLogOnTheGround();
    final status = await groundToCloud(forwarder: true);
    // The ground server, with a phone registered, says it passes them on,
    // in what its administrator copies for the cloud server.
    expect(status['audit_forwarder'], isTrue);
    final groundId = status['client_id'] as String;

    // Every record of the requests so far written, so what waits after
    // the send is only that send's own.
    await ground.server.auditQueue.drain();
    final sent = await ground.call(
      'POST',
      '/admin/audit-forwarding/send',
      expect: 200,
    );
    expect(sent['error'], isNull, reason: '$sent');
    // At most the record of this send's own request, written as it ends.
    expect((sent['status'] as Map)['waiting'], lessThanOrEqualTo(1));

    final onGround = await ground.naming(phoneId);
    final onCloud = await cloud.naming(phoneId);
    expect(onCloud, hasLength(onGround.length));
    // Each as the ground server holds it, but for the id and meta the
    // cloud server gives a create.
    Map<String, dynamic> content(fhir.AuditEvent e) => e.toJson()
      ..remove('id')
      ..remove('meta');
    final want = [for (final e in onGround) jsonEncode(content(e))]..sort();
    final got = [for (final e in onCloud) jsonEncode(content(e))]..sort();
    expect(got, want);
    // And the ground server's own log goes too.
    expect(await cloud.naming(groundId), isNotEmpty);

    // For HL7's validator (tool/audit_events_hl7_2026-12-16/run.sh): every
    // AuditEvent the cloud server now holds, one file each.
    final dump = Platform.environment['FHIRANT_AUDIT_DUMP'];
    if (dump != null) {
      final all = await cloud.db.getResourcesByType(
        fhir.R4ResourceType.AuditEvent,
      );
      for (final e in all) {
        File('$dump/AuditEvent-${e.id}.json')
            .writeAsStringSync(jsonEncode(e.toJson()));
      }
    }
  });

  test(
      'a cloud server that did not register the ground server as passing '
      "logs on refuses the phones' records, and the ground server stops "
      'there, nothing passed over',
      timeout: const Timeout(Duration(minutes: 10)), () async {
    final phoneId = await phoneLogOnTheGround();
    await groundToCloud(forwarder: false);
    // Every record of the requests so far written, so what waits after
    // the send is only that send's own.
    await ground.server.auditQueue.drain();
    final sent = await ground.call(
      'POST',
      '/admin/audit-forwarding/send',
      expect: 200,
    );
    expect(sent['error'], contains('did not accept'));
    // The cloud server's reason travels, naming what to fix.
    expect(sent['error'], contains('audit_forwarder'));
    expect((sent['status'] as Map)['waiting'], greaterThan(0));
    expect(await cloud.naming(phoneId), isEmpty);
  });

  test(
      'a phone removed from the ground server: its records still waiting '
      'go on to the cloud server',
      timeout: const Timeout(Duration(minutes: 10)), () async {
    final phoneId = await phoneLogOnTheGround();
    await ground.call(
      'DELETE',
      '/admin/clients/${Uri.encodeComponent(phoneId)}',
      expect: 204,
    );
    await groundToCloud(forwarder: true);
    // Every record of the requests so far written, so what waits after
    // the send is only that send's own.
    await ground.server.auditQueue.drain();
    final sent = await ground.call(
      'POST',
      '/admin/audit-forwarding/send',
      expect: 200,
    );
    expect(sent['error'], isNull, reason: '$sent');
    expect(
      await cloud.naming(phoneId),
      hasLength((await ground.naming(phoneId)).length),
    );
  });

  test(
      'the ground server, signed in at the cloud server, may not add to the '
      "cloud server's own log, in any case of its id",
      timeout: const Timeout(Duration(minutes: 5)), () async {
    await groundToCloud(forwarder: true);
    final cloudId = (await DeviceIdentity.load(cloud.db)).clientId;
    final client = AuditForwarder.pinnedClient(cloud.certificate);
    addTearDown(client.close);
    final token = await deviceSignIn(
      client,
      Uri.parse('${cloud.base}/'),
      await DeviceIdentity.load(ground.db),
      scopes: const [auditForwardScope],
    );
    Future<http.Response> add(String device) => client.post(
          Uri.parse('${cloud.base}/AuditEvent'),
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/fhir+json',
          },
          body: jsonEncode({
            'resourceType': 'AuditEvent',
            'type': {
              'system':
                  'http://terminology.hl7.org/CodeSystem/audit-event-type',
              'code': 'rest',
            },
            'recorded': '2026-12-09T00:00:00Z',
            'agent': [
              {'requestor': true},
            ],
            'source': {
              'observer': {
                'identifier': {'system': deviceIdSystem, 'value': device},
              },
            },
          }),
        );
    for (final named in [cloudId, cloudId.toUpperCase()]) {
      final r = await add(named);
      expect(r.statusCode, 403, reason: '$named: ${r.body}');
    }
    final other = await add('urn:uuid:55555555-5555-4555-8555-555555555555');
    expect(other.statusCode, 201, reason: other.body);
  });

  group('what an app that passes logs on may send', () {
    const ground = 'urn:uuid:11111111-1111-4111-8111-111111111111';
    const phone = 'urn:uuid:22222222-2222-4222-8222-222222222222';
    const cloud = 'urn:uuid:33333333-3333-4333-8333-333333333333';
    fhir.AuditEvent naming(String? device) => fhir.AuditEvent.fromJson({
          'resourceType': 'AuditEvent',
          'type': {
            'system': 'http://terminology.hl7.org/CodeSystem/audit-event-type',
            'code': 'rest',
          },
          'recorded': '2026-12-09T00:00:00Z',
          'agent': [
            {'requestor': true},
          ],
          'source': {
            'observer': device == null
                ? {'display': 'somewhere'}
                : {
                    'identifier': {
                      'system': deviceIdSystem,
                      'value': device,
                    },
                  },
          },
        });
    Principal app({String? forwardsAuditTo}) => Principal(
          userId: -1,
          username: ground,
          role: 'app',
          scopes: const ['system/AuditEvent.c'],
          clientId: ground,
          forwardsAuditTo: forwardsAuditTo,
        );

    test('a forwarder: its own and any other device, not the receiver', () {
      final forwarder = app(forwardsAuditTo: cloud);
      expect(auditFeedRefusal(forwarder, naming(ground)), isNull);
      expect(auditFeedRefusal(forwarder, naming(phone)), isNull);
      expect(auditFeedRefusal(forwarder, naming(cloud)), contains(cloud));
      expect(auditFeedRefusal(forwarder, naming(null)), isNotNull);
    });

    test('any other app: only its own', () {
      final plain = app();
      expect(auditFeedRefusal(plain, naming(ground)), isNull);
      expect(auditFeedRefusal(plain, naming(phone)), isNotNull);
    });
  });

  test(
      'a phone, with no phones registered at it, passes over another '
      "device's record and sends its own",
      timeout: const Timeout(Duration(minutes: 5)), () async {
    const other = 'urn:uuid:44444444-4444-4444-8444-444444444444';
    await phoneDb.saveResource(
      fhir.AuditEvent.fromJson({
        'resourceType': 'AuditEvent',
        'id': 'restored',
        'type': {
          'system': 'http://terminology.hl7.org/CodeSystem/audit-event-type',
          'code': 'rest',
        },
        'recorded': '2026-12-01T00:00:00Z',
        'agent': [
          {'requestor': true},
        ],
        'source': {
          'observer': {
            'identifier': {'system': deviceIdSystem, 'value': other},
          },
        },
      }),
    );
    final phoneId = await phoneLogOnTheGround();
    expect(await ground.naming(other), isEmpty);
    expect(await ground.naming(phoneId), isNotEmpty);
  });
}
