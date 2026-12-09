import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/client_credentials.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone that keeps the main server's records signs in as itself with
/// `system/*.cruds` (sync, Scarab SYNC-PLAN.md). Registered as a device, it
/// reads and writes every record and never has the server's own authority:
/// `system/*` alone opens `$backup`, `$restore`, `$export`, `$reindex`,
/// `$sync`, SearchParameters and rest-hooks (SmartScopeEnforcer
/// .isSystemAuthorized), and a lost phone must not be able to overwrite the
/// main server (OWASP ASVS 5.0.0 V8.2.1).

const _tokenUrl = 'http://localhost:8080/auth/token';
const List<String> _scopes = [auditForwardScope, deviceRecordsScope];

void main() {
  late FhirAntDb db;
  late Handler handler;
  late FhirAntServer mainServer;
  late String admin;
  late FhirAntDb phoneDb;
  late DeviceIdentity phone;

  setUp(() async {
    final server = await createTestServer();
    mainServer = server.server;
    db = server.db;
    handler = server.handler;
    server.server.baseUrl = 'http://localhost:8080';
    admin = await issueTestToken(
      db,
      username: 'main-server-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    phoneDb = FhirAntDb(NativeDatabase.memory());
    phone = await DeviceIdentity.load(phoneDb);
  });
  tearDown(() async {
    await db.close();
    await phoneDb.close();
  });

  Future<Response> register(Map<String, dynamic> body) async => handler(
        testRequest(
          'PUT',
          '/admin/clients/${Uri.encodeComponent(phone.clientId)}',
          body: jsonEncode(body),
          headers: {'content-type': 'application/json'},
          authToken: admin,
        ),
      );

  Future<String> phoneToken() async {
    final r = await handler(
      testRequest(
        'POST',
        '/auth/token',
        body: Uri(
          queryParameters: {
            'grant_type': 'client_credentials',
            'scope': _scopes.join(' '),
            'client_assertion_type': jwtBearerAssertionType,
            'client_assertion': phone.signAssertion(_tokenUrl),
          },
        ).query,
        headers: {'content-type': 'application/x-www-form-urlencoded'},
      ),
    );
    final text = await r.readAsString();
    expect(r.statusCode, 200, reason: text);
    final body = jsonDecode(text) as Map<String, dynamic>;
    return body['access_token'] as String;
  }

  Future<Response> asPhone(
    String token,
    String method,
    String path, [
    Object? body,
  ]) async =>
      handler(
        testRequest(
          method,
          path,
          body: body == null ? null : jsonEncode(body),
          headers: {
            'content-type': 'application/fhir+json',
            'accept': 'application/fhir+json',
          },
          authToken: token,
        ),
      );

  const patient = {
    'resourceType': 'Patient',
    'id': 'p1',
    'name': [
      {'family': 'Okello'},
    ],
  };

  group('registered as a device', () {
    setUp(() async {
      final r = await register({
        'name': 'Ward 3 phone',
        'jwks': phone.publicJwks,
        'system_scopes': _scopes,
        'device': true,
      });
      final text = await r.readAsString();
      expect(r.statusCode, 201, reason: text);
      final body = jsonDecode(text) as Map<String, dynamic>;
      expect(body['device'], isTrue);
    });

    test('it writes, reads and searches records, and reads the history',
        () async {
      final token = await phoneToken();
      expect(
        (await asPhone(token, 'PUT', '/Patient/p1', patient)).statusCode,
        anyOf(200, 201),
      );
      expect((await asPhone(token, 'GET', '/Patient/p1')).statusCode, 200);
      expect(
        (await asPhone(token, 'GET', '/Patient?family=Okello')).statusCode,
        200,
      );
      expect((await asPhone(token, 'GET', '/_history')).statusCode, 200);
      final bundle = await asPhone(token, 'POST', '/', {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'resource': {...patient, 'id': 'p2'},
            'request': {'method': 'PUT', 'url': 'Patient/p2'},
          },
        ],
      });
      expect(bundle.statusCode, 200, reason: await bundle.readAsString());
    });

    test("it is refused the server's own authority", () async {
      final token = await phoneToken();
      for (final (method, path) in [
        ('POST', r'/$backup'),
        ('POST', r'/$restore'),
        ('GET', r'/$export'),
        ('POST', r'/$reindex'),
        ('GET', r'/$reindex-status'),
        ('POST', r'/$sync'),
        ('GET', r'/$sync-status'),
      ]) {
        final r = await asPhone(token, method, path);
        expect(r.statusCode, 403, reason: '$method $path');
      }
      final sp = await asPhone(token, 'POST', '/SearchParameter', {
        'resourceType': 'SearchParameter',
        'url': 'http://example.org/sp',
        'name': 'x',
        'status': 'active',
        'description': 'x',
        'code': 'x',
        'base': ['Patient'],
        'type': 'string',
        'expression': 'Patient.name.family',
      });
      expect(sp.statusCode, 403);
      final hook = await asPhone(token, 'POST', '/Subscription', {
        'resourceType': 'Subscription',
        'status': 'requested',
        'reason': 'x',
        'criteria': 'Patient?',
        'channel': {'type': 'rest-hook', 'endpoint': 'https://example.org/h'},
      });
      expect(hook.statusCode, 403);
    });

    test('the access log names the phone for what it did', () async {
      final token = await phoneToken();
      expect(
        (await asPhone(token, 'PUT', '/Patient/p1', patient)).statusCode,
        anyOf(200, 201),
      );
      await mainServer.auditQueue.drain();
      final rows = await db
          .customSelect(
            "SELECT resource FROM resources WHERE resource_type = 'AuditEvent'",
          )
          .get();
      // The agent is identified by the phone's client_id, as an app's is
      // (audit_middleware.dart), not only displayed by it.
      final whoOfPatientWrites = [
        for (final r in rows)
          if (r.read<String>('resource').contains('Patient/p1'))
            ((jsonDecode(r.read<String>('resource')) as Map)['agent'] as List)
                .cast<Map<String, dynamic>>()
                .map((a) => (a['who'] as Map?)?['identifier'] as Map?)
                .whereType<Map<String, dynamic>>()
                .map((i) => '${i['system']}|${i['value']}'),
      ].expand((e) => e);
      expect(
        whoOfPatientWrites,
        contains('urn:fhirant:clients|${phone.clientId}'),
      );
    });
  });

  test('the same scopes without the device mark are system authority',
      () async {
    final r = await register({
      'name': 'Backend',
      'jwks': phone.publicJwks,
      'system_scopes': _scopes,
    });
    expect(r.statusCode, 201);
    final token = await phoneToken();
    final status = await asPhone(token, 'GET', r'/$sync-status');
    expect(status.statusCode, isNot(403));
  });

  test('a device must sign in as itself, and device is true or false',
      () async {
    expect(
      (await register({
        'name': 'No key',
        'redirect_uris': ['https://app.example/cb'],
        'device': true,
      }))
          .statusCode,
      400,
    );
    expect(
      (await register({
        'name': 'Odd',
        'jwks': phone.publicJwks,
        'system_scopes': _scopes,
        'device': 'yes',
      }))
          .statusCode,
      400,
    );
  });

  test('a token taken before the device mark is held to it at once', () async {
    expect(
      (await register({
        'name': 'Ward 3 phone',
        'jwks': phone.publicJwks,
        'system_scopes': _scopes,
      }))
          .statusCode,
      201,
    );
    final token = await phoneToken();
    expect(
      (await register({
        'name': 'Ward 3 phone',
        'jwks': phone.publicJwks,
        'system_scopes': _scopes,
        'device': true,
      }))
          .statusCode,
      200,
    );
    expect((await asPhone(token, 'POST', r'/$backup')).statusCode, 403);
    // A JWT carries no role: the role comes from the registration now.
    expect(
      (JWT.decode(token).payload as Map).containsKey('role'),
      isFalse,
    );
  });
}
