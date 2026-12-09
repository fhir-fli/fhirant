import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/middlewares/client_address.dart';
import 'package:fhirant_server/src/middlewares/hsts_middleware.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// RFC 6797: a browser that once reached the server over TLS is told to
/// use nothing else (hipaa-program 02-risk-analysis.md R16). §7.2: the
/// header goes out over TLS only. Real sockets, so the connection's own
/// address decides who is a proxy.
void main() {
  late FhirAntServer server;

  tearDown(() async => server.stop());

  Future<FhirAntServer> make({TrustedProxies? proxies}) async {
    final s = (await createTestServer()).server;
    return proxies == null
        ? s
        : FhirAntServer(
            s.dbInterface,
            jwtSecret: testJwtSecret,
            breachedPasswords: null,
            trustedProxies: proxies,
          );
  }

  test('served over TLS, every response carries it', () async {
    server = await make();
    final tls = TestTls();
    await server.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    final client = tls.client();
    try {
      for (final path in ['/health', '/Patient', '/no-such-route']) {
        final r = await client.get(
          Uri.parse('https://127.0.0.1:${server.port}$path'),
        );
        expect(r.headers['strict-transport-security'], hstsValue, reason: path);
      }
    } finally {
      client.close();
    }
  });

  test('a refusal by the rate limiter carries it too', () async {
    server = (await createTestServer(maxRequests: 1)).server;
    final tls = TestTls();
    await server.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    final client = tls.client();
    try {
      final url = Uri.parse('https://127.0.0.1:${server.port}/health');
      await client.get(url);
      final refused = await client.get(url);
      expect(refused.statusCode, 429);
      expect(refused.headers['strict-transport-security'], hstsValue);
    } finally {
      client.close();
    }
  });

  test('over plain HTTP with no proxy named, none, whatever the caller says',
      () async {
    server = await make();
    await server.startHttp(0);
    final r = await http.get(
      Uri.parse('http://127.0.0.1:${server.port}/health'),
      headers: {'x-forwarded-proto': 'https'},
    );
    expect(r.statusCode, 200);
    expect(r.headers['strict-transport-security'], isNull);
  });

  group('behind a named proxy', () {
    setUp(() async {
      server = await make(proxies: TrustedProxies.parse(['127.0.0.1']));
      await server.startHttp(0);
    });

    Future<String?> sts(Map<String, String> headers) async => (await http.get(
          Uri.parse('http://127.0.0.1:${server.port}/health'),
          headers: headers,
        ))
            .headers['strict-transport-security'];

    test('the client reached the proxy over https: it carries it', () async {
      expect(await sts({'x-forwarded-proto': 'https'}), hstsValue);
    });

    test('the client reached the proxy over http: none', () async {
      expect(await sts({'x-forwarded-proto': 'http'}), isNull);
      expect(await sts({}), isNull);
    });
  });

  test('a caller that is not the named proxy cannot ask for it', () async {
    // The proxy named is not this connection's address.
    server = await make(proxies: TrustedProxies.parse(['10.9.9.9']));
    await server.startHttp(0);
    final r = await http.get(
      Uri.parse('http://127.0.0.1:${server.port}/health'),
      headers: {'x-forwarded-proto': 'https'},
    );
    expect(r.headers['strict-transport-security'], isNull);
  });

  test("the value is OWASP's recommendation, less preload", () {
    expect(hstsValue, 'max-age=63072000; includeSubDomains');
  });
}
