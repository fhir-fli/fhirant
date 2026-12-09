import 'dart:io';

import 'package:fhirant_server/src/middlewares/client_address.dart';
import 'package:shelf/shelf.dart';

/// The `Strict-Transport-Security` value: two years, this host and its
/// subdomains. OWASP HTTP Headers Cheat Sheet, "Strict-Transport-Security
/// (HSTS)", Recommendation (read 2026-12-09):
/// `max-age=63072000; includeSubDomains; preload`. `preload` is left out:
/// it asks to be built into browsers, which the domain's owner requests at
/// hstspreload.org, not this server.
const hstsValue = 'max-age=63072000; includeSubDomains';

/// Adds [hstsValue] to every response that went out over TLS, so a browser
/// that once reached this server never sends it anything in the clear
/// again (RFC 6797).
///
/// RFC 6797 §7.2: "An HSTS Host MUST NOT include the STS header field in
/// HTTP responses conveyed over non-secure transport." A response is over
/// TLS when this server serves TLS itself ([servesTls]), or when the
/// connection came from a proxy in [proxies] and that proxy says the
/// client reached it over https (`X-Forwarded-Proto`). The header is not
/// believed from anyone else: dart:io takes the request's scheme from it
/// whoever sent it.
///
/// A browser keeps nothing for a server reached by an IP address
/// (RFC 6797 §8.1.1), so a phone reached that way is unaffected.
Middleware hstsMiddleware({
  required bool Function() servesTls,
  required TrustedProxies proxies,
}) =>
    (inner) => (request) async {
          final response = await inner(request);
          final overTls = arrivedOverTls(
            request,
            servesTls: servesTls(),
            proxies: proxies,
          );
          if (!overTls) return response;
          return response
              .change(headers: {'strict-transport-security': hstsValue});
        };

/// Whether [request] reached this server, or the trusted proxy in front of
/// it, over TLS.
bool arrivedOverTls(
  Request request, {
  required bool servesTls,
  required TrustedProxies proxies,
}) {
  if (servesTls) return true;
  if (proxies.isEmpty) return false;
  final info = request.context['shelf.io.connection_info'];
  if (info is! HttpConnectionInfo || !proxies.contains(info.remoteAddress)) {
    return false;
  }
  // The proxy nearest this server writes the last value.
  final proto = request.headers['x-forwarded-proto'];
  return proto != null && proto.split(',').last.trim().toLowerCase() == 'https';
}
