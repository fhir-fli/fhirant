@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show TlsIdentity, certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The ground server's records reach the cloud server with nobody starting
/// a sync (hipaa-program 02-risk-analysis.md, risk R3;
/// sync/records_upload.dart): both servers over HTTPS with their own
/// certificates, the ground server registered at the cloud server as a
/// device, uploading on its own timer.
void main() {
  late FhirAntDb cloudDb;
  late FhirAntServer cloud;
  late TlsIdentity cloudTls;
  late String cloudBase;
  late String cloudCertificate;
  late int cloudPort;
  late String cloudAdmin;
  late FhirAntDb groundDb;
  late FhirAntServer ground;

  String fingerprint(TlsIdentity tls) => sha256
      .convert(certificateDer(tls.certificatePem))
      .bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join(':');

  Future<void> startCloud([int port = 0]) async {
    cloud = FhirAntServer(
      cloudDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    await cloud.startHttps(
      port,
      cloudTls.privateKeyPem,
      cloudTls.certificatePem,
    );
    cloudPort = cloud.port!;
    cloudBase = 'https://127.0.0.1:$cloudPort';
    cloud.baseUrl = cloudBase;
  }

  setUp(() async {
    cloudDb = FhirAntDb(NativeDatabase.memory());
    await cloudDb.initialize();
    cloudTls = generateTlsIdentity();
    cloudCertificate = fingerprint(cloudTls);
    await startCloud();
    cloudAdmin = await issueTestToken(
      cloudDb,
      username: 'cloud-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    groundDb = FhirAntDb(NativeDatabase.memory());
    await groundDb.initialize();
    await groundDb.setAuditForwardingReceiver(
      cloudBase,
      certificate: cloudCertificate,
    );
    ground = FhirAntServer(
      groundDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
      uploadEvery: const Duration(milliseconds: 300),
    );
  });

  tearDown(() async {
    await ground.stop();
    await cloud.stop();
    await groundDb.close();
    await cloudDb.close();
  });

  /// Registers the ground server at the cloud server as its administrator
  /// does on the Apps tab: the registration it shows, with [scopes] (the
  /// access log; and its records when the box is ticked).
  Future<void> register(List<String> scopes) async {
    final identity = await DeviceIdentity.load(groundDb);
    final client = AuditForwarder.pinnedClient(cloudCertificate);
    try {
      final r = await client.put(
        Uri.parse(
          '$cloudBase/admin/clients/${Uri.encodeComponent(identity.clientId)}',
        ),
        headers: {
          'Authorization': 'Bearer $cloudAdmin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'name': 'Ground server',
          'jwks': identity.publicJwks,
          'system_scopes': scopes,
          'device': true,
          'audit_forwarder': true,
        }),
      );
      expect(r.statusCode, anyOf(200, 201), reason: r.body);
    } finally {
      client.close();
    }
  }

  Future<void> startGround() async {
    final tls = generateTlsIdentity();
    await ground.startHttps(0, tls.privateKeyPem, tls.certificatePem);
  }

  /// Waits up to 60 s for [ready].
  Future<void> until(Future<bool> Function() ready, String what) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!await ready()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('$what: not within 60 s; the upload says '
            '${(await groundDb.auditForwarding())?.recordsLastError}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<bool> atCloud(String id) async =>
      await cloudDb.getResource(fhir.R4ResourceType.Patient, id) != null;

  Future<void> save(FhirAntDb db, String id, String gender) => db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': id,
          'gender': gender,
        }),
      );

  test(
      'records saved on the ground server reach the cloud server, every '
      'version, with nobody starting a sync', () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await save(groundDb, 'p1', 'male');
    await save(groundDb, 'p1', 'female');
    await startGround();

    await until(() => atCloud('p1'), 'the first record');
    expect(
      [
        for (final v in await cloudDb.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'p1',
        ))
          v.toJson()['gender'],
      ].reversed,
      ['male', 'female'],
    );
    // The run is recorded once it has ended.
    await until(
      () async =>
          (await groundDb.auditForwarding())?.recordsLastSuccess != null,
      'the run recorded as through',
    );
    expect((await groundDb.auditForwarding())!.recordsLastError, isNull);
    // The Sync tab's last report stays the last sync someone started.
    expect(ground.syncJobs.current, isNull);

    // One saved while it runs goes on the next run.
    await save(groundDb, 'p2', 'other');
    await until(() => atCloud('p2'), 'a record saved later');
  });

  test(
      'the specification each server loads, and SearchParameters, stay on '
      'the ground server, and the rest goes up', () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    // As the specification load saves it: tagged, by the server.
    await groundDb.saveResources(
      [
        fhir.CodeSystem.fromJson({
          'resourceType': 'CodeSystem',
          'id': 'from-spec',
          'status': 'active',
          'content': 'complete',
          'meta': {
            'tag': [
              {'system': specTagSystem, 'code': specTagCode},
            ],
          },
        }),
      ],
      asServer: true,
    );
    // The ground server's administrator's own: a device may not write it
    // at the cloud server (authorizeRequest).
    await groundDb.saveResource(
      fhir.SearchParameter.fromJson({
        'resourceType': 'SearchParameter',
        'id': 'ward',
        'url': 'http://example.org/SearchParameter/ward',
        'name': 'ward',
        'status': 'active',
        'description': 'The ward',
        'code': 'ward',
        'base': ['Encounter'],
        'type': 'string',
        'expression': 'Encounter.location.location.display',
      }),
    );
    await save(groundDb, 'p1', 'male');
    await startGround();

    await until(() => atCloud('p1'), 'the record');
    await until(
      () async =>
          (await groundDb.auditForwarding())?.recordsLastSuccess != null,
      'the run recorded as through',
    );
    expect((await groundDb.auditForwarding())!.recordsLastError, isNull);
    expect(
      await cloudDb.getResource(fhir.R4ResourceType.CodeSystem, 'from-spec'),
      isNull,
    );
    expect(
      await cloudDb.getResource(fhir.R4ResourceType.SearchParameter, 'ward'),
      isNull,
    );
  });

  test(
      'with the cloud server down, the records go on the first run after it '
      'is back', () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await cloud.stop();
    await save(groundDb, 'p1', 'male');
    await startGround();

    await until(
      () async => (await groundDb.auditForwarding())?.recordsLastError != null,
      'a failed run while the cloud server is down',
    );
    expect(await atCloud('p1'), isFalse);

    await startCloud(cloudPort);
    await until(() => atCloud('p1'), 'the record after the cloud is back');
    await until(
      () async => (await groundDb.auditForwarding())?.recordsLastError == null,
      'the run after it is back recorded as through',
    );
  });

  test(
      'registered for the access log alone, each run says what to change '
      'and writes nothing', () async {
    await register(const [auditForwardScope]);
    await save(groundDb, 'p1', 'male');
    await startGround();

    await until(
      () async => (await groundDb.auditForwarding())?.recordsLastError != null,
      'a refused run',
    );
    final state = (await groundDb.auditForwarding())!;
    expect(state.recordsLastError, contains("Keeps this server's records"));
    expect(state.recordsLastSuccess, isNull);
    expect(await atCloud('p1'), isFalse);
  });

  test('with no receiving server set, nothing runs and nothing is recorded',
      () async {
    await groundDb.setAuditForwardingReceiver(null);
    await save(groundDb, 'p1', 'male');
    await startGround();
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await groundDb.auditForwarding(), isNull);
    expect(await atCloud('p1'), isFalse);
  });
}
