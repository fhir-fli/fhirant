import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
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
Future<Response> revokeHandler(
  Request request,
  FhirAntDb dbInterface,
  JwtService jwtService,
) async {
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

    if (jwtService.verifyToken(token) != null) {
      final tokenHash = TokenHasher.hash(token);
      final expiresAt = _extractExpiresAt(token);
      await dbInterface.revokeToken(tokenHash, expiresAt);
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
/// a `refresh_token` from the request body.
Future<Response> logoutHandler(
  Request request,
  FhirAntDb dbInterface,
  JwtService jwtService,
) async {
  try {
    // Revoke the access token from the Authorization header
    final authHeader = request.headers['authorization'];
    if (authHeader != null && authHeader.startsWith('Bearer ')) {
      final accessToken = authHeader.substring(7);
      if (jwtService.verifyToken(accessToken) != null) {
        final tokenHash = TokenHasher.hash(accessToken);
        final expiresAt = _extractExpiresAt(accessToken);
        await dbInterface.revokeToken(tokenHash, expiresAt);
      }
    }

    // Optionally revoke a refresh token from the body
    final bodyStr = await request.readAsString();
    if (bodyStr.isNotEmpty) {
      final body = ClientFields(_tryParseBody(bodyStr));
      final refreshToken = body.string('refresh_token');
      if (body.problem case final problem?) return _invalidRequest(problem);
      if (refreshToken != null &&
          refreshToken.isNotEmpty &&
          jwtService.verifyToken(refreshToken) != null) {
        final refreshHash = TokenHasher.hash(refreshToken);
        final expiresAt = _extractExpiresAt(refreshToken);
        await dbInterface.revokeToken(refreshHash, expiresAt);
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
