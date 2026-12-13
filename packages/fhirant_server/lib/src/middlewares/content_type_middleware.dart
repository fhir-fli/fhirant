import 'dart:convert';

import 'package:fhirant_server/src/auth/request_authorization.dart'
    show outcomeResponse;
import 'package:shelf/shelf.dart';

/// Refuses, 400, a request body that cannot be read as text the way the
/// handlers read it:
///
/// - a Content-Type header that is not a media type, and
/// - a body that shelf would decode as UTF-8 and that is not UTF-8.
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
/// shelf decodes as UTF-8 when the header names no charset, names utf-8,
/// names one it does not know, or is absent; only then is the body checked.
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
      if ((encoding ?? utf8).name != utf8.name ||
          unread.contains(request.url.path)) {
        return inner(request);
      }
      final bytes = [
        for (final chunk in await request.read().toList()) ...chunk,
      ];
      try {
        utf8.decode(bytes);
      } on FormatException {
        return _refuse(request, 'The request body is not UTF-8.');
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
