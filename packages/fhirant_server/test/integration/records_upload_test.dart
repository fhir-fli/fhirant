@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show TlsIdentity, certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The ground server's records reach the cloud server with nobody starting
/// a sync (hipaa-program 02-risk-analysis.md, risk R3;
/// sync/records_upload.dart): both servers over HTTPS with their own
/// certificates, the ground server registered at the cloud server as a
/// device, uploading by itself: at its start, when a record is saved on
/// it, and when the cloud server says over its socket that something
/// changed there (Grey 2026-12-24: no timer).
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
  // What each client the ground server makes to the cloud server goes
  // through; a test replaces it before the ground server starts.
  var wrap = (http.Client c) => c;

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
      uploadClient: (certificate) =>
          wrap(AuditForwarder.pinnedClient(certificate)),
    );
  });

  tearDown(() async {
    wrap = (c) => c;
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

  Future<void> delete(
    String base,
    String certificate,
    String token,
    String id,
  ) async {
    final client = AuditForwarder.pinnedClient(certificate);
    try {
      final r = await client.delete(
        Uri.parse('$base/Patient/$id'),
        headers: {'Authorization': 'Bearer $token'},
      );
      expect(r.statusCode, anyOf(200, 204), reason: r.body);
    } finally {
      client.close();
    }
  }

  late String groundBase;
  late String groundCertificate;
  late String groundAdmin;

  Future<void> startGround() async {
    final tls = generateTlsIdentity();
    groundCertificate = fingerprint(tls);
    await ground.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    groundBase = 'https://127.0.0.1:${ground.port}';
    ground.baseUrl = groundBase;
    groundAdmin = await issueTestToken(
      groundDb,
      username: 'ground-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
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

  Future<bool> atGround(String id) async =>
      await groundDb.getResource(fhir.R4ResourceType.Patient, id) != null;

  /// Writes Patient/[id] through [server]'s API as [token], over HTTPS
  /// pinned to [certificate], as a person there (or a phone's sync) does.
  Future<void> put(
    String base,
    String certificate,
    String token,
    String id,
    String gender,
  ) async {
    final client = AuditForwarder.pinnedClient(certificate);
    try {
      final r = await client.put(
        Uri.parse('$base/Patient/$id'),
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(
          {'resourceType': 'Patient', 'id': id, 'gender': gender},
        ),
      );
      expect(r.statusCode, anyOf(200, 201), reason: r.body);
    } finally {
      client.close();
    }
  }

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

    // One saved later, as a person or a phone's sync saves it, goes at
    // once: no timer runs it.
    await put(groundBase, groundCertificate, groundAdmin, 'p2', 'other');
    await until(() => atCloud('p2'), 'a record saved later');
    // And a delete.
    await delete(groundBase, groundCertificate, groundAdmin, 'p2');
    await until(() async => !await atCloud('p2'), 'a delete later');
  });

  test(
      'a record written at the cloud server reaches the ground server with '
      'nobody starting a sync, and the ground server tells its phones',
      () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await startGround();
    await until(() async => ground.recordsUpload.listening, 'the socket');
    // A person's live updates on the ground server, as a phone has them:
    // each change counted for them is one their phone hears.
    final nurse = await issueTestToken(
      groundDb,
      username: 'nurse',
      scopes: ['user/*.*'],
    );
    await ground.recordsUpload.idle;
    final runsBefore = ground.recordsUpload.runsCompleted;
    final client = AuditForwarder.pinnedClient(groundCertificate);
    final String liveId;
    try {
      final r = await client.post(
        Uri.parse('$groundBase/Subscription'),
        headers: {
          'Authorization': 'Bearer $nurse',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode({
          'resourceType': 'Subscription',
          'status': 'requested',
          'reason': 'a phone',
          'criteria': LiveUpdates.topicUrl,
          'channel': {
            'type': 'websocket',
            'payload': 'application/fhir+json',
            '_payload': {
              'extension': [
                {
                  'url': LiveUpdates.payloadContentUrl,
                  'valueCode': 'full-resource',
                },
              ],
            },
          },
        }),
      );
      expect(r.statusCode, 201, reason: r.body);
      liveId = (jsonDecode(r.body) as Map)['id'] as String;
    } finally {
      client.close();
    }
    // A Subscription stays on the ground server (syncSkippedTypes): its
    // save starts no upload.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await ground.recordsUpload.idle;
    expect(ground.recordsUpload.runsCompleted, runsBefore);

    await put(cloudBase, cloudCertificate, cloudAdmin, 'c1', 'female');
    await until(() => atGround('c1'), 'the cloud record on the ground');
    await until(
      () async => await groundDb.liveEventsOf(liveId) == 1,
      "the record counted for the ground server's phones",
    );
    // One run brought it; what that run wrote here started no other.
    await ground.recordsUpload.idle;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await ground.recordsUpload.idle;
    expect(ground.recordsUpload.runsCompleted, runsBefore + 1);
  });

  test('a record saved while a run is going goes up after it', () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    final gate = _Gate();
    wrap = (inner) => _Gated(inner, r'$sync-up', gate);
    await startGround();
    // Settled: the socket bound and its run done, so nothing else starts
    // a run from here.
    await until(() async => ground.recordsUpload.listening, 'the socket');
    await ground.recordsUpload.idle;
    gate.armed = true;
    await put(groundBase, groundCertificate, groundAdmin, 'p1', 'male');
    // The run sending p1 is held at the cloud server's door.
    await gate.reached.future.timeout(const Duration(seconds: 30));
    await put(groundBase, groundCertificate, groundAdmin, 'p2', 'female');
    gate.open.complete();
    await until(() => atCloud('p1'), 'the first record');
    await until(() => atCloud('p2'), 'the record saved during the run');
  });

  test('a run the cloud server failed is tried again with nothing new',
      () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    var failures = 0;
    wrap = (inner) => _Failing(inner, r'$sync-up', () {
          if (failures >= 2) return false;
          failures++;
          return true;
        });
    await startGround();
    await until(() async => ground.recordsUpload.listening, 'the socket');
    await ground.recordsUpload.idle;
    failures = 0;
    await put(groundBase, groundCertificate, groundAdmin, 'p1', 'male');
    // Two answered 503; the third, a second or so later, goes through.
    await until(() => atCloud('p1'), 'the record after two failures');
    expect(failures, 2);
  });

  test('the receiving server saved twice at once leaves one socket', () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await startGround();
    await until(() async => ground.recordsUpload.listening, 'the socket');
    Future<void> setReceiver() async {
      final client = AuditForwarder.pinnedClient(groundCertificate);
      try {
        final r = await client.put(
          Uri.parse('$groundBase/admin/audit-forwarding'),
          headers: {
            'Authorization': 'Bearer $groundAdmin',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'receiver': cloudBase,
            'receiver_certificate': cloudCertificate,
          }),
        );
        expect(r.statusCode, 200, reason: r.body);
      } finally {
        client.close();
      }
    }

    await Future.wait([setReceiver(), setReceiver(), setReceiver()]);
    // And straight, so the second starts while the first waits for the
    // socket it closes.
    await Future.wait([
      ground.recordsUpload.restart(),
      ground.recordsUpload.restart(),
    ]);
    await until(() async => ground.recordsUpload.listening, 'the socket');
    final identity = await DeviceIdentity.load(groundDb);
    final owner =
        LiveUpdates.deviceOwner(identity.clientId, LiveUpdates.topicUrl);
    final first = await cloudDb.liveSubscriptionsOwnedBy(owner);
    expect(first, hasLength(1));
    // Two sockets would each make the other's Subscription go, about once
    // a second.
    await Future<void>.delayed(const Duration(seconds: 3));
    expect(await cloudDb.liveSubscriptionsOwnedBy(owner), first);
    expect(cloud.live!.socketsFor(first.single), 1);
  });

  test('a receiving server set while the server runs is used at once',
      () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await groundDb.setAuditForwardingReceiver(null);
    await save(groundDb, 'p1', 'male');
    await startGround();
    expect(ground.recordsUpload.listening, isFalse);
    final client = AuditForwarder.pinnedClient(groundCertificate);
    try {
      final r = await client.put(
        Uri.parse('$groundBase/admin/audit-forwarding'),
        headers: {
          'Authorization': 'Bearer $groundAdmin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'receiver': cloudBase,
          'receiver_certificate': cloudCertificate,
        }),
      );
      expect(r.statusCode, 200, reason: r.body);
    } finally {
      client.close();
    }
    await until(() => atCloud('p1'), 'the record');
    await until(() async => ground.recordsUpload.listening, 'the socket');
  });

  test('a store restored from a backup is settled with the cloud server',
      () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await startGround();
    await until(() async => ground.recordsUpload.listening, 'the socket');
    await ground.recordsUpload.idle;
    // Saved straight to the store, as no request does: nothing uploads it
    // but the restore.
    await save(groundDb, 'r1', 'male');
    final client = AuditForwarder.pinnedClient(groundCertificate);
    try {
      final backup = await client.post(
        Uri.parse('$groundBase/\$backup'),
        headers: {
          'Authorization': 'Bearer $groundAdmin',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'passphrase', 'valueString': 'correct horse'},
          ],
        }),
      );
      expect(backup.statusCode, 200, reason: backup.body);
      final restored = await client.post(
        Uri.parse('$groundBase/\$restore'),
        headers: {
          'Authorization': 'Bearer $groundAdmin',
          'Content-Type': 'application/vnd.sqlite3',
          'x-backup-passphrase': 'correct horse',
        },
        body: backup.bodyBytes,
      );
      expect(restored.statusCode, 200, reason: restored.body);
    } finally {
      client.close();
    }
    await until(() => atCloud('r1'), 'the restored record at the cloud');
  });

  test("the ground server's own upload does not come back to it as a change",
      () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    await startGround();
    await until(() async => ground.recordsUpload.listening, 'the socket');
    final identity = await DeviceIdentity.load(groundDb);
    final ids = await cloudDb.liveSubscriptionsOwnedBy(
      LiveUpdates.deviceOwner(identity.clientId, LiveUpdates.topicUrl),
    );
    expect(ids, hasLength(1));
    await put(groundBase, groundCertificate, groundAdmin, 'g1', 'male');
    await until(() => atCloud('g1'), 'the ground record at the cloud');
    await ground.recordsUpload.idle;
    expect(await cloudDb.liveEventsOf(ids.single), 0);
    // Its deletes too, which go up in the same history Bundle.
    await delete(groundBase, groundCertificate, groundAdmin, 'g1');
    await until(() async => !await atCloud('g1'), 'the delete at the cloud');
    await ground.recordsUpload.idle;
    expect(await cloudDb.liveEventsOf(ids.single), 0);
    await put(cloudBase, cloudCertificate, cloudAdmin, 'c1', 'female');
    await until(
      () async => await cloudDb.liveEventsOf(ids.single) == 1,
      "the cloud's own change told",
    );
  });

  test(
      'a record written at the cloud server while the socket was down '
      'comes when it is back', () async {
    await register(const [auditForwardScope, deviceRecordsScope]);
    // Until the socket is bound again, every history read fails: only the
    // run its connection makes can bring the record.
    var bound = true;
    wrap = (inner) => _Watching(
          inner,
          onBinding: () => bound = true,
          failHistory: () => !bound,
        );
    await startGround();
    await until(() async => ground.recordsUpload.listening, 'the socket');
    await cloud.stop();
    await until(
      () async => !ground.recordsUpload.listening,
      'the socket closed',
    );
    bound = false;
    // Written while the socket is down, straight to the store: no
    // change is told for it.
    await save(cloudDb, 'c1', 'female');
    await startCloud(cloudPort);
    await until(() => atGround('c1'), 'the cloud record after the restart');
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
    // Nor does it listen there.
    expect(ground.recordsUpload.listening, isFalse);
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

/// When [_Gated] holds a request: once [armed], the first that comes.
class _Gate {
  bool armed = false;
  final reached = Completer<void>();
  final open = Completer<void>();
}

/// [inner], holding the first request whose path ends with [suffix] once
/// [gate] is armed, until the gate opens.
class _Gated extends http.BaseClient {
  _Gated(this.inner, this.suffix, this.gate);
  final http.Client inner;
  final String suffix;
  final _Gate gate;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (gate.armed &&
        request.url.path.endsWith(suffix) &&
        !gate.reached.isCompleted) {
      gate.reached.complete();
      await gate.open.future;
    }
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

/// [inner], answering 503 to a request whose path ends with [suffix]
/// while [fail] says so.
class _Failing extends http.BaseClient {
  _Failing(this.inner, this.suffix, this.fail);
  final http.Client inner;
  final String suffix;
  final bool Function() fail;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith(suffix) && fail()) {
      return http.StreamedResponse(Stream.value(const <int>[]), 503);
    }
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

/// [inner], calling [onBinding] when a binding token is asked for, and
/// answering 503 to a history read while [failHistory] says so.
class _Watching extends http.BaseClient {
  _Watching(this.inner, {required this.onBinding, required this.failHistory});
  final http.Client inner;
  final void Function() onBinding;
  final bool Function() failHistory;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path.endsWith(r'$get-ws-binding-token')) onBinding();
    if (path.endsWith('_history') && failHistory()) {
      return http.StreamedResponse(Stream.value(const <int>[]), 503);
    }
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}
