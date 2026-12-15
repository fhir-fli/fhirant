import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:test/test.dart';

/// AuditForwarder.pinnedClient: a server named with a certificate
/// fingerprint is trusted only if its certificate has that fingerprint, even
/// when the platform would trust another certificate at that address. The
/// fingerprint comes from the main server's QR code (auth/device_join.dart):
/// it is the phone's only proof it reached that main server, and a
/// certificate a public authority signed for the same name proves nothing
/// about which server it is.
///
/// The platform's trust is stood in for by a test authority added to
/// SecurityContext.defaultContext, which HttpClient() uses.

/// Runs openssl in [dir]; fails the test with its output if it fails.
Future<void> _openssl(Directory dir, List<String> args) async {
  final r = await Process.run('openssl', args, workingDirectory: dir.path);
  if (r.exitCode != 0) fail('openssl ${args.join(' ')}: ${r.stderr}');
}

void main() {
  late Directory dir;
  late HttpServer server;
  late String leafPin;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('pinned-client-');
    await _openssl(dir, [
      'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', //
      '-keyout', 'ca.key', '-out', 'ca.pem', '-subj', '/CN=test authority',
    ]);
    await _openssl(dir, [
      'req', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'leaf.key', //
      '-out', 'leaf.csr', '-subj', '/CN=127.0.0.1',
    ]);
    File('${dir.path}/ext.cnf').writeAsStringSync(
      'subjectAltName=IP:127.0.0.1\n',
    );
    await _openssl(dir, [
      'x509', '-req', '-in', 'leaf.csr', '-CA', 'ca.pem', '-CAkey', //
      'ca.key', '-CAcreateserial', '-days', '2', '-out', 'leaf.pem', //
      '-extfile', 'ext.cnf',
    ]);
    await _openssl(dir, [
      'x509',
      '-in',
      'leaf.pem',
      '-outform',
      'DER',
      '-out',
      'leaf.der',
    ]);
    leafPin = sha256
        .convert(File('${dir.path}/leaf.der').readAsBytesSync())
        .toString();
    SecurityContext.defaultContext.setTrustedCertificates('${dir.path}/ca.pem');
    final context = SecurityContext()
      ..useCertificateChain('${dir.path}/leaf.pem')
      ..usePrivateKey('${dir.path}/leaf.key');
    server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    server.listen((r) async {
      final response = r.response..statusCode = 204;
      await response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  Uri at() => Uri.parse('https://127.0.0.1:${server.port}/');

  test('the instrument: with no fingerprint, the platform trusts it', () async {
    final client = AuditForwarder.pinnedClient(null);
    addTearDown(client.close);
    expect((await client.get(at())).statusCode, 204);
  });

  test('its own fingerprint: trusted', () async {
    final client = AuditForwarder.pinnedClient(leafPin);
    addTearDown(client.close);
    expect((await client.get(at())).statusCode, 204);
  });

  test(
      'another fingerprint: refused, though the platform trusts the '
      'certificate', () async {
    final client = AuditForwarder.pinnedClient(List.filled(32, 'ab').join(':'));
    addTearDown(client.close);
    await expectLater(
      client.get(at()),
      throwsA(
        isA<Exception>().having(
          (e) => '$e',
          'text',
          contains('CERTIFICATE_VERIFY_FAILED'),
        ),
      ),
    );
  });
}
