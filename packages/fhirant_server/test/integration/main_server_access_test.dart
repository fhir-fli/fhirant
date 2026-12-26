import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'test_helpers.dart';

/// [MainServerSync.access]: another part of the app (Tremulator's
/// messaging, tremulator docs/F01-PLAN.md step 1) reaching the main server
/// as the person signed in on the phone, with the sign-in the phone's own
/// syncs use (auth/person_grant.dart, RFC 7523 §2.1) and the same pinned
/// certificate. No password and no new secret.

const _amina = PhonePerson(
  id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111',
  name: 'Amina Okello',
);
const _okot = PhonePerson(
  id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222',
  name: 'Okot Ojok',
);

/// Counts the phone's requests to the main server's token endpoint.
class _Counting extends http.BaseClient {
  _Counting(this.inner, this.paths);
  final http.Client inner;
  final List<String> paths;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    paths.add(request.url.path);
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

void main() {
  late FhirAntDb mainServerDb;
  late FhirAntServer mainServer;
  late String mainServerBase;
  late String mainServerCertificate;
  late http.Client toMainServer;
  late String mainServerAdmin;
  final phoneDbs = <FhirAntDb>[];

  setUp(() async {
    mainServerDb = FhirAntDb(NativeDatabase.memory())
      ..savesSaverInVersion = true;
    await mainServerDb.initialize();
    mainServer = FhirAntServer(
      mainServerDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    final tls = generateTlsIdentity();
    mainServerCertificate = sha256
        .convert(certificateDer(tls.certificatePem))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
    await mainServer.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    mainServerBase = 'https://127.0.0.1:${mainServer.port}';
    mainServer.baseUrl = mainServerBase;
    toMainServer = AuditForwarder.pinnedClient(mainServerCertificate);
    mainServerAdmin = await issueTestToken(
      mainServerDb,
      username: 'main-server-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
  });
  tearDown(() async {
    toMainServer.close();
    await mainServer.stop();
    await mainServerDb.close();
    for (final db in phoneDbs) {
      await db.close();
    }
    phoneDbs.clear();
  });

  Future<(MainServerSync, FhirAntDb)> newPhone({
    List<String>? paths,
    DateTime Function()? now,
  }) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    phoneDbs.add(db);
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    final sync = MainServerSync(
      db,
      router: server.createRouter().call,
      localBase: Uri.parse('http://127.0.0.1'),
      client: (certificate) => _Counting(
        AuditForwarder.pinnedClient(certificate),
        paths ?? [],
      ),
      now: now,
    );
    return (sync, db);
  }

  /// Registers the phone at the main server; approves [person] on it
  /// unless [approve] is false (they are then left waiting).
  Future<void> enrol(
    MainServerSync sync,
    FhirAntDb db,
    PhonePerson person, {
    bool approve = true,
  }) async {
    final identity = await DeviceIdentity.load(db);
    final r = await toMainServer.put(
      Uri.parse(
        '$mainServerBase/admin/clients/'
        '${Uri.encodeComponent(identity.clientId)}',
      ),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'name': 'Phone',
        'jwks': identity.publicJwks,
        'system_scopes': const [auditForwardScope],
        'device': true,
      }),
    );
    expect(r.statusCode, 201, reason: r.body);
    // The first sign-in records the ask; it waits for an administrator.
    await expectLater(
      sync.startAsPeople(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        people: [person],
      ),
      throwsA(isA<PersonSignInFailure>()),
    );
    if (!approve) return;
    final a = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/phone-people/approve'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'person_id': person.id,
        'client_id': identity.clientId,
        'role': 'clinician',
      }),
    );
    expect(a.statusCode, 200, reason: a.body);
  }

  MainServerAccess accessFor(MainServerSync sync, PhonePerson person) =>
      sync.access(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        person: person,
      );

  int tokenRequests(List<String> paths) =>
      paths.where((p) => p.endsWith('/token')).length;

  test('an approved person reads the main server with the token it gives',
      () async {
    final (sync, db) = await newPhone();
    await enrol(sync, db, _amina);
    final access = accessFor(sync, _amina);
    addTearDown(access.close);
    expect(access.base.toString(), '$mainServerBase/');
    final token = await access.token();
    final r = await access.client.get(
      access.base.resolve('Patient'),
      headers: {'Authorization': 'Bearer $token'},
    );
    expect(r.statusCode, 200, reason: r.body);
    // Known negative: the same request with no token is refused.
    final none = await access.client.get(access.base.resolve('Patient'));
    expect(none.statusCode, 401);
  });

  test('a person still waiting for approval gets no token, and says why',
      () async {
    final (sync, db) = await newPhone();
    await enrol(sync, db, _okot, approve: false);
    final access = accessFor(sync, _okot);
    addTearDown(access.close);
    await expectLater(
      access.token(),
      throwsA(
        isA<PersonSignInFailure>().having(
          (f) => f.reason,
          'reason',
          PersonSignInReason.waiting,
        ),
      ),
    );
  });

  test('the token is kept while it runs, and fetched again when asked fresh',
      () async {
    final paths = <String>[];
    final (sync, db) = await newPhone(paths: paths);
    await enrol(sync, db, _amina);
    final access = accessFor(sync, _amina);
    addTearDown(access.close);
    final before = tokenRequests(paths);
    final first = await access.token();
    final second = await access.token();
    expect(second, first);
    expect(tokenRequests(paths), before + 1);
    await access.token(fresh: true);
    expect(tokenRequests(paths), before + 2);
  });

  test('a token near its end is not handed on: a new one is fetched', () async {
    final paths = <String>[];
    var clock = DateTime.now();
    final (sync, db) = await newPhone(paths: paths, now: () => clock);
    await enrol(sync, db, _amina);
    final access = accessFor(sync, _amina);
    addTearDown(access.close);
    await access.token();
    final before = tokenRequests(paths);
    // Five minutes is the token's life (person_grant.dart); with less than
    // MainServerSync.keepUntilLeft left it is not used again.
    clock = clock.add(const Duration(minutes: 5));
    await access.token();
    expect(tokenRequests(paths), before + 1);
  });

  test('after the person signs out of the phone, no token is given', () async {
    final (sync, db) = await newPhone();
    await enrol(sync, db, _amina);
    final access = accessFor(sync, _amina);
    addTearDown(access.close);
    await access.token();
    sync.forget(_amina.id);
    await expectLater(
      access.token(),
      throwsA(
        isA<PersonSignInFailure>().having(
          (f) => f.reason,
          'reason',
          PersonSignInReason.signedOut,
        ),
      ),
    );
    // Signed out and in again: a new access works.
    final again = accessFor(sync, _amina);
    addTearDown(again.close);
    expect(await again.token(), isNotEmpty);
  });

  test('the socket client is pinned to the main server certificate', () async {
    final (sync, db) = await newPhone();
    await enrol(sync, db, _amina);
    final access = accessFor(sync, _amina);
    addTearDown(access.close);
    final token = await access.token();
    final request = await access.socketClient.getUrl(
      Uri.parse('$mainServerBase/metadata'),
    );
    request.headers.set('Authorization', 'Bearer $token');
    final answer = await request.close();
    await answer.drain<void>();
    expect(answer.statusCode, 200);
    // Known negative: a client pinned elsewhere is refused at the handshake.
    final wrong = AuditForwarder.pinnedHttpClient('00:${'11:' * 30}22');
    addTearDown(() => wrong.close(force: true));
    await expectLater(
      wrong.getUrl(Uri.parse('$mainServerBase/metadata')),
      throwsA(isA<HandshakeException>()),
    );
  });
}
