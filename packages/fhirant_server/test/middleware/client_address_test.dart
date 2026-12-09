import 'dart:io';

import 'package:fhirant_server/src/middlewares/client_address.dart';
import 'package:test/test.dart';

/// Whose address the rate limiter and the access log use (OWASP ASVS 5.0.0
/// V15.3.4, V4.1.3; MDN X-Forwarded-For "trusted proxy list").
void main() {
  final proxy = InternetAddress('172.30.80.2');
  final caddy = TrustedProxies.parse(['172.30.80.2']);

  String client(
    InternetAddress peer,
    String? header, [
    TrustedProxies? proxies,
  ]) =>
      clientAddress(peer, header, proxies ?? caddy);

  group('with no proxy named (phones, the main server)', () {
    test('the header is never read', () {
      expect(
        clientAddress(proxy, '203.0.113.7', TrustedProxies.none),
        '172.30.80.2',
      );
    });
  });

  group('a caller that is not a named proxy', () {
    test('cannot choose its address by writing the header', () {
      expect(
        client(InternetAddress('198.51.100.9'), '203.0.113.7'),
        '198.51.100.9',
      );
    });
  });

  group('the named proxy', () {
    test('one hop: the address it appended', () {
      expect(client(proxy, '203.0.113.7'), '203.0.113.7');
    });

    test(
        "what the caller wrote to the left of the proxy's entry does not "
        'count', () {
      // The caller sent "X-Forwarded-For: 10.9.9.9"; a proxy that appends
      // (nginx's $proxy_add_x_forwarded_for) passes it on in front.
      expect(client(proxy, '10.9.9.9, 203.0.113.7'), '203.0.113.7');
    });

    test('a chain of named proxies is walked past', () {
      final both = TrustedProxies.parse(['172.30.80.2', '10.0.0.0/8']);
      expect(
        client(proxy, '203.0.113.7, 10.1.2.3', both),
        '203.0.113.7',
      );
    });

    test('a proxy not named stops the walk: it is the client', () {
      expect(
        client(proxy, '203.0.113.7, 198.51.100.50'),
        '198.51.100.50',
      );
    });

    test('an entry that is not an address: the last named proxy answers', () {
      expect(client(proxy, 'evil, 203.0.113.7'), '203.0.113.7');
      expect(client(proxy, '203.0.113.7, not-an-ip'), '172.30.80.2');
      expect(client(proxy, ''), '172.30.80.2');
      expect(client(proxy, null), '172.30.80.2');
    });

    test('every hop named: the leftmost', () {
      final all = TrustedProxies.parse(['172.30.80.0/29', '10.0.0.0/8']);
      expect(client(proxy, '10.0.0.1, 172.30.80.3', all), '10.0.0.1');
    });

    test('several X-Forwarded-For headers, joined by shelf with commas', () {
      expect(client(proxy, '10.9.9.9,203.0.113.7'), '203.0.113.7');
    });

    test('IPv6, bracketed, and with ports', () {
      expect(client(proxy, '2001:db8::7'), '2001:db8::7');
      expect(client(proxy, '[2001:db8::7]:4711'), '2001:db8::7');
      expect(client(proxy, '203.0.113.7:4711'), '203.0.113.7');
    });

    test('an IPv4 proxy reported in IPv6 form still matches', () {
      expect(
        client(InternetAddress('::ffff:172.30.80.2'), '203.0.113.7'),
        '203.0.113.7',
      );
    });
  });

  group('ranges', () {
    test('a CIDR range covers its addresses and no others', () {
      final r = TrustedProxies.parse(['172.30.80.0/29', 'fd00::/8']);
      expect(r.contains(InternetAddress('172.30.80.7')), isTrue);
      expect(r.contains(InternetAddress('172.30.80.8')), isFalse);
      expect(r.contains(InternetAddress('fd12::1')), isTrue);
      expect(r.contains(InternetAddress('fe80::1')), isFalse);
    });

    test('a bad entry is refused, naming it', () {
      for (final bad in ['caddy', '10.0.0.0/33', '10.0.0.0/x', '::1/129']) {
        expect(
          () => TrustedProxies.parse([bad]),
          throwsA(
            isA<FormatException>()
                .having((e) => e.message, 'message', contains(bad)),
          ),
          reason: bad,
        );
      }
    });
  });
}
