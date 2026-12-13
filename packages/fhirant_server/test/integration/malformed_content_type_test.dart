import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Found by the server fuzz target (test/fuzz/server_request_fuzz.dart,
/// 2026-12-12): `POST /auth/token` with `Content-Type:
/// application/204r+jsokello"...` was answered 500, because shelf throws
/// when a handler reads the body of a request whose Content-Type does not
/// parse. A header that is not a media type is now refused, 400, before
/// any handler (content_type_middleware.dart). A charset shelf does not
/// know is not malformed and is not refused.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late String token;

  setUp(() async {
    final s = await createTestServer();
    db = s.db;
    handler = s.handler;
    token = await issueTestToken(db, scopes: ['user/*.*']);
  });

  tearDown(() => db.close());

  // The body as a stream, as shelf_io hands it over.
  Request send(
    String method,
    String path,
    String contentType,
    String body, {
    String? auth,
  }) =>
      Request(
        method,
        Uri.parse('http://localhost:8080$path'),
        headers: {
          'x-forwarded-for': '127.0.0.1',
          'content-type': contentType,
          if (auth != null) 'authorization': 'Bearer $auth',
        },
        body: Stream<List<int>>.value(utf8.encode(body)),
      );

  test('a malformed Content-Type is 400, an OperationOutcome off /auth/',
      () async {
    final r = await handler(
      send(
        'POST',
        '/Patient',
        'garbage',
        '{"resourceType":"Patient"}',
        auth: token,
      ),
    );
    expect(r.statusCode, 400);
    expect(
      await r.readAsString(),
      contains('"resourceType":"OperationOutcome"'),
    );
    final t = await handler(send('POST', '/auth/token', 'garbage', ''));
    expect(t.statusCode, 400);
    expect(await t.readAsString(), contains('"error":"invalid_request"'));
  });

  for (final ct in [
    'garbage',
    'application/',
    'a/b; charset',
    'a/b; charset=nope',
  ]) {
    test('POST /auth/token with Content-Type "$ct"', () async {
      final r = await handler(
        send('POST', '/auth/token', ct, 'grant_type=refresh_token'),
      );
      expect(r.statusCode, lessThan(500), reason: await r.readAsString());
    });
    test('POST /Patient with Content-Type "$ct"', () async {
      final r = await handler(
        send('POST', '/Patient', ct, '{"resourceType":"Patient"}', auth: token),
      );
      expect(r.statusCode, lessThan(500), reason: await r.readAsString());
    });
  }

  // Review of PR #173: a charset shelf knows other than UTF-8 was passed
  // through unchecked, and `us-ascii` with a byte above 0x7F reached the
  // token handler's readAsString and a 500.
  test('a body that is not in its declared charset is 400', () async {
    final r = await handler(
      Request(
        'POST',
        Uri.parse('http://localhost:8080/auth/token'),
        headers: {
          'x-forwarded-for': '127.0.0.1',
          'content-type': 'application/x-www-form-urlencoded; charset=us-ascii',
        },
        body: Stream<List<int>>.value([
          ...'grant_type=password&username='.codeUnits,
          0xE9,
        ]),
      ),
    );
    expect(r.statusCode, 400);
    expect(await r.readAsString(), contains('"error":"invalid_request"'));
  });
}
