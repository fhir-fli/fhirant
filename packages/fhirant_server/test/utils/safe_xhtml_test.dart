// Markup split across string literals: no space belongs between them.
// ignore_for_file: missing_whitespace_between_adjacent_strings

import 'dart:convert';
import 'dart:io';

import 'package:fhirant_server/src/utils/safe_xhtml.dart';
import 'package:test/test.dart';

/// The XHTML a narrative or a rich-text note may hold (Grey 2026-12-26):
/// txt-1 (R4B narrative.html), and nothing that loads from outside the
/// resource (R4B security.html §6.1.0.9), on both sides of each line.
void main() {
  String div(String inner) =>
      '<div xmlns="http://www.w3.org/1999/xhtml">$inner</div>';
  void stores(String xhtml) =>
      expect(xhtmlProblem(xhtml), isNull, reason: xhtml);
  void refuses(String xhtml, String says) =>
      expect(xhtmlProblem(xhtml), contains(says), reason: xhtml);

  group('a note as a narrative-style fragment', () {
    test('keeps the formatting a note needs', () {
      stores(div('<p>BP <b>180/110</b>, <i>headache</i>.</p>'));
      stores(div('<p style="text-decoration: underline">Allergy</p>'));
      stores(div('<p style="text-decoration: line-through">old dose</p>'));
      stores(div('<p style="color: red; font-size: 14pt">Urgent</p>'));
      stores(div('<p class="center">Plan</p>'));
      stores(div('<ul><li>one</li></ul><ol><li>two</li></ol>'));
      stores(
        div('<table><tr><th>Drug</th><td>Dose</td></tr></table>'),
      );
    });

    test('keeps links, to anywhere but a script', () {
      stores(div('<a href="https://www.who.int/publications">WHO</a>'));
      stores(div('<a href="#plan">Plan</a><a name="plan">here</a>'));
      refuses(div('<a href="javascript:alert(1)">x</a>'), 'not allowed');
      refuses(div('<a href=" VBScript:x">x</a>'), 'not allowed');
      refuses(div('<a href="#" target="_blank">x</a>'), '"target"');
    });

    test('refuses active content and what txt-1 leaves out', () {
      refuses(div('<script>alert(1)</script>'), '<script>');
      refuses(div('<p onclick="x()">x</p>'), '"onclick"');
      refuses(div('<iframe src="https://x.example"/>'), '<iframe>');
      refuses(div('<u>x</u>'), '<u>');
      refuses(div('<s>x</s>'), '<s>');
      refuses(div('<form/>'), '<form>');
      refuses('<p xmlns="http://www.w3.org/1999/xhtml">x</p>', 'not <div>');
      refuses('<div>x</div>', 'namespace');
      refuses('<div', 'not XML');
    });

    test('takes images from inside the resource or beside it', () {
      stores(div('<img src="#pic1" alt="wound"/>'));
      stores(div('<img src="data:image/png;base64,iVBORw0KGgo=" alt="x"/>'));
      stores(div('<img src="Binary/scan-1" alt="x"/>'));
      // As HL7's R4 4.0.1 examples write it.
      stores(div('<img src="data: image/png;base64,iVBORw0KGgo=" alt="x"/>'));
      stores(div('<img src="help16.png" alt="x"/>'));
    });

    test('refuses an image from outside, which can track who reads it', () {
      for (final src in [
        'https://tracker.example/p.gif',
        'http://imaging.acme.com/wado/server?x=1',
        '//tracker.example/p.gif',
        'data:text/html,<b>x</b>',
        'data:image/svg+xml;base64,PHN2Zz4=',
        'javascript:x',
        '',
      ]) {
        refuses(div('<img src="$src" alt="x"/>'), 'outside the resource');
      }
      refuses(div('<img alt="no source"/>'), 'outside the resource');
    });

    test('refuses a style that loads from outside', () {
      refuses(
        div('<p style="background: url(https://t.example/p.gif)">x</p>'),
        'outside the resource',
      );
      refuses(
        div('<p style="background:URL( \'//t.example/p\' )">x</p>'),
        'outside the resource',
      );
      refuses(
        div('<p style="background-image: image-set(\'a.png\' 1x)">x</p>'),
        'image-set(',
      );
      refuses(
        div('<p style="width: expression(alert(1))">x</p>'),
        'expression(',
      );
      refuses(div('<p style="@import \'x.css\'">x</p>'), '@import');
      // A CSS escape spells url( without the letters.
      refuses(
        div(r'<p style="background: \75 rl(https://t.example)">x</p>'),
        'CSS escape',
      );
      refuses(div('<p style="background: url(x">x</p>'), 'unclosed');
      // HL7's own generated tables use inline images in their styles.
      stores(
        div('<td style="background-image: url(data:image/png;base64,iVBO)">'
            'x</td>'),
      );
      stores(div('<p style="background: url(\'tbl_bck1.png\')">x</p>'));
    });
  });

  group("the review's ways round (2026-12-26, each fetched or ran in Brave)",
      () {
    test('an address a browser reads differently from RFC 3986', () {
      for (final src in [
        r'\\evil.example/x.png',
        r'/\evil.example/x.png',
        '/&#9;/evil.example/x.png',
        'ht&#10;tps://evil.example/x.png',
        '&#1;//evil.example/x.png',
        ' //evil.example/x.png',
      ]) {
        refuses(div('<img src="$src" alt="x"/>'), 'outside the resource');
      }
    });

    test('a processing instruction before the root', () {
      const pi = '<?xml-stylesheet type="text/css" href="http://evil/x.css"?>';
      refuses('$pi${div('x')}', 'processing instruction');
      refuses(
        '$pi<html xmlns="http://www.w3.org/1999/xhtml"><body>x</body></html>',
        'processing instruction',
      );
      stores('<?xml version="1.0" encoding="UTF-8"?>${div('x')}');
    });

    test('a quoted url() holding a closing bracket', () {
      refuses(
        div('<p style="background:url(\'//evil.example/a)\')">x</p>'),
        'outside the resource',
      );
      refuses(
        div('<p style=\'background:url("https://evil.example/a)")\'>x</p>'),
        'outside the resource',
      );
      refuses(
        div('<p style="background:url(/*x*/https://evil.example/a)">x</p>'),
        'CSS comment',
      );
    });

    test('a script link spelled with a tab, or on an area', () {
      refuses(
        div('<a href="java&#9;script:alert(1)">x</a>'),
        'runs something',
      );
      refuses(
        div('<map name="m"><area href="javascript:alert(1)"/></map>'),
        'runs something',
      );
      refuses(
        div('<a href="data:text/html,&lt;b&gt;">x</a>'),
        'runs something',
      );
      stores(div('<a href="ftp://ftp.ihe.net/x.xml">IHE</a>'));
      stores(
        div('<a href="urn:uuid:0d9e4b17-55aa-4f0c-8e6b-a1c2d3e4f5a6">x</a>'),
      );
      stores(div('<a href="mailto:ward@example.org">ward</a>'));
    });
  });

  group('a note as a whole XHTML document', () {
    String doc(String head, String body, {String doctype = ''}) =>
        '$doctype<html xmlns="http://www.w3.org/1999/xhtml" lang="en">'
        '$head<body>$body</body></html>';

    test('is stored as US Core publishes one', () {
      final report = jsonDecode(
        File('test/fixtures/us-core-DiagnosticReport-chest-xray-report.json')
            .readAsStringSync(),
      ) as Map<String, dynamic>;
      final form = (report['presentedForm'] as List).single as Map;
      expect(form['contentType'], 'application/xhtml');
      final xhtml = utf8.decode(base64.decode(form['data'] as String));
      expect(xhtml, startsWith('<!DOCTYPE html PUBLIC'));
      stores(xhtml);
    });

    test('holds only a title in its head', () {
      stores(doc('<head><title>Note</title></head>', '<p>x</p>'));
      stores(doc('', '<p>x</p>'));
      refuses(doc('<head><script>x()</script></head>', '<p>x</p>'), '<script>');
      refuses(
        doc('<head><link rel="stylesheet" href="https://x"/></head>', 'x'),
        '<link>',
      );
      refuses(
        doc('<head><meta http-equiv="refresh" content="0"/></head>', 'x'),
        '<meta>',
      );
      refuses(
        doc('<head><title><b>x</b></title></head>', 'x'),
        'more than text',
      );
    });

    test('holds its body to the narrative rules', () {
      refuses(doc('', '<script>x()</script>'), '<script>');
      refuses(doc('', '<p onclick="x()">x</p>'), '"onclick"');
      refuses(doc('', '<img src="https://t.example/p.gif"/>'), 'outside');
      refuses(
        '<html xmlns="http://www.w3.org/1999/xhtml"><body onload="x()">'
            'x</body></html>',
        '"onload"',
      );
      refuses(
        '<html xmlns="http://www.w3.org/1999/xhtml" onload="x()">'
            '<body>x</body></html>',
        '"onload"',
      );
      refuses(
        '<html xmlns="http://www.w3.org/1999/xhtml"><body>x</body>'
            '<body>y</body></html>',
        'not an optional <head>',
      );
    });

    test('names its DTD but declares nothing in it', () {
      stores(
        doc(
          '',
          'x',
          doctype: '<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN" '
              '"DTD/xhtml1-strict.dtd">',
        ),
      );
      refuses(
        doc(
          '',
          'x',
          doctype: '<!DOCTYPE html [<!ENTITY a "aaaaaaaaaa">]>',
        ),
        'declares content',
      );
    });

    test('is XHTML, not another kind of XML', () {
      refuses('<note xmlns="urn:x">x</note>', 'not <div> or <html>');
      refuses('<html><body>x</body></html>', 'namespace');
    });
  });

  test('a narrative is a fragment, never a whole document', () {
    expect(
      xhtmlProblem(
        '<html xmlns="http://www.w3.org/1999/xhtml"><body>x</body></html>',
        narrative: true,
      ),
      contains('not <div>'),
    );
  });
}
