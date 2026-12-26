// Markup split across string literals: no space belongs between them.
// ignore_for_file: missing_whitespace_between_adjacent_strings

import 'dart:convert';
import 'dart:typed_data';

import 'package:fhirant_server/src/utils/file_type.dart';
import 'package:test/test.dart';

import 'image_fixtures.dart';

/// Each listed type against bytes that are it and bytes that are not
/// (patterns: WHATWG MIME Sniffing §6.1, §6.2, §7.1, read 2026-10-21; JWS:
/// RFC 7515 §7.1).
void main() {
  Uint8List bytes(List<int> b) => Uint8List.fromList(b);
  Uint8List text(String s) => Uint8List.fromList(utf8.encode(s));
  final pdf = text('%PDF-1.4\n');
  // Whole images (image_fixtures.dart): the pixel limit reads each size
  // from its header, so the first bytes alone are refused.
  final png = png1x1;
  final jpeg = jpeg1x1;
  final gif87 = gif87a1x1;
  final gif89 = gif89a1x1;
  final id3 = text('ID3\u0004');
  // Frame sync, MPEG-1 layer III, 128 kbit/s, 44.1 kHz.
  final mp3Frame = bytes([0xFF, 0xFB, 0x90, 0x00]);

  void accepts(String? type, Uint8List b) =>
      expect(fileTypeRefusal(type, b), isNull, reason: '$type');
  void refuses(String? type, Uint8List b, String says) =>
      expect(fileTypeRefusal(type, b), contains(says), reason: '$type');

  test('each binary type passes its own bytes and refuses another', () {
    final samples = {
      'application/pdf': pdf,
      'image/png': png,
      'image/jpeg': jpeg,
      'image/gif': gif89,
      'audio/mpeg': id3,
    };
    for (final MapEntry(key: type, value: own) in samples.entries) {
      accepts(type, own);
      for (final MapEntry(key: other, value: b) in samples.entries) {
        if (other != type) refuses(type, b, 'is not $type');
      }
    }
    accepts('image/gif', gif87);
    accepts('audio/mpeg', mp3Frame);
  });

  test('a signature cut short or one byte off is refused', () {
    refuses('image/jpeg', mp3Frame, 'is not'); // FF, then not D8 FF
    refuses('image/jpeg', bytes([0xFF, 0xD8]), 'is not');
    refuses('image/png', Uint8List.sublistView(png, 0, 7), 'is not');
    refuses('image/gif', text('GIF88a'), 'is not');
    refuses('application/pdf', text('%PDF'), 'is not');
    refuses('audio/mpeg', text('ID'), 'is not');
  });

  test('an image larger than maxImagePixels is refused, one under it kept', () {
    // Pillow's MAX_IMAGE_PIXELS (file_type.dart); the fixtures' sizes are
    // read back by Pillow (make_fixtures.py).
    expect(maxImagePixels, 89478485);
    for (final (type, over, under) in [
      ('image/png', pngOver, pngUnder),
      ('image/jpeg', jpegOver, jpegUnder),
      ('image/gif', gifOver, gifUnder),
    ]) {
      refuses(type, over, '9459 x 9460 $type image, 89482140 pixels');
      accepts(type, under);
      // Undeclared, the bytes' own type is checked the same way.
      refuses(null, over, '89482140 pixels');
      accepts(null, under);
    }
  });

  test("a GIF's frame larger than its screen is measured too", () {
    refuses('image/gif', gifFrameOver, '89482140 pixels');
  });

  test('an image whose header gives no size is refused', () {
    // The signatures alone: right type, no size to read.
    refuses(
      'image/png',
      bytes([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0]),
      'its size could not be read',
    );
    refuses(
      'image/jpeg',
      bytes([0xFF, 0xD8, 0xFF, 0xE0, 0, 0x10]),
      'its size could not be read',
    );
    refuses('image/gif', text('GIF89a'), 'its size could not be read');
    // PNG 11.2.1: "Zero is an invalid value."
    final zero = Uint8List.fromList(png1x1)..setRange(16, 20, [0, 0, 0, 0]);
    refuses('image/png', zero, 'its size could not be read');
  });

  test('an MPEG frame that is not layer III, or uses a reserved rate', () {
    refuses('audio/mpeg', bytes([0xFF, 0xFD, 0x90, 0x00]), 'is not'); // II
    refuses('audio/mpeg', bytes([0xFF, 0xFB, 0xF0, 0x00]), 'is not'); // rate
    refuses('audio/mpeg', bytes([0xFF, 0xFB, 0x9C, 0x00]), 'is not'); // freq
  });

  test('text is UTF-8 with no binary data byte, and not a page', () {
    accepts('text/plain', text('Seen today. Température 38,2 °C.'));
    accepts('text/cql', text("library Example version '1.0'"));
    refuses('text/plain', bytes([0x61, 0x00, 0x62]), 'is not text/plain');
    refuses('text/plain', bytes([0xC3, 0x28]), 'is not text/plain');
    refuses('text/plain', text('\n\t<!DOCTYPE html>'), 'is not text/plain');
    refuses('text/plain', text('<p>Seen today</p>'), 'is not text/plain');
    refuses('text/plain', text('<!-- x -->'), 'is not text/plain');
    // "<PRE" is no row of §7.1's table, so text that starts with it stays
    // text.
    accepts('text/plain', text('<PRE>x'));
  });

  test('JSON and XML types parse', () {
    accepts('application/json', text('{"a": 1}'));
    accepts('application/json-patch+json', text('[]'));
    accepts('application/elm+json', text('{"library": {}}'));
    refuses('application/json', text('{"a": '), 'is not application/json');
    accepts('application/xml', text('<?xml version="1.0"?><a/>'));
    accepts('application/elm+xml', text('<library/>'));
    accepts('application/signature+xml', text('<Signature/>'));
    refuses('application/xml', text('<a>'), 'is not application/xml');
  });

  test('application/jose is a JWS in compact form', () {
    accepts('application/jose', text('eyJhbGciOiJFUzI1NiJ9.e30.c2ln'));
    accepts('application/jose', text('eyJhbGciOiJFUzI1NiJ9..c2ln'));
    refuses('application/jose', text('{"payload": "e30"}'), 'is not');
    refuses('application/jose', text('a.b'), 'is not');
  });

  test('message/mls is an MLSMessage: version mls10, a registered kind', () {
    // RFC 9420 §6 (rfc9420.txt, read 2026-11-02): MLSMessage opens with
    // ProtocolVersion (uint16, mls10 = 1) and WireFormat (uint16); IANA "MLS
    // Wire Formats" (mls-wire-formats.csv, read 2026-11-02) registers 1-5.
    // The first bytes are those of real messages from openmls 3.2.1.
    for (final kind in [1, 2, 3, 4, 5]) {
      accepts('message/mls', bytes([0x00, 0x01, 0x00, kind, 0x10, 0xAF]));
    }
    // §17.10: the optional version parameter; the protocol's own wins.
    accepts('message/mls; version=1.0', bytes([0, 1, 0, 2, 0x10]));
    refuses('message/mls', bytes([0, 2, 0, 2, 0x10]), 'is not message/mls');
    refuses('message/mls', bytes([0, 0, 0, 2, 0x10]), 'is not message/mls');
    for (final kind in [0x0000, 0x0006, 0xEFFF, 0xF000, 0xFFFF]) {
      refuses(
        'message/mls',
        bytes([0, 1, kind >> 8, kind & 0xFF, 0x10]),
        'is not message/mls',
      );
    }
    // A header with no message after it, and one cut short.
    refuses('message/mls', bytes([0, 1, 0, 1]), 'is not message/mls');
    refuses('message/mls', bytes([0, 1, 0]), 'is not message/mls');
    refuses('message/mls', text('hello'), 'is not message/mls');
    refuses('message/mls', pdf, 'is not message/mls');
  });

  test('the declared type is read as a media type', () {
    accepts('Image/PNG', png);
    accepts(' image/png ; name="scan.png"', png);
    accepts('text/plain; charset="utf-8"', text('x'));
    accepts('text/plain; charset=US-ASCII', text('x'));
    refuses('text/plain; charset=windows-1252', text('x'), 'only as UTF-8');
    refuses('png', png, 'which this server does not store');
    refuses('', png, 'which this server does not store');
  });

  test('types not on the list are refused, whatever the bytes', () {
    for (final type in const [
      'text/html',
      'image/svg+xml',
      'application/zip',
      'application/octet-stream',
      'application/msword',
      'image/jpg',
      'application/dicom',
    ]) {
      refuses(type, text('x'), 'which this server does not store');
    }
  });

  test('XHTML is stored when it keeps to the narrative rules', () {
    // Grey 2026-12-26 (rich-text notes); the rules are safe_xhtml.dart's.
    const safe = '<div xmlns="http://www.w3.org/1999/xhtml"><b>x</b></div>';
    const script =
        '<div xmlns="http://www.w3.org/1999/xhtml"><script>x</script></div>';
    for (final type in const [
      'application/xhtml+xml',
      'application/xhtml',
      'application/xhtml+xml; charset=utf-8',
    ]) {
      accepts(type, text(safe));
      refuses(type, text(script), 'is XHTML this server does not store');
      refuses(type, text('x'), 'not XML');
    }
    refuses('application/xhtml+xml; charset=iso-8859-1', text(safe), 'UTF-8');
    refuses('application/xhtml+xml', bytes([0x3C, 0x00]), 'is not');
    // Markup a browser draws is stored only as XHTML, under its rules
    // (review 2026-12-26: a script ran from application/xml).
    const page = '<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/'
        'xhtml"><body><script>x()</script></body></html>';
    for (final type in const [
      'application/xml',
      'application/elm+xml',
      'application/signature+xml',
      null,
    ]) {
      refuses(type, text(page), 'stores only as application/xhtml+xml');
    }
    refuses(
      'application/xml',
      text('<svg xmlns="http://www.w3.org/2000/svg"><script>x</script></svg>'),
      'stores only as application/xhtml+xml',
    );
    refuses(
      'application/xml',
      text('<?xml-stylesheet href="https://x/y.xsl"?><a/>'),
      'processing instruction',
    );
    accepts('application/xml', text('<?xml version="1.0"?><library/>'));
    // HTML stays off the list: it is not XML, and can carry script.
    refuses('text/html', text(safe), 'which this server does not store');
  });

  test('an undeclared file is judged by what its bytes show', () {
    accepts(null, pdf);
    accepts(null, png);
    accepts(null, text('a note'));
    accepts(null, text('  <?xml version="1.0"?><a/>'));
    refuses(null, text('<?xml version="1.0"?><a>'), 'is not application/xml');
    refuses(null, text('<html>'), 'declares no type');
    refuses(null, bytes([0x50, 0x4B, 0x03, 0x04, 0x00]), 'declares no type');
  });
}
