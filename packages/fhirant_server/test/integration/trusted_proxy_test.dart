import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Behind a reverse proxy every connection comes from the proxy. Named as
/// trusted, its X-Forwarded-For gives each caller its own rate-limit bucket
/// and its own address in the access log (hipaa-program risk plan item 3);
/// not named, the header is ignored as before (rate_limit_ip_test.dart).
void main() {
  Future<({FhirAntServer server, FhirAntDb db, String base})> start({
    required TrustedProxies proxies,
    bool devMode = true,
  }) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    final server = FhirAntServer(
      db,
      breachedPasswords: null,
      jwtSecret: testJwtSecret,
      maxRequests: 5,
      devMode: devMode,
      trustedProxies: proxies,
    );
    await server.startHttp(0);
    addTearDown(() async {
      await server.stop();
      await db.close();
    });
    return (server: server, db: db, base: 'http://127.0.0.1:${server.port}');
  }

  test('callers behind a named proxy each get their own rate-limit bucket',
      () async {
    // The test connects from 127.0.0.1, standing in for the proxy.
    final s = await start(proxies: TrustedProxies.parse(['127.0.0.1']));
    final statuses = <int>[];
    for (var i = 0; i < 8; i++) {
      final r = await http.get(
        Uri.parse('${s.base}/health'),
        headers: {'X-Forwarded-For': '203.0.113.$i'},
      );
      statuses.add(r.statusCode);
    }
    expect(statuses.where((c) => c == 429), isEmpty, reason: '$statuses');

    // One caller still meets the limit.
    final same = <int>[];
    for (var i = 0; i < 8; i++) {
      final r = await http.get(
        Uri.parse('${s.base}/health'),
        headers: {'X-Forwarded-For': '198.51.100.1'},
      );
      same.add(r.statusCode);
    }
    expect(same, contains(429));
  });

  test('the access log records the caller, not the proxy', () async {
    final s = await start(
      proxies: TrustedProxies.parse(['127.0.0.1']),
      devMode: false,
    );
    final token = await issueTestToken(s.db, scopes: ['user/*.cruds']);
    final r = await http.get(
      Uri.parse('${s.base}/Patient'),
      headers: {
        'X-Forwarded-For': '10.9.9.9, 203.0.113.77',
        'Authorization': 'Bearer $token',
      },
    );
    expect(r.statusCode, 200);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    var addresses = <String>[];
    while (addresses.isEmpty && DateTime.now().isBefore(deadline)) {
      final events =
          (await s.db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
              .whereType<fhir.AuditEvent>();
      addresses = events
          .expand((e) => e.agent)
          .map((a) => a.network?.address?.valueString)
          .whereType<String>()
          .toList();
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    expect(addresses, contains('203.0.113.77'));
    expect(addresses, isNot(contains('10.9.9.9')));
    expect(addresses, isNot(contains('127.0.0.1')));
  });

  test('a proxy not named: the header is ignored, as before', () async {
    final s = await start(proxies: TrustedProxies.parse(['192.0.2.1']));
    final statuses = <int>[];
    for (var i = 0; i < 8; i++) {
      final r = await http.get(
        Uri.parse('${s.base}/health'),
        headers: {'X-Forwarded-For': '203.0.113.$i'},
      );
      statuses.add(r.statusCode);
    }
    expect(statuses, contains(429));
  });
}
