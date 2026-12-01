import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant_crypto/fhirant_crypto.dart';
import 'package:test/test.dart';

import 'fixtures.dart';

/// The phone server's TLS identity. Before 2026-11-30 it came from
/// basic_utils 5.8.2, whose key usage encoding a Dart client refuses
/// (`CANNOT_PARSE_LEAF_CERT`), measured A/B with and without the extension
/// (tool/device_checks/RESULTS.md, 2026-11-29).
void main() {
  late TlsIdentity identity;
  late Uint8List der;

  setUpAll(() {
    identity = generateTlsIdentity();
    der = certificateDer(identity.certificatePem);
  });

  group('the generated certificate', () {
    test('encodes key usage as OpenSSL does for the same usage', () {
      // OpenSSL 3.5.5, ECDSA P-256 key, -addext keyUsage=digitalSignature:
      // extnValue OCTET STRING 04 04, BIT STRING 03 02 07 80.
      expect(_keyUsageExtnValue(der), [0x04, 0x04, 0x03, 0x02, 0x07, 0x80]);
      expect(keyUsageEncoding(der), KeyUsageEncoding.der);
    });

    test('reads back through OpenSSL as asked', () async {
      final dir = await Directory.systemTemp.createTemp('fhirant_crypto_');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/c.pem')
        ..writeAsStringSync(identity.certificatePem);
      final r = await Process.run('openssl', [
        'x509', '-in', file.path, '-noout', '-text', //
        '-dates', '-subject',
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
      final text = r.stdout as String;
      expect(text, contains('Signature Algorithm: ecdsa-with-SHA256'));
      expect(text, contains('ASN1 OID: prime256v1'));
      expect(text, contains('Subject: CN=localhost'));
      expect(text, contains('Issuer: CN=localhost'));
      expect(text, contains('DNS:localhost'));
      expect(text, contains('TLS Web Server Authentication'));
      expect(text, contains('Digital Signature'));
      expect(text, isNot(contains('Key Encipherment')));

      final notBefore = _opensslDate(text, 'notBefore');
      final notAfter = _opensslDate(text, 'notAfter');
      expect(
        DateTime.now().toUtc().difference(notBefore).inMinutes.abs(),
        lessThan(5),
      );
      expect(notAfter.difference(notBefore).inDays, 3650);
    });

    test('the key is PKCS #8 and belongs to the certificate', () async {
      expect(identity.privateKeyPem, startsWith('-----BEGIN PRIVATE KEY-----'));
      Future<String> publicKey(List<String> args, String pem) async {
        final p = await Process.start('openssl', args);
        p.stdin.write(pem);
        await p.stdin.close();
        return p.stdout.transform(utf8.decoder).join();
      }

      final fromKey = await publicKey([
        'pkey',
        '-pubout',
      ], identity.privateKeyPem);
      final fromCertificate = await publicKey(
        ['x509', '-noout', '-pubkey'],
        identity.certificatePem,
      );
      expect(fromKey, contains('BEGIN PUBLIC KEY'));
      expect(fromKey, fromCertificate);
    });

    test('each call makes a new key and a new serial', () {
      final other = generateTlsIdentity();
      expect(other.privateKeyPem, isNot(identity.privateKeyPem));
      expect(other.certificatePem, isNot(identity.certificatePem));
    });
  });

  group('a Dart HTTPS client', () {
    Future<Object> connect(String certificate, String key) async {
      final context = SecurityContext()
        ..useCertificateChainBytes(utf8.encode(certificate))
        ..usePrivateKeyBytes(utf8.encode(key));
      final server = await HttpServer.bindSecure('127.0.0.1', 0, context);
      server.listen((r) async {
        r.response.write('ok');
        await r.response.close();
      });
      final client = HttpClient()..badCertificateCallback = (_, _, _) => true;
      try {
        final response = await (await client.getUrl(
          Uri.parse('https://127.0.0.1:${server.port}/'),
        )).close();
        return response.statusCode;
      } on HandshakeException catch (e) {
        return e;
      } finally {
        client.close(force: true);
        await server.close(force: true);
      }
    }

    test('connects to a server using the generated identity', () async {
      expect(
        await connect(identity.certificatePem, identity.privateKeyPem),
        200,
      );
    });

    test('cannot connect to one using a basic_utils certificate', () async {
      final result = await connect(
        basicUtilsCertificatePem,
        basicUtilsPrivateKeyPem,
      );
      expect(result, isA<HandshakeException>());
      expect('$result', contains('CANNOT_PARSE_LEAF_CERT'));
    });

    test('connects to the same certificate made without key usage', () async {
      expect(
        await connect(basicUtilsNoKeyUsagePem, basicUtilsPrivateKeyPem),
        200,
      );
    });
  });

  group('keyUsageEncoding', () {
    test('basic_utils 03 03 01 A0 01 is not DER', () {
      final d = certificateDer(basicUtilsCertificatePem);
      expect(_keyUsageExtnValue(d), [0x04, 0x05, 0x03, 0x03, 0x01, 0xA0, 0x01]);
      expect(keyUsageEncoding(d), KeyUsageEncoding.notDer);
    });

    test("OpenSSL's 03 02 05 A0 is DER", () {
      final d = certificateDer(opensslRsaCertificatePem);
      expect(_keyUsageExtnValue(d), [0x04, 0x04, 0x03, 0x02, 0x05, 0xA0]);
      expect(keyUsageEncoding(d), KeyUsageEncoding.der);
    });

    test('a certificate without key usage is absent', () {
      expect(
        keyUsageEncoding(certificateDer(basicUtilsNoKeyUsagePem)),
        KeyUsageEncoding.absent,
      );
    });

    test('each DER rule on its own', () {
      // The OpenSSL certificate with only its key usage BIT STRING changed,
      // the length kept, so each case breaks one rule.
      final good = certificateDer(opensslRsaCertificatePem);
      final at = _indexOf(good, [0x03, 0x02, 0x05, 0xA0]);
      Uint8List withBits(int unused, int last) => Uint8List.fromList(good)
        ..[at + 2] = unused
        ..[at + 3] = last;
      // 11.2.1: an unused bit set.
      expect(keyUsageEncoding(withBits(5, 0xA1)), KeyUsageEncoding.notDer);
      // 11.2.2: a trailing zero bit kept (A0 with 4 unused bits).
      expect(keyUsageEncoding(withBits(4, 0xA0)), KeyUsageEncoding.notDer);
      // 8.6.2.2: more than 7 unused bits.
      expect(keyUsageEncoding(withBits(8, 0x00)), KeyUsageEncoding.notDer);
      // Control: the original bytes.
      expect(keyUsageEncoding(withBits(5, 0xA0)), KeyUsageEncoding.der);
    });

    test('bytes that are not a certificate are a FormatException', () {
      expect(
        () => keyUsageEncoding(Uint8List.fromList([0x30, 0x05, 0x01])),
        throwsFormatException,
      );
    });
  });
}

/// The extnValue (tag, length, contents) of the key usage extension.
List<int> _keyUsageExtnValue(Uint8List der) {
  var at = _indexOf(der, [0x06, 0x03, 0x55, 0x1D, 0x0F]) + 5;
  if (der[at] == 0x01) at += 3; // critical BOOLEAN
  return der.sublist(at, at + 2 + der[at + 1]);
}

int _indexOf(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  throw StateError('not found: $needle');
}

DateTime _opensslDate(String text, String field) {
  // e.g. notBefore=Nov 30 03:12:44 2026 GMT
  final m = RegExp(
    '$field=(\\w{3}) +(\\d+) (\\d\\d):(\\d\\d):(\\d\\d) (\\d{4})',
  ).firstMatch(text)!;
  const months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return DateTime.utc(
    int.parse(m.group(6)!),
    months.indexOf(m.group(1)!) + 1,
    int.parse(m.group(2)!),
    int.parse(m.group(3)!),
    int.parse(m.group(4)!),
    int.parse(m.group(5)!),
  );
}
