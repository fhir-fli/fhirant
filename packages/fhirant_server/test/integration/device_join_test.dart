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
import 'package:fhirant_server/src/sync/site_sync.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone joins a site with one scan (auth/device_join.dart): the site's
/// administrator makes a one-time code, the site shows it in a QR code
/// with its address and certificate fingerprint, and the phone registers
/// itself with it.

void main() {
  late FhirAntDb siteDb;
  late FhirAntServer site;
  late String siteBase;
  late String siteCertificate;
  late http.Client toSite;
  late String siteAdmin;
  final phones = <FhirAntDb>[];

  setUp(() async {
    siteDb = FhirAntDb(NativeDatabase.memory());
    await siteDb.initialize();
    site = FhirAntServer(
      siteDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    final tls = generateTlsIdentity();
    siteCertificate = sha256
        .convert(certificateDer(tls.certificatePem))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
    await site.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    siteBase = 'https://127.0.0.1:${site.port}';
    site.baseUrl = siteBase;
    toSite = AuditForwarder.pinnedClient(siteCertificate);
    siteAdmin = await issueTestToken(
      siteDb,
      username: 'site-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
  });
  tearDown(() async {
    toSite.close();
    await site.stop();
    await siteDb.close();
    for (final db in phones) {
      await db.close();
    }
    phones.clear();
  });

  Future<SiteSync> newPhone() async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    phones.add(db);
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    return SiteSync(
      db,
      router: server.createRouter().call,
      localBase: Uri.parse('http://127.0.0.1'),
    );
  }

  /// What the site's QR code carries after its administrator taps "Add a
  /// phone".
  Future<String> invite({String? token, String name = 'Ward 3 phone'}) async {
    final r = await toSite.post(
      Uri.parse('$siteBase/admin/device-invitations'),
      headers: {
        'Authorization': 'Bearer ${token ?? siteAdmin}',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'name': name}),
    );
    expect(r.statusCode, 201, reason: r.body);
    final code = (jsonDecode(r.body) as Map<String, dynamic>)['code'] as String;
    return DeviceInvitation(
      site: siteBase,
      code: code,
      certificate: siteCertificate,
    ).toQr();
  }

  Future<Map<String, dynamic>?> registered(FhirAntDb phone) async {
    final id = (await DeviceIdentity.load(phone)).clientId;
    final rows = await siteDb.customSelect(
      'SELECT name, system_scopes, device FROM oauth_clients '
      'WHERE client_id = ?',
      variables: [Variable.withString(id)],
    ).get();
    return rows.isEmpty ? null : rows.single.data;
  }

  test('one scan: the phone registers itself, then syncs', () async {
    final phone = await newPhone();
    final qr = await invite();
    await phone.join(DeviceInvitation.tryParse(qr)!);
    expect(await registered(phone.db), {
      'name': 'Ward 3 phone',
      'system_scopes': deviceJoinScopes.join(' '),
      'device': 1,
    });
    await siteDb.saveResource(
      fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p1'}),
    );
    final invitation = DeviceInvitation.tryParse(qr)!;
    final job = await phone.start(
      site: invitation.site,
      certificate: invitation.certificate,
    );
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

  test('a code the site never made is refused, and says how', () async {
    final a = await newPhone();
    await expectLater(
      a.join(
        DeviceInvitation(
          site: siteBase,
          code: 'not-a-code',
          certificate: siteCertificate,
        ),
      ),
      throwsA(
        isA<DeviceJoinFailure>().having((e) => e.status, 'status', 401),
      ),
    );
    final r = await toSite.post(
      Uri.parse('$siteBase/auth/register-device'),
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
        Uri.parse('$siteBase/admin/device-invitations'),
        body: jsonEncode({'name': 'Late phone'}),
        context: {
          'auth_user': {'role': 'admin', 'username': 'site-admin'},
        },
      ),
      siteDb,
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
            Uri.parse('$siteBase/auth/register-device'),
            headers: {'Authorization': 'Bearer $code'},
            body: jsonEncode({
              'client_id': identity.clientId,
              'jwks': identity.publicJwks,
            }),
          ),
          siteDb,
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
    final r = await toSite.post(
      Uri.parse('$siteBase/auth/register-device'),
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
    final rows = await siteDb.customSelect(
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
      siteDb,
      username: 'nurse',
      scopes: ['user/*.*'],
    );
    final r = await toSite.post(
      Uri.parse('$siteBase/admin/device-invitations'),
      headers: {
        'Authorization': 'Bearer $clinician',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'name': 'x'}),
    );
    expect(r.statusCode, 403, reason: r.body);
    final none = await toSite.post(
      Uri.parse('$siteBase/admin/device-invitations'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'name': 'x'}),
    );
    expect(none.statusCode, 401, reason: none.body);
  });

  test('the store keeps only a hash of the code', () async {
    final invitation = DeviceInvitation.tryParse(await invite())!;
    final rows = await siteDb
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
