import 'dart:convert';

import 'package:fhirant_server/src/auth/request_authorization.dart'
    show outcomeResponse;
import 'package:shelf/shelf.dart';

/// Refuses, 400, a request body that cannot be read as text the way the
/// handlers read it:
///
/// - a Content-Type header that is not a media type, and
/// - a body that does not decode in the charset shelf will decode it in
///   (UTF-8 when the header names none or one shelf does not know).
///
/// Every handler reads its body as text, with `Request.readAsString`, but
/// `$restore`, which streams a backup file to disk (checked 2026-12-12:
/// no other `read()` or `readAsBytes` in lib/). Its body, and that of `ws`
/// (a WebSocket upgrade the handler takes over), are not read here; their
/// header is checked like any other. GET bodies are read: `GET /$fhirpath`
/// reads one. shelf parses the header and
/// decodes the body there, and throws a FormatException when either fails.
/// A handler whose one catch covered everything then answered 500. The
/// server fuzz target (test/fuzz/server_request_fuzz.dart, 2026-12-12)
/// found `POST /auth/token` doing so for both; for a body that is not
/// UTF-8, 28 routes did (every_route_refuses_a_garbled_body_test.dart).
/// Refusing here closes that for every route, whatever each handler
/// catches.
///
/// The body is decoded here exactly as `readAsString` will decode it. A
/// first version checked only UTF-8 bodies, and `charset=us-ascii` with a
/// byte above 0x7F still reached a handler and a 500 (review of PR #173).
/// A body larger than the server accepts was refused before this runs
/// (bodyLimitMiddleware), so reading it whole costs no more than the
/// handler's own read.
///
/// RFC 9110 (rfc-editor.org text, read 2026-12-12, verbatim): §8.3
/// "Content-Type = media-type"; §15.5.1, 400 is for "something that is
/// perceived to be a client error (e.g., malformed request syntax, invalid
/// request message framing, or deceptive request routing)". The OAuth
/// routes under /auth/ answer in RFC 6749 §5.2's shape, "invalid_request",
/// as their handlers do.
Middleware contentTypeMiddleware({
  Set<String> unread = const {r'$restore', 'ws'},
}) {
  return (Handler inner) {
    return (Request request) async {
      Encoding? encoding;
      try {
        encoding = request.encoding;
      } on FormatException {
        return _refuse(
          request,
          'The Content-Type header is not a media type (RFC 9110 section '
          '8.3).',
        );
      }
      if (unread.contains(request.url.path)) return inner(request);
      final bytes = [
        for (final chunk in await request.read().toList()) ...chunk,
      ];
      final charset = encoding ?? utf8;
      try {
        charset.decode(bytes);
      } on FormatException {
        return _refuse(
          request,
          'The request body is not ${charset.name}, as its Content-Type '
          'says (or, naming no charset, as UTF-8).',
        );
      }
      return inner(request.change(body: Stream<List<int>>.value(bytes)));
    };
  };
}

Response _refuse(Request request, String why) {
  if (request.url.path.startsWith('auth/')) {
    return Response(
      400,
      body: jsonEncode({'error': 'invalid_request', 'error_description': why}),
      headers: {'content-type': 'application/json'},
    );
  }
  return outcomeResponse(400, 'invalid', why);
}
