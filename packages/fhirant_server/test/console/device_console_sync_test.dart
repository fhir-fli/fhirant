// Real Argon2id hashes at every sign-in.
@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// A sync from the phone's Administration screen: the administrator
/// presses Sync, and this server syncs with the receiving server stored
/// on it, signed in there as itself. Nobody types an address, an account
/// or a token (Grey 2026-11-21: "anything requiring the command line is
/// wrong for this app"; Grey 2026-12-30: the level above is stored once).
/// Both servers run here, the other over a real socket on the loopback
/// address.
void main() {
  // Every peer is https; one identity serves them here.
  final tls = TestTls();
  const adminName = 'admin-one';
  const adminPassword = 'Admin-own-pass-7q';

  late FhirAntDb db;
  late SyncJobs jobs;
  late DeviceConsole console;
  late DeviceSession admin;
  late ({FhirAntDb db, Handler handler, FhirAntServer server}) peer;
  late HttpServer socket;
  late String peerUrl;
  // When set, the other server holds its answers to the sync itself (not
  // to this server's sign-in there) until it completes.
  Completer<void>? hold;

  DeviceConsole open() => DeviceConsole(
        db,
        jwtSecret: 'console-test-secret',
        syncJobs: jobs,
        breachedPasswords: null,
      );

  /// Registers this server at the other as one whose records it keeps.
  Future<void> registerAbove() async {
    final peerAdmin = await issueTestToken(
      peer.db,
      username: 'peer-admin',
      role: 'admin',
    );
    final identity = await DeviceIdentity.load(db);
    final r = await peer.handler(
      testRequest(
        'PUT',
        '/admin/clients/${Uri.encodeComponent(identity.clientId)}',
        authToken: peerAdmin,
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'name': 'The ground server',
          'jwks': identity.publicJwks,
          'system_scopes': [auditForwardScope, deviceRecordsScope],
          'device': true,
          'audit_forwarder': true,
        }),
      ),
    );
    expect(r.statusCode, anyOf(200, 201), reason: await r.readAsString());
  }

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await AdminProvisioning.createInitialAdmin(db, adminName, adminPassword);
    jobs = SyncJobs();
    console = open();
    admin = (await console.signIn(adminName, adminPassword)).value!;

    peer = await createTestServer();
    hold = null;
    socket = await tls.serve(
      (request) async {
        if (request.url.path.contains(r'$sync') ||
            request.url.path.contains('_history')) {
          await hold?.future;
        }
        return peer.handler(request);
      },
    );
    peerUrl = TestTls.base(socket);
    peer.server.baseUrl = peerUrl;
    await registerAbove();
    await db.setAuditForwardingReceiver(peerUrl, certificate: tls.fingerprint);
  });

  tearDown(() async {
    if (hold != null && !hold!.isCompleted) hold!.complete();
    await jobs.current?.done;
    await console.close();
    await socket.close(force: true);
    await peer.server.stop();
    await peer.db.close();
    await db.close();
  });

  Future<SyncStatus> settled(DeviceConsole c, DeviceSession s) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    for (;;) {
      final status = await c.syncStatus(s);
      expect(status.ok, isTrue, reason: status.refusal?.text);
      if (status.value!.state != SyncState.running) return status.value!;
      if (DateTime.now().isAfter(deadline)) fail('still running after 60 s');
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  Future<void> save(FhirAntDb on, String id, String family) => on.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': id,
          'name': [
            {'family': family},
          ],
        }),
      );

  test('a sync runs with the receiving server stored, and is reported',
      () async {
    expect((await console.syncPeers(admin)).value, isEmpty);
    expect((await console.syncStatus(admin)).value!.state, SyncState.none);
    await save(db, 'here', 'Here');
    await save(peer.db, 'there', 'There');

    final started = await console.startSync(admin);
    expect(started.ok, isTrue, reason: started.refusal?.message);
    final done = await settled(console, admin);
    expect(done.state, SyncState.done);
    expect(done.peer, peerUrl);
    expect(done.counts['writtenToPeer'], 1);
    expect(done.counts['writtenHere'], 1);
    expect(done.failures, isEmpty);
    expect(
      await db.getResource(fhir.R4ResourceType.Patient, 'there'),
      isNotNull,
    );
    expect(
      await peer.db.getResource(fhir.R4ResourceType.Patient, 'here'),
      isNotNull,
    );

    final peers = (await console.syncPeers(admin)).value!;
    expect(peers.map((p) => p.peer), [peerUrl]);
    expect(peers.single.lastRun, isNotNull);
  });

  test('with no receiving server stored there is nothing to sync with',
      () async {
    await db.setAuditForwardingReceiver(null);
    final started = await console.startSync(admin);
    expect(started.ok, isFalse);
    expect(started.refusal!.status, 409);
    expect(started.refusal!.message, contains('No receiving server'));
    expect((await console.syncStatus(admin)).value!.state, SyncState.none);
  });

  test(
      'a receiving server that does not keep this server refuses, and the '
      'refusal says so', () async {
    final other = await createTestServer();
    final otherSocket = await tls.serve(other.handler);
    addTearDown(() async {
      await otherSocket.close(force: true);
      await other.server.stop();
      await other.db.close();
    });
    final otherUrl = TestTls.base(otherSocket);
    other.server.baseUrl = otherUrl;
    await db.setAuditForwardingReceiver(
      otherUrl,
      certificate: tls.fingerprint,
    );
    await save(db, 'here', 'Here');
    final started = await console.startSync(admin);
    expect(started.ok, isFalse);
    expect(started.refusal!.status, 502);
    expect(started.refusal!.message, contains(otherUrl));
    expect((await console.syncStatus(admin)).value!.state, SyncState.none);
    expect(
      await other.db.getResource(fhir.R4ResourceType.Patient, 'here'),
      isNull,
    );
  });

  test('a server nobody answers at is named in the refusal', () async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port;
    await closed.close();
    await db.setAuditForwardingReceiver('https://127.0.0.1:$port');
    final r = await console.startSync(admin);
    expect(r.refusal!.status, 502);
    expect(r.refusal!.message, contains('https://127.0.0.1:$port'));
  });

  test('the sync outlives the session that started it', () async {
    for (var k = 0; k < 600; k++) {
      await save(db, 'p$k', 'Family$k');
    }
    hold = Completer<void>();
    final started = await console.startSync(admin);
    expect(started.ok, isTrue, reason: started.refusal?.message);
    // The screen signs out and its console closes.
    await console.signOut(admin);
    await console.close();

    console = open();
    admin = (await console.signIn(adminName, adminPassword)).value!;
    expect((await console.syncStatus(admin)).value!.state, SyncState.running);
    hold!.complete();
    final done = await settled(console, admin);
    expect(done.state, SyncState.done);
    expect(done.counts['writtenToPeer'], 600);
    expect(done.failures, isEmpty);
  });

  test('a second sync while one runs is refused, naming the first', () async {
    hold = Completer<void>();
    expect((await console.startSync(admin)).ok, isTrue);
    final second = await console.startSync(admin);
    expect(second.ok, isFalse);
    expect(second.refusal!.status, 409);
    expect(second.refusal!.message, contains('A sync with $peerUrl'));
    hold!.complete();
    expect((await settled(console, admin)).state, SyncState.done);
  });
}
