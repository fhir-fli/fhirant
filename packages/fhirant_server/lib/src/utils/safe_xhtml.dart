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
///   in 374 narratives in 191 of the 3,022 R4B examples, counted
///   2026-12-26). A browser reads an address by the WHATWG URL Standard,
///   not RFC 3986 (read 2026-12-26): it will "Remove any leading and
///   trailing C0 control or space" and "Remove all ASCII tab or newline",
///   and reads a backslash as a slash ("if url is special and c is U+005C
///   (\) ... set state to relative slash state"), so `\\host/x` and
///   `/&#9;/host/x` reach another server (review 2026-12-26, measured in
///   Brave). So a relative address here is held to plain path characters,
///   with no colon, backslash, space or control character, and does not
///   begin `//`;
/// - no reference out of the resource in a style attribute. security.html
///   §6.1.0.9: "external references could still be included in CSS, and
///   removing/preventing these are outside the scope of schemas and
///   reference implementations". A `url(` must name what an image's
///   source may name (below); refused are the other CSS functions that
///   load an image (`image(`, `image-set(`, `cross-fade(`, `element(`),
///   IE's `expression(`, `@import`, any backslash, with which a CSS
///   escape spells any of them, and any CSS comment (`/*`), which can
///   split one;
/// - no processing instruction anywhere: `<?xml-stylesheet?>` before the
///   root loads a stylesheet, or an XSL transform that writes script, from
///   wherever it names (review 2026-12-26, measured in Brave). The XML
///   declaration is not one;
/// - no link that runs something: `href` on any element (`a`, and `area`
///   in a `map`) may not be a `javascript:`, `vbscript:` or `data:` URL,
///   read as a browser reads it (above). Every other link stays, to any
///   site (HL7's examples link to ftp:, urn:uuid: and http pages); a link
///   loads nothing until someone follows it. txt-1's own check catches
///   `javascript:` only on `a` and only when spelled plainly;
///   `java&#9;script:` and `<area href>` ran script on a click (review
///   2026-12-26, measured in Brave).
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
  for (final node in document.descendants) {
    if (node is XmlProcessing) {
      return 'it holds the processing instruction <?${node.target}?>, '
          'which can load from outside the resource';
    }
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
    for (final a in e.attributes) {
      if (a.name.local == 'href' && !_linkTarget(a.value)) {
        return 'a link on <${e.name.local}> goes to "${a.value}", which '
            'runs something when it is followed';
      }
    }
    final style = e.getAttribute('style');
    if (style != null) {
      final bare = style.replaceAll(RegExp(r'\s'), '');
      final compact = bare.toLowerCase();
      if (compact.contains(r'\')) {
        return 'a style on <${e.name.local}> holds a CSS escape';
      }
      if (compact.contains('/*')) {
        return 'a style on <${e.name.local}> holds a CSS comment';
      }
      for (final f in _loadingCss) {
        if (compact.contains(f)) {
          return 'a style on <${e.name.local}> holds "$f", which can load '
              'something from outside the resource';
        }
      }
      // url(...) to an image inside the resource or beside it, as for an
      // image's source: HL7's generated tables use url(data:image/png...)
      // in 371 narratives in 188 of the 3,022 R4B examples (counted
      // 2026-12-26). A quoted target ends at its closing quote, not at the
      // first ")" (which a quoted address may hold).
      for (final m in _urlStart.allMatches(style)) {
        final target = _urlTarget(style, m.end);
        if (target == null) {
          return 'a style on <${e.name.local}> has an unclosed url(';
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

/// `url(` in a style, any case, with no space inside the token (CSS
/// reads `url (` as no function at all).
final _urlStart = RegExp(r'url\(', caseSensitive: false);

/// The target of the `url(` ending at [from] in [style], or null when it
/// is not closed.
String? _urlTarget(String style, int from) {
  var i = from;
  while (i < style.length && _cssSpace(style[i])) {
    i++;
  }
  if (i < style.length && (style[i] == '"' || style[i] == "'")) {
    final end = style.indexOf(style[i], i + 1);
    if (end < 0) return null;
    var after = end + 1;
    while (after < style.length && _cssSpace(style[after])) {
      after++;
    }
    if (after >= style.length || style[after] != ')') return null;
    return style.substring(i + 1, end);
  }
  final end = style.indexOf(')', i);
  return end < 0 ? null : style.substring(i, end).trim();
}

bool _cssSpace(String c) =>
    c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f';

/// A contained resource by its id: R4B datatypes.html, id, `[A-Za-z0-9\-\.]
/// {1,64}`.
final _localId = RegExp(r'^#[A-Za-z0-9\-.]{1,64}$');

/// A relative address a browser cannot read as another server's: plain path
/// characters, an optional leading `/` but never `//`, no colon (so no
/// scheme), backslash, space or control character.
final _relative =
    RegExp(r"^/?[A-Za-z0-9_.~%!$&'()*+,;=@-][A-Za-z0-9_.~%!$&'()*+,;=@/?#-]*$");

bool _insideSource(String src) =>
    _localId.hasMatch(src) ||
    _dataImage.hasMatch(src) ||
    _relative.hasMatch(src);

/// The schemes whose link runs something in the page or as a page: script
/// (`javascript:`, `vbscript:`, which txt-1's checker refuses) and `data:`,
/// a document carried in the link itself.
const _activeSchemes = {'javascript', 'vbscript', 'data'};

/// Whether [href] may stay, read as a browser reads it: the WHATWG URL
/// Standard's leading and trailing C0 control or space removed, and every
/// tab and newline, before its scheme is read.
bool _linkTarget(String href) {
  var s = href.replaceAll(RegExp('[\t\n\r]'), '');
  s = s.replaceAll(RegExp('^[\x00-\x20]+|[\x00-\x20]+\$'), '');
  final scheme = _scheme.firstMatch(s);
  if (scheme == null) return true;
  return !_activeSchemes.contains(s.substring(0, scheme.end - 1).toLowerCase());
}
