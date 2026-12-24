import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/client_credentials.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/sync/clock_check.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// An app signing in as itself: SMART Backend Services, SMART App Launch
/// 2.2.0 backend-services.html and client-confidential-asymmetric.html,
/// RFC 7523 §3 (auth/client_credentials.dart). The app here is a phone's
/// fhirant (auth/device_identity.dart), registered on this server with
/// its public key set and `system/AuditEvent.c`.

const _tokenUrl = 'http://localhost:8080/auth/token';

void main() {
  late FhirAntDb db;
  late Handler handler;
  late String admin;
  late FhirAntDb phoneDb;
  late DeviceIdentity phone;
  late JWTKey phoneKey;

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    // The address the server is configured with: the one audience an
    // assertion may name (RFC 7523 §3 item 3).
    server.server.baseUrl = 'http://localhost:8080';
    admin = await issueTestToken(
      db,
      username: 'server-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    phoneDb = FhirAntDb(NativeDatabase.memory());
    phone = await DeviceIdentity.load(phoneDb);
    phoneKey = await _privateKeyOf(phoneDb);
  });
  tearDown(() async {
    await db.close();
    await phoneDb.close();
  });

  Future<Response> registerPhone({
    Object? jwks,
    List<String> scopes = const ['system/AuditEvent.c'],
    Map<String, dynamic>? body,
  }) async =>
      handler(
        testRequest(
          'PUT',
          '/admin/clients/${Uri.encodeComponent(phone.clientId)}',
          body: jsonEncode(
            body ??
                {
                  'name': 'Ward 3 phone',
                  'jwks': jwks ?? phone.publicJwks,
                  'system_scopes': scopes,
                },
          ),
          headers: {'content-type': 'application/json'},
          authToken: admin,
        ),
      );

  Future<Response> token(Map<String, String> form) async => handler(
        testRequest(
          'POST',
          '/auth/token',
          body: Uri(queryParameters: form).query,
          headers: {'content-type': 'application/x-www-form-urlencoded'},
        ),
      );

  Map<String, String> form(
    String assertion, {
    String scope = 'system/AuditEvent.c',
  }) =>
      {
        'grant_type': 'client_credentials',
        'scope': scope,
        'client_assertion_type': jwtBearerAssertionType,
        'client_assertion': assertion,
      };

  Future<Map<String, dynamic>> json(Response r) async =>
      jsonDecode(await r.readAsString()) as Map<String, dynamic>;

  /// An assertion with the phone's own key and [claims] over the usual
  /// ones, [header] over the usual header.
  String assertionWith({
    Map<String, dynamic> claims = const {},
    Map<String, dynamic> header = const {},
    JWTKey? key,
    JWTAlgorithm algorithm = JWTAlgorithm.ES384,
  }) {
    final good = JWT.decode(phone.signAssertion(_tokenUrl));
    final payload = {...good.payload as Map<String, dynamic>, ...claims}
      ..removeWhere((k, v) => v == null);
    return JWT(
      payload,
      header: {'kid': phone.kid, 'typ': 'JWT', ...header},
    ).sign(
      key ?? phoneKey,
      algorithm: algorithm,
      noIssueAt: true,
    );
  }

  group('a registered phone', () {
    setUp(() async {
      expect((await registerPhone()).statusCode, 201);
    });

    test('signs in and gets a five-minute token, no refresh token', () async {
      final r = await token(form(phone.signAssertion(_tokenUrl)));
      expect(r.statusCode, 200);
      expect(r.headers['cache-control'], contains('no-store'));
      final body = await json(r);
      expect(body['token_type'], 'bearer');
      expect(body['expires_in'], 300);
      expect(body['scope'], 'system/AuditEvent.c');
      expect(body.containsKey('refresh_token'), isFalse);
      final claims = JWT.decode(body['access_token'] as String).payload as Map;
      expect(claims['sub'], phone.clientId);
      expect(claims['client_id'], phone.clientId);
      expect(claims.containsKey('gen'), isFalse);
    });

    test('its token adds AuditEvents and nothing else', () async {
      final body =
          await json(await token(form(phone.signAssertion(_tokenUrl))));
      final bearer = body['access_token'] as String;
      Future<int> send(String method, String path) async => (await handler(
            testRequest(method, path, authToken: bearer),
          ))
              .statusCode;
      expect(await send('GET', '/Patient'), 403);
      expect(await send('GET', '/AuditEvent'), 403);
      // A system/ scope on one type is not system authority.
      expect(await send('POST', r'/$backup'), 403);
      expect(await send('GET', '/admin/users'), 403);
    });

    test(
        'an assertion used once is refused through the clock skew after '
        'its exp (review 2026-12-06)', () async {
      // exp 20 s past: still taken, inside the minute allowed for skew.
      final a = assertionWith(
        claims: {
          'exp': DateTime.now()
                  .subtract(const Duration(seconds: 20))
                  .millisecondsSinceEpoch ~/
              1000,
        },
      );
      expect((await token(form(a))).statusCode, 200);
      final again = await token(form(a));
      expect(again.statusCode, 400);
      expect((await json(again))['error'], 'invalid_client');
    });

    test(
        "an assertion naming the Host the caller sent, not this server's "
        'address, is refused (review 2026-12-06)', () async {
      const elsewhere = 'http://other-server.example/auth/token';
      final r = await handler(
        Request(
          'POST',
          Uri.parse(elsewhere),
          body: Uri(
            queryParameters: form(assertionWith(claims: {'aud': elsewhere})),
          ).query,
          headers: {
            'x-forwarded-for': '127.0.0.1',
            'content-type': 'application/x-www-form-urlencoded',
          },
        ),
      );
      expect(r.statusCode, 400);
      expect((await json(r))['error'], 'invalid_client');
    });

    test('an assertion is accepted once', () async {
      final a = phone.signAssertion(_tokenUrl);
      expect((await token(form(a))).statusCode, 200);
      final again = await token(form(a));
      expect(again.statusCode, 400);
      expect((await json(again))['error'], 'invalid_client');
    });

    final refusals = <String, Map<String, dynamic> Function()>{
      'aud is another server': () => {'aud': 'https://elsewhere/auth/token'},
      'exp is past': () => {
            'exp': DateTime.now()
                    .subtract(const Duration(minutes: 3))
                    .millisecondsSinceEpoch ~/
                1000,
          },
      'exp is more than five minutes ahead': () => {
            'exp': DateTime.now()
                    .add(const Duration(minutes: 30))
                    .millisecondsSinceEpoch ~/
                1000,
          },
      'there is no jti': () => {'jti': null},
      'sub is not iss': () => {'sub': 'someone-else'},
      'iss is not registered': () =>
          {'iss': 'urn:uuid:nobody', 'sub': 'urn:uuid:nobody'},
    };
    for (final MapEntry(key: why, value: claims) in refusals.entries) {
      test('is refused when $why', () async {
        final r = await token(form(assertionWith(claims: claims())));
        expect(r.statusCode, 400);
        expect((await json(r))['error'], 'invalid_client');
      });
    }

    // As a phone joined by invitation is (putOAuthClient device: true).
    Future<void> markDevice() => db.customStatement(
          'UPDATE oauth_clients SET device = 1 WHERE client_id = ?',
          [phone.clientId],
        );

    test('an app that is not a phone leaves no clock reading', () async {
      final r = await token(form(phone.signAssertion(_tokenUrl)));
      expect(r.statusCode, 200);
      expect(
        await db.clockReadingsSince(
          DateTime.now().subtract(const Duration(minutes: 1)),
        ),
        isEmpty,
      );
    });

    test('its sign-in carries its clock, which the server keeps', () async {
      await markDevice();
      final signed = JWT.decode(phone.signAssertion(_tokenUrl)).payload as Map;
      expect(signed['iat'], isA<int>());
      final r = await token(form(phone.signAssertion(_tokenUrl)));
      expect(r.statusCode, 200);
      final readings = await db.clockReadingsSince(
        DateTime.now().subtract(const Duration(minutes: 1)),
      );
      expect(readings.single.source, 'client:${phone.clientId}');
      expect(readings.single.kind, ClockKind.client);
      expect(readings.single.ahead.abs(), lessThan(const Duration(seconds: 5)));
    });

    test("a phone whose clock is ahead is told this server's is behind",
        () async {
      await markDevice();
      final ahead = DateTime.now().add(const Duration(minutes: 7));
      final r = await token(
        form(
          assertionWith(
            claims: {
              'iat': ahead.millisecondsSinceEpoch ~/ 1000,
              'exp': ahead
                      .add(const Duration(minutes: 4))
                      .millisecondsSinceEpoch ~/
                  1000,
            },
          ),
        ),
      );
      expect(r.statusCode, 400);
      expect(
        (await json(r))['error_description'],
        allOf(
          contains('more than five minutes ahead'),
          contains('7 min behind the device'),
        ),
      );
      final readings = await db.clockReadingsSince(
        DateTime.now().subtract(const Duration(minutes: 1)),
      );
      expect(
        readings.single.ahead.inMinutes,
        inInclusiveRange(6, 7),
      );
    });

    test("a phone whose clock is behind is told this server's is ahead",
        () async {
      await markDevice();
      final behind = DateTime.now().subtract(const Duration(minutes: 9));
      final r = await token(
        form(
          assertionWith(
            claims: {
              'iat': behind.millisecondsSinceEpoch ~/ 1000,
              'exp': behind
                      .add(const Duration(minutes: 4))
                      .millisecondsSinceEpoch ~/
                  1000,
            },
          ),
        ),
      );
      expect(r.statusCode, 400);
      expect(
        (await json(r))['error_description'],
        allOf(contains('expired'), contains('9 min ahead of the device')),
      );
    });

    test('is refused when another key signed the assertion', () async {
      final otherDb = FhirAntDb(NativeDatabase.memory());
      addTearDown(otherDb.close);
      await DeviceIdentity.load(otherDb);
      final otherKey = await _privateKeyOf(otherDb);
      final r = await token(form(assertionWith(key: otherKey)));
      expect(r.statusCode, 400);
      expect((await json(r))['error'], 'invalid_client');
    });

    test('is refused when the assertion is signed HS256', () async {
      final r = await token(
        form(
          assertionWith(
            key: SecretKey(testJwtSecret),
            algorithm: JWTAlgorithm.HS256,
          ),
        ),
      );
      expect(r.statusCode, 400);
      expect((await json(r))['error'], 'invalid_client');
    });

    test('is refused a scope it was not registered for', () async {
      final r = await token(
        form(phone.signAssertion(_tokenUrl), scope: 'system/Patient.rs'),
      );
      expect(r.statusCode, 400);
      expect((await json(r))['error'], 'invalid_scope');
    });

    test('must ask for a scope', () async {
      final r = await token(
        form(phone.signAssertion(_tokenUrl))..remove('scope'),
      );
      expect(r.statusCode, 400);
      expect((await json(r))['error'], 'invalid_request');
    });

    test('loses its token when the app is removed', () async {
      final body =
          await json(await token(form(phone.signAssertion(_tokenUrl))));
      final bearer = body['access_token'] as String;
      final removed = await handler(
        testRequest(
          'DELETE',
          '/admin/clients/${Uri.encodeComponent(phone.clientId)}',
          authToken: admin,
        ),
      );
      expect(removed.statusCode, 204);
      final r = await handler(
        testRequest(
          'POST',
          '/AuditEvent',
          body: '{}',
          headers: {'content-type': 'application/fhir+json'},
          authToken: bearer,
        ),
      );
      expect(r.statusCode, 401);
    });
  });

  group('registering an app that signs in as itself', () {
    test('needs no redirect address', () async {
      final r = await registerPhone();
      expect(r.statusCode, 201);
      final body = await json(r);
      expect(body['system_scopes'], ['system/AuditEvent.c']);
      expect(body['jwks'], phone.publicJwks);
    });

    test('refuses a private key', () async {
      final key = Map<String, dynamic>.of(
        (phone.publicJwks['keys'] as List).single as Map<String, dynamic>,
      )..['d'] = 'AAAA';
      final r = await registerPhone(
        jwks: {
          'keys': [key],
        },
      );
      expect(r.statusCode, 400);
    });

    test('refuses a scope that is not system/', () async {
      expect(
        (await registerPhone(scopes: ['user/AuditEvent.c'])).statusCode,
        400,
      );
    });

    test('refuses jwks and jwks_uri together', () async {
      final r = await registerPhone(
        body: {
          'name': 'x',
          'jwks': phone.publicJwks,
          'jwks_uri': 'https://phone.example/jwks',
          'system_scopes': ['system/AuditEvent.c'],
        },
      );
      expect(r.statusCode, 400);
    });

    test('refuses a jwks_uri that is not https', () async {
      final r = await registerPhone(
        body: {
          'name': 'x',
          'jwks_uri': 'http://phone.example/jwks',
          'system_scopes': ['system/AuditEvent.c'],
        },
      );
      expect(r.statusCode, 400);
    });
  });

  group('a key set registered by address', () {
    setUp(() async {
      await db.putOAuthClient(
        phone.clientId,
        name: 'by address',
        redirectUris: const [],
        jwksUri: 'https://phone.example/jwks',
        systemScopes: const ['system/AuditEvent.c'],
      );
    });

    Future<Response> grant(String assertion, List<Uri> fetched) =>
        clientCredentialsGrant(
          form(assertion),
          db,
          JwtService(testJwtSecret),
          audiences: {_tokenUrl},
          fetch: (uri) async {
            fetched.add(uri);
            return jsonEncode(phone.publicJwks);
          },
        );

    test('is fetched from that address', () async {
      final fetched = <Uri>[];
      final r = await grant(phone.signAssertion(_tokenUrl), fetched);
      expect(r.statusCode, 200);
      expect(fetched, [Uri.parse('https://phone.example/jwks')]);
    });

    test('is not fetched from a jku other than that address', () async {
      final fetched = <Uri>[];
      final r = await grant(
        assertionWith(header: {'jku': 'https://attacker.example/jwks'}),
        fetched,
      );
      expect(r.statusCode, 400);
      expect(fetched, isEmpty);
    });
  });

  test('a server with no address set takes no assertion', () async {
    final bare = await createTestServer();
    await bare.db.putOAuthClient(
      phone.clientId,
      name: 'Ward 3 phone',
      redirectUris: const [],
      jwks: jsonEncode(phone.publicJwks),
      systemScopes: const ['system/AuditEvent.c'],
    );
    final r = await bare.handler(
      testRequest(
        'POST',
        '/auth/token',
        body: Uri(queryParameters: form(phone.signAssertion(_tokenUrl))).query,
        headers: {'content-type': 'application/x-www-form-urlencoded'},
      ),
    );
    expect(r.statusCode, 400);
    expect((await json(r))['error_description'], contains('no address'));
    await bare.db.close();
  });

  test('the SMART configuration says how an app signs in as itself', () async {
    final r = await handler(
      testRequest('GET', '/.well-known/smart-configuration'),
    );
    final body = await json(r);
    expect(body['grant_types_supported'], contains('client_credentials'));
    expect(body['token_endpoint_auth_methods_supported'], ['private_key_jwt']);
    expect(
      body['token_endpoint_auth_signing_alg_values_supported'],
      containsAll(<String>['RS384', 'ES384']),
    );
    expect(body['capabilities'], contains('client-confidential-asymmetric'));
  });
}

/// The private key [db]'s device identity holds, for an assertion the
/// test shapes itself.
Future<JWTKey> _privateKeyOf(FhirAntDb db) async {
  final row = await db
      .customSelect('SELECT private_jwk FROM device_identity')
      .getSingle();
  return JWTKey.fromJWK(
    jsonDecode(row.read<String>('private_jwk')) as Map<String, dynamic>,
  );
}
