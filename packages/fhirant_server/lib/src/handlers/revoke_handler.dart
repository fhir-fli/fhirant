import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/utils/form_urlencoded.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:fhirant_server/src/utils/token_hasher.dart';
import 'package:shelf/shelf.dart';

/// Handler for POST /auth/revoke (RFC 7009 token revocation).
///
/// Accepts `token` in JSON or form-encoded body. Always returns 200 per
/// RFC 7009 (the server MUST respond with 200 even for invalid tokens).
/// Returns 400 only when the `token` field is completely missing.
///
/// Only a token this server signed is written to `revoked_tokens`: the
/// endpoint is public, and it used to store a row for any string, so a
/// caller could grow the table without bound (REVIEW-2026-09-08 row 17).
/// A string that does not verify is answered 200 all the same, as RFC 7009
/// asks, and nothing is stored.
///
/// Revoking a token also ends its person's live updates on its phone
/// ([LiveUpdates.signedOut]): this is the revocation endpoint the server
/// advertises, so an app signing out may use it rather than
/// `/auth/logout` (review 5).
Future<Response> revokeHandler(
  Request request,
  FhirAntDb dbInterface,
  JwtService jwtService, {
  LiveUpdates? live,
}) async {
  try {
    final body = ClientFields(await _parseBody(request));

    final token = body.string('token');
    if (body.problem case final problem?) return _invalidRequest(problem);
    if (token == null || token.isEmpty) {
      return Response(
        400,
        body: jsonEncode({
          'error': 'invalid_request',
          'error_description': 'token parameter is required',
        }),
        headers: {'Content-Type': 'application/json'},
      );
    }

    final claims = jwtService.verifyToken(token);
    if (claims != null) {
      final tokenHash = TokenHasher.hash(token);
      final expiresAt = _extractExpiresAt(token);
      await dbInterface.revokeToken(tokenHash, expiresAt);
      await live?.signedOut(claims);
    }

    return Response.ok(
      jsonEncode({'status': 'revoked'}),
      headers: {'Content-Type': 'application/json'},
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Revocation failed', e, stackTrace);
    return Response.internalServerError(
      body: jsonEncode({
        'error': 'server_error',
        'error_description': 'Revocation failed',
      }),
    );
  }
}

/// Handler for POST /auth/logout.
///
/// Revokes the Bearer token from the Authorization header and optionally
/// a `refresh_token` from the request body, and ends that person's live
/// updates on that phone ([LiveUpdates.signedOut]): a binding names the
/// session that asked for it, which a refresh since may have replaced
/// (review 3, 2026-12-21: such a socket stayed open up to its hour).
Future<Response> logoutHandler(
  Request request,
  FhirAntDb dbInterface,
  JwtService jwtService, {
  LiveUpdates? live,
}) async {
  try {
    // Revoke the access token from the Authorization header
    final authHeader = request.headers['authorization'];
    if (authHeader != null && authHeader.startsWith('Bearer ')) {
      final accessToken = authHeader.substring(7);
      final claims = jwtService.verifyToken(accessToken);
      if (claims != null) {
        final tokenHash = TokenHasher.hash(accessToken);
        final expiresAt = _extractExpiresAt(accessToken);
        await dbInterface.revokeToken(tokenHash, expiresAt);
        await live?.signedOut(claims);
      }
    }

    // Optionally revoke a refresh token from the body
    final bodyStr = await request.readAsString();
    if (bodyStr.isNotEmpty) {
      final body = ClientFields(_tryParseBody(bodyStr));
      final refreshToken = body.string('refresh_token');
      if (body.problem case final problem?) return _invalidRequest(problem);
      final refreshClaims = refreshToken == null || refreshToken.isEmpty
          ? null
          : jwtService.verifyToken(refreshToken);
      if (refreshClaims != null) {
        final refreshHash = TokenHasher.hash(refreshToken!);
        final expiresAt = _extractExpiresAt(refreshToken);
        await dbInterface.revokeToken(refreshHash, expiresAt);
        // A sign-out whose access token has run out still ends the live
        // updates, by the refresh token's person and phone (review 4).
        await live?.signedOut(refreshClaims);
      }
    }

    return Response.ok(
      jsonEncode({'status': 'logged_out'}),
      headers: {'Content-Type': 'application/json'},
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Logout failed', e, stackTrace);
    return Response.internalServerError(
      body: jsonEncode({
        'error': 'server_error',
        'error_description': 'Logout failed',
      }),
    );
  }
}

/// Extract expiration from a JWT without signature verification.
/// Falls back to now + 24 hours if the token can't be decoded.
DateTime _extractExpiresAt(
  String token, [
  Duration fallback = const Duration(hours: 24),
]) {
  try {
    final jwt = JWT.decode(token);
    final payload = jwt.payload as Map<String, dynamic>?;
    if (payload != null && payload.containsKey('exp')) {
      return DateTime.fromMillisecondsSinceEpoch(
        (payload['exp'] as num).toInt() * 1000,
      );
    }
  } catch (_) {
    // Not a valid JWT — use fallback
  }
  return DateTime.now().add(fallback);
}

/// RFC 6749 §5.2's error shape, the one these OAuth endpoints answer in.
Response _invalidRequest(String why) => Response(
      400,
      body: jsonEncode({'error': 'invalid_request', 'error_description': why}),
      headers: {'Content-Type': 'application/json'},
    );

/// Parse JSON or form-encoded body.
Future<Map<String, dynamic>> _parseBody(Request request) async {
  final bodyStr = await request.readAsString();
  return _tryParseBody(bodyStr);
}

/// Try JSON first, fall back to form-encoded.
Map<String, dynamic> _tryParseBody(String bodyStr) {
  try {
    return jsonDecode(bodyStr) as Map<String, dynamic>;
  } catch (_) {
    return Map<String, dynamic>.from(formToMap(bodyStr));
  }
}
