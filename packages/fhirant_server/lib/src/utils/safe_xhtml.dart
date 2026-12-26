import 'package:fhir_r4/fhir_r4.dart' show FhirXhtml;
import 'package:xml/xml.dart';

/// Whether XHTML may be stored here: a narrative (`Narrative.div`) or an
/// `application/xhtml+xml` file such as a rich-text note (Grey 2026-12-26,
/// replacing his 2026-10-21 rule that refused every HTML and XHTML file).
/// A refusal, never a cleaning: changing a note's markup would change the
/// record.
///
/// The rules:
/// - txt-1, as HL7's validator applies it (`FhirXhtml.narrativeProblems`):
///   R4B narrative.html (read 2026-12-26), "The XHTML content SHALL NOT
///   contain a head, a body element, external stylesheet references,
///   deprecated elements, scripts, forms, base/link/xlink, frames,
///   iframes, objects or event related attributes (e.g. onClick)";
/// - no image from outside the resource. R4B security.html §6.1.0.9 (read
///   2026-12-26): "the inclusion of an external reference to an image can
///   allow the server that hosts the image to track when the resource is
///   displayed", and "Ensure that any external references to images ...
///   do not cause the display software to leak sensitive information in
///   headers". narrative.html §2.4.0.2-3 (read 2026-12-26): an image is
///   a contained Media or Binary by its id (`#pic1`), or "embedded as a
///   data: url". An `img src` may be `#id`, a `data:` URL of an image type
///   this server stores, or a relative reference with no host (RFC 3986
///   §4.2, read 2026-12-26: `relative-part` without the `"//" authority`
///   form, which "is termed a network-path reference"), read from wherever
///   the resource itself was. HL7's own definitions use one (`help16.png`,
///   in 374 of the 3,022 R4B examples; tool/narrative_census_2026-12-26);
/// - no reference out of the resource in a style attribute. security.html
///   §6.1.0.9: "external references could still be included in CSS, and
///   removing/preventing these are outside the scope of schemas and
///   reference implementations". A `url(` must name what an image's
///   source may name (below); refused are the other CSS functions that
///   load an image (`image(`, `image-set(`, `cross-fade(`, `element(`),
///   IE's `expression(`, `@import`, and any backslash, with which a CSS
///   escape spells any of them.
///
/// A file may be a narrative-style fragment (a `div` in the XHTML
/// namespace), which Scarab writes, or a whole XHTML document, as US Core's
/// chest X-ray report carries (DiagnosticReport-chest-xray-report.json,
/// US Core 3.0.0 to 9.0.0: a DOCTYPE, `html`, `head` with a `title`, and
/// `body`). In a document the DOCTYPE may name its DTD but declare nothing
/// itself (no internal subset, so no entity), the head holds only a title,
/// and the body is held to the narrative rules.
///
/// Returns the first problem, or null.
String? xhtmlProblem(String xhtml, {bool narrative = false}) {
  final XmlDocument document;
  try {
    document = XmlDocument.parse(xhtml);
  } on XmlException catch (e) {
    return 'it is not XML: ${e.message}';
  }
  final root = document.rootElement;
  if (narrative || root.name.local == 'div') {
    final problems = FhirXhtml.narrativeProblems(xhtml, requireContent: false);
    if (problems.isNotEmpty) return problems.first;
    return _outsideReference(root);
  }
  return _documentProblem(document);
}

const _xhtmlNamespace = 'http://www.w3.org/1999/xhtml';

String? _documentProblem(XmlDocument document) {
  for (final node in document.children) {
    if (node is XmlDoctype && node.internalSubset != null) {
      return 'its DOCTYPE declares content of its own';
    }
  }
  final html = document.rootElement;
  if (html.name.local != 'html') {
    return 'the root element is <${html.name.local}>, not <div> or <html>';
  }
  if (html.getAttribute('xmlns') != _xhtmlNamespace) {
    return 'the namespace is not $_xhtmlNamespace';
  }
  for (final a in html.attributes) {
    final name = a.name.qualified;
    if (!const {'xmlns', 'lang', 'xml:lang', 'dir'}.contains(name)) {
      return 'attribute "$name" is not allowed on <html>';
    }
  }
  final parts = html.childElements.toList();
  final names = [for (final e in parts) e.name.local];
  if (!(names.length == 2 && names[0] == 'head' && names[1] == 'body') &&
      !(names.length == 1 && names[0] == 'body')) {
    return '<html> holds ${names.map((n) => '<$n>').join(', ')}, not an '
        'optional <head> and a <body>';
  }
  if (names.first == 'head') {
    final head = parts.first;
    if (head.attributes.isNotEmpty) return '<head> has attributes';
    for (final e in head.childElements) {
      if (e.name.local != 'title') {
        return 'element <${e.name.local}> is not allowed in <head>';
      }
      if (e.attributes.isNotEmpty || e.childElements.isNotEmpty) {
        return '<title> holds more than text';
      }
    }
  }
  final body = parts.last;
  // The body, as a narrative: its attributes and content to the same rules.
  final attributes = [for (final a in body.attributes) ' ${a.toXmlString()}'];
  final div = '<div xmlns="$_xhtmlNamespace"${attributes.join()}>'
      '${body.innerXml}</div>';
  final problems = FhirXhtml.narrativeProblems(div, requireContent: false);
  if (problems.isNotEmpty) return problems.first.replaceAll('<div>', '<body>');
  return _outsideReference(html);
}

/// The first image or style reference out of the resource in [root].
String? _outsideReference(XmlElement root) {
  for (final e in [root, ...root.descendantElements]) {
    final style = e.getAttribute('style');
    if (style != null) {
      final bare = style.replaceAll(RegExp(r'\s'), '');
      final compact = bare.toLowerCase();
      if (compact.contains(r'\')) {
        return 'a style on <${e.name.local}> holds a CSS escape';
      }
      for (final f in _loadingCss) {
        if (compact.contains(f)) {
          return 'a style on <${e.name.local}> holds "$f", which can load '
              'something from outside the resource';
        }
      }
      // url(...) to an image inside the resource or beside it, as for an
      // image's source: HL7's generated tables use url(data:image/png...)
      // in 374 of the 3,022 R4B examples (tool/narrative_census_2026-12-26).
      for (var at = compact.indexOf('url(');
          at >= 0;
          at = compact.indexOf('url(', at + 4)) {
        final close = bare.indexOf(')', at);
        if (close < 0) {
          return 'a style on <${e.name.local}> has an unclosed url(';
        }
        var target = bare.substring(at + 4, close);
        if (target.length >= 2 &&
            (target.startsWith('"') || target.startsWith("'")) &&
            target.endsWith(target[0])) {
          target = target.substring(1, target.length - 1);
        }
        if (!_insideSource(target)) {
          return 'a style on <${e.name.local}> loads "$target", outside the '
              'resource';
        }
      }
    }
    if (e.name.local == 'img') {
      final src = e.getAttribute('src');
      if (src == null || !_insideSource(src.trim())) {
        return 'an image\'s source "$src" is outside the resource: use '
            '#id of a contained Binary or Media, a data: URL, or a relative '
            'address';
      }
    }
  }
  return null;
}

const _loadingCss = [
  'image(',
  'image-set(',
  'cross-fade(',
  'element(',
  'expression(',
  '@import',
];

/// A data: URL of an image type this server stores. The WHATWG Fetch
/// Standard's data: URL processor (read 2026-12-26) strips leading spaces
/// from the type ("Strip leading and trailing ASCII whitespace from
/// mimeType"), and HL7's R4 4.0.1 examples write `data: image/png` (380
/// narratives; tool/narrative_census_2026-12-26). A data: URL is never
/// fetched from anywhere.
final _dataImage = RegExp(
  '^data: *image/(png|jpeg|gif)(;[^,]*)?,',
  caseSensitive: false,
);

/// RFC 3986 §3.1 (read 2026-12-26): `scheme = ALPHA *( ALPHA / DIGIT /
/// "+" / "-" / "." )`, then `:`.
final _scheme = RegExp(r'^[A-Za-z][A-Za-z0-9+.\-]*:');

bool _insideSource(String src) =>
    (src.startsWith('#') && src.length > 1) ||
    _dataImage.hasMatch(src) ||
    (src.isNotEmpty && !src.startsWith('//') && !_scheme.hasMatch(src));
