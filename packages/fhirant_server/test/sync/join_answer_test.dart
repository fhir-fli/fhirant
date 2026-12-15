import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_join.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// MainServerSync.join reads a refusal's reason from the main server's
/// answer (RFC 7591 section 3.2.2: `error`, `error_description`, strings).
/// An answer of another shape is still a refusal, with its status: before,
/// a non-string `error` threw a TypeError, which the phone's join screen did
/// not expect (Scarab #27 review).

void main() {
  Future<void> joinAnswered(int status, String body) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    addTearDown(db.close);
    await MainServerSync(
      db,
      router: (_) => throw StateError('no local requests'),
      localBase: Uri.parse('http://127.0.0.1'),
      client: (_) => MockClient((_) async => http.Response(body, status)),
    ).join(
      DeviceInvitation(
        mainServer: 'https://main.example',
        code: 'a-code',
        certificate: List.filled(32, 'ab').join(':'),
      ),
    );
  }

  Matcher refused(int status, String message) => throwsA(
        isA<DeviceJoinFailure>()
            .having((e) => e.status, 'status', status)
            .having((e) => e.message, 'message', message),
      );

  test('error_description, when a string, is the reason', () async {
    await expectLater(
      joinAnswered(401, '{"error":"invalid_token","error_description":"used"}'),
      refused(401, 'used'),
    );
  });

  test('else error, when a string', () async {
    await expectLater(
      joinAnswered(400, '{"error":"invalid_client_metadata"}'),
      refused(400, 'invalid_client_metadata'),
    );
  });

  test('an error that is not a string: refused with the status', () async {
    await expectLater(
      joinAnswered(400, '{"error":{"code":400}}'),
      refused(400, 'the main server refused this phone (400)'),
    );
  });

  test(
      'an error_description that is not a string, with a string error: '
      'the error', () async {
    await expectLater(
      joinAnswered(
          400,
          '{"error":"invalid_client_metadata",'
          '"error_description":["a","list"]}'),
      refused(400, 'invalid_client_metadata'),
    );
  });

  test('not JSON: refused with the status', () async {
    await expectLater(
      joinAnswered(503, '<html>down</html>'),
      refused(503, 'the main server refused this phone (503)'),
    );
  });
}
