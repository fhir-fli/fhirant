import 'dart:convert';

import 'package:fhirant_server/src/auth/person_grant.dart';
import 'package:shelf/shelf.dart';

/// Handler for `.well-known/smart-configuration`.
///
/// SMART App Launch STU2 conformance.html, read whole 2026-09-07. Every key
/// here is one that page defines, with the value this server can stand
/// behind:
/// - `issuer` is "Required if the server's capabilities include
///   sso-openid-connect; otherwise, omitted." This server issues no
///   id_token, so no `issuer`, and no `openid`/`fhirUser` in the scopes.
/// - `scopes_supported`: "The server SHALL support all scopes listed here".
/// - `code_challenge_methods_supported`: "The S256 method SHALL be included
///   in this list, and the plain method SHALL NOT be included".
/// - `capabilities`: from the page's list. `permission-offline`: refresh
///   tokens are issued with every grant. `context-standalone-patient`: the
///   `patient` token parameter comes from the account's linked Patient.
Response smartConfigHandler(Request request) {
  final host = request.requestedUri.hasPort
      ? '${request.requestedUri.scheme}://${request.requestedUri.host}:${request.requestedUri.port}'
      : '${request.requestedUri.scheme}://${request.requestedUri.host}';

  final config = {
    'authorization_endpoint': '$host/auth/authorize',
    'token_endpoint': '$host/auth/token',
    'revocation_endpoint': '$host/auth/revoke',
    // No `registration_endpoint`: that key is RFC 7591 dynamic CLIENT
    // registration, and `/auth/register` creates user accounts; a SMART
    // client following the document posted client metadata there
    // (REVIEW-2026-09-08 row 20).
    'grant_types_supported': [
      'authorization_code',
      'refresh_token',
      'client_credentials',
      // A phone signing in as a person on it (auth/person_grant.dart;
      // RFC 7523 §2.1).
      personGrantType,
    ],
    // An app signing in as itself (auth/client_credentials.dart).
    // client-confidential-asymmetric.html, "Advertising server support"
    // (read 2026-12-06): `private_key_jwt` in
    // `token_endpoint_auth_methods_supported`, and the signing algorithms
    // accepted.
    'token_endpoint_auth_methods_supported': ['private_key_jwt'],
    'token_endpoint_auth_signing_alg_values_supported': ['RS384', 'ES384'],
    'scopes_supported': [
      'launch/patient',
      'offline_access',
      'system/*.*',
      'user/*.*',
      'user/*.rs',
      'user/*.cruds',
      'patient/*.*',
      'patient/*.rs',
    ],
    'response_types_supported': ['code'],
    'code_challenge_methods_supported': ['S256'],
    'capabilities': [
      'launch-standalone',
      'authorize-post',
      'client-public',
      'client-confidential-asymmetric',
      'context-standalone-patient',
      'permission-offline',
      'permission-patient',
      'permission-user',
      'permission-v2',
    ],
  };

  return Response.ok(
    jsonEncode(config),
    headers: {'Content-Type': 'application/json'},
  );
}
