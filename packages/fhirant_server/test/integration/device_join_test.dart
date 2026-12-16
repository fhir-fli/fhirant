import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/device_join.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart' show SyncJob;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone joins the main server with one scan (auth/device_join.dart): the
/// main server's administrator makes a one-time code, the main server shows it
/// in a QR code with its address and certificate fingerprint, and the phone
/// registers itself with it.

void main() {
  late FhirAntDb mainServerDb;
  late FhirAntServer mainServer;
  late String mainServerBase;
  late String mainServerCertificate;
  late http.Client toMainServer;
  late String mainServerAdmin;
  final phones = <FhirAntDb>[];

  setUp(() async {
    mainServerDb = FhirAntDb(NativeDatabase.memory());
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
    for (final db in phones) {
      await db.close();
    }
    phones.clear();
  });

  Future<MainServerSync> newPhone() async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    phones.add(db);
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    return MainServerSync(
      db,
      router: server.createRouter().call,
      localBase: Uri.parse('http://127.0.0.1'),
    );
  }

  /// What the main server's QR code carries after its administrator taps "Add a
  /// phone".
  Future<String> invite({String? token, String name = 'Ward 3 phone'}) async {
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/device-invitations'),
      headers: {
        'Authorization': 'Bearer ${token ?? mainServerAdmin}',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'name': name}),
    );
    expect(r.statusCode, 201, reason: r.body);
    final code = (jsonDecode(r.body) as Map<String, dynamic>)['code'] as String;
    return DeviceInvitation(
      mainServer: mainServerBase,
      code: code,
      certificate: mainServerCertificate,
    ).toQr();
  }

  Future<Map<String, dynamic>?> registered(FhirAntDb phone) async {
    final id = (await DeviceIdentity.load(phone)).clientId;
    final rows = await mainServerDb.customSelect(
      'SELECT name, system_scopes, device FROM oauth_clients '
      'WHERE client_id = ?',
      variables: [Variable.withString(id)],
    ).get();
    return rows.isEmpty ? null : rows.single.data;
  }

  test(
      'one scan: the phone registers itself for its access log alone; once '
      'the person on it is approved, it syncs as them', () async {
    final phone = await newPhone();
    final qr = await invite();
    await phone.join(DeviceInvitation.tryParse(qr)!);
    // Not the main server's records: those go up and come down as the
    // people on the phone (Grey 2026-12-15).
    expect(await registered(phone.db), {
      'name': 'Ward 3 phone',
      'system_scopes': 'system/AuditEvent.c',
      'device': 1,
    });
    await mainServerDb.saveResource(
      fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p1'}),
    );
    final invitation = DeviceInvitation.tryParse(qr)!;
    const amina = PhonePerson(
      id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111',
      name: 'Amina Okello',
    );
    Future<SyncJob?> sync() => phone.startAsPeople(
          mainServer: invitation.mainServer,
          certificate: invitation.certificate,
          people: const [amina],
        );
    await expectLater(
      sync(),
      throwsA(
        isA<PersonSignInFailure>()
            .having((e) => e.message, 'message', contains('waiting')),
      ),
    );
    final approved = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/phone-people/approve'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'person_id': amina.id,
        'client_id': (await DeviceIdentity.load(phone.db)).clientId,
      }),
    );
    expect(approved.statusCode, 200, reason: approved.body);
    final job = await sync();
    await job!.done;
    expect(job.error, isNull);
    expect(
      await phone.db.getResource(fhir.R4ResourceType.Patient, 'p1'),
      isNotNull,
    );
  });

  test('a code registers one phone: a second phone with it is refused',
      () async {
    final a = await newPhone();
    final b = await newPhone();
    final invitation = DeviceInvitation.tryParse(await invite())!;
    await a.join(invitation);
    await expectLater(
      b.join(invitation),
      throwsA(
        isA<DeviceJoinFailure>().having((e) => e.status, 'status', 401),
      ),
    );
    expect(await registered(b.db), isNull);
  });

  test('a code the main server never made is refused, and says how', () async {
    final a = await newPhone();
    await expectLater(
      a.join(
        DeviceInvitation(
          mainServer: mainServerBase,
          code: 'not-a-code',
          certificate: mainServerCertificate,
        ),
      ),
      throwsA(
        isA<DeviceJoinFailure>().having((e) => e.status, 'status', 401),
      ),
    );
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/auth/register-device'),
      headers: {'Content-Type': 'application/json'},
      body: '{}',
    );
    expect(r.statusCode, 401);
    expect(r.headers['www-authenticate'], 'Bearer error="invalid_token"');
    expect(await registered(a.db), isNull);
  });

  test('a code past its ten minutes is refused', () async {
    final made = DateTime.now();
    final created = await createDeviceInvitationHandler(
      Request(
        'POST',
        Uri.parse('$mainServerBase/admin/device-invitations'),
        body: jsonEncode({'name': 'Late phone'}),
        context: {
          'auth_user': {'role': 'admin', 'username': 'main-server-admin'},
        },
      ),
      mainServerDb,
      now: () => made,
    );
    final createdBody = await created.readAsString();
    expect(created.statusCode, 201, reason: createdBody);
    final code =
        (jsonDecode(createdBody) as Map<String, dynamic>)['code'] as String;
    final phone = await newPhone();
    final identity = await DeviceIdentity.load(phone.db);
    Future<Response> registerAt(DateTime at) => registerDeviceHandler(
          Request(
            'POST',
            Uri.parse('$mainServerBase/auth/register-device'),
            headers: {'Authorization': 'Bearer $code'},
            body: jsonEncode({
              'client_id': identity.clientId,
              'jwks': identity.publicJwks,
            }),
          ),
          mainServerDb,
          now: () => at,
        );
    expect(
      (await registerAt(made.add(deviceInvitationLifetime))).statusCode,
      401,
    );
    expect(
      (await registerAt(
        made.add(deviceInvitationLifetime - const Duration(seconds: 1)),
      ))
          .statusCode,
      201,
    );
  });

  test('a code cannot replace the key of an app already registered', () async {
    final a = await newPhone();
    final first = DeviceInvitation.tryParse(await invite())!;
    await a.join(first);
    final second = DeviceInvitation.tryParse(await invite())!;
    final identity = await DeviceIdentity.load(a.db);
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/auth/register-device'),
      headers: {
        'Authorization': 'Bearer ${second.code}',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'client_id': identity.clientId,
        'jwks': {
          'keys': [
            {
              'kty': 'EC',
              'crv': 'P-384',
              'x': 'AAAA',
              'y': 'AAAA',
              'kid': 'someone-else',
            },
          ],
        },
      }),
    );
    expect(r.statusCode, 400, reason: r.body);
    expect(
      (jsonDecode(r.body) as Map<String, dynamic>)['error'],
      'invalid_client_metadata',
    );
    final rows = await mainServerDb.customSelect(
      'SELECT jwks FROM oauth_clients WHERE client_id = ?',
      variables: [Variable.withString(identity.clientId)],
    ).get();
    expect(rows.single.read<String>('jwks'), isNot(contains('someone-else')));
    // The refused attempt did not use the code up.
    final b = await newPhone();
    await b.join(second);
    expect(await registered(b.db), isNotNull);
  });

  test('only an administrator makes a code', () async {
    final clinician = await issueTestToken(
      mainServerDb,
      username: 'nurse',
      scopes: ['user/*.*'],
    );
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/device-invitations'),
      headers: {
        'Authorization': 'Bearer $clinician',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'name': 'x'}),
    );
    expect(r.statusCode, 403, reason: r.body);
    final none = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/device-invitations'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'name': 'x'}),
    );
    expect(none.statusCode, 401, reason: none.body);
  });

  test('the store keeps only a hash of the code', () async {
    final invitation = DeviceInvitation.tryParse(await invite())!;
    final rows = await mainServerDb
        .customSelect('SELECT code_hash FROM device_invitations')
        .get();
    expect(rows, hasLength(1));
    expect(rows.single.read<String>('code_hash'), isNot(invitation.code));
    expect(
      rows.single.read<String>('code_hash'),
      deviceInvitationHash(invitation.code),
    );
    // 128 bits, base64url without padding: 22 characters.
    expect(invitation.code, hasLength(22));
  });

  test('a QR code that is not an https invitation is not one', () {
    expect(
      DeviceInvitation.tryParse(
        jsonEncode({'url': 'https://10.0.0.5:8443', 'code': 'c'}),
      ),
      isNotNull,
    );
    for (final text in [
      'https://10.0.0.5:8443',
      jsonEncode({'url': 'https://10.0.0.5:8443', 'sha256': 'ab'}),
      jsonEncode({'url': 'http://10.0.0.5:8443', 'code': 'c'}),
      jsonEncode({'url': 'https://10.0.0.5:8443', 'code': ''}),
      '[]',
    ]) {
      expect(DeviceInvitation.tryParse(text), isNull, reason: text);
    }
  });
}
