/// An app signing in as itself: SMART Backend Services.
///
/// Sources, read 2026-12-06:
/// - SMART App Launch 2.2.0, backend-services.html and
///   client-confidential-asymmetric.html (hl7.org/fhir/smart-app-launch).
/// - RFC 7523 §3 (rfc-editor.org txt), the checks on the JWT.
/// - RFC 6749 §4.4 and §5.2 (rfc-editor.org txt), the grant and its errors.
///
/// The app was registered by an administrator with a public key set, by
/// value (`jwks`) or by address (`jwks_uri`), and the `system/` scopes it
/// may hold (`PUT /admin/clients/<clientId>`). It posts
/// `grant_type=client_credentials`, a `scope`, `client_assertion_type`
/// `urn:ietf:params:oauth:client-assertion-type:jwt-bearer` and a
/// `client_assertion` it signed. Every check below is one of those
/// documents' rules; the first that fails ends the request.
library;

import 'dart:convert';

import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/no_store.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

/// The one `client_assertion_type` (backend-services.html, Request:
/// "Fixed value").
const jwtBearerAssertionType =
    'urn:ietf:params:oauth:client-assertion-type:jwt-bearer';

/// The signature algorithms accepted. client-confidential-asymmetric.html:
/// the server "SHALL be capable of validating signatures with at least one
/// of `RS384` or `ES384`"; clients must support both. Pinned, as the
/// server's own tokens are: the header's `alg` chooses nothing else.
const assertionAlgorithms = {'RS384', 'ES384'};

/// The longest an assertion may live. client-confidential-asymmetric.html:
/// the `exp` "SHALL be no more than five minutes in the future".
const assertionLifetime = Duration(minutes: 5);

/// Clock difference allowed between the app's device and this one. RFC
/// 7523 §3 item 4: an expired JWT is rejected "subject to allowable clock
/// skew between systems". One minute: a phone's clock set by its network.
const assertionClockSkew = Duration(minutes: 1);

/// Fetches the key set an app publishes at [uri]; replaced in tests.
typedef JwksFetch = Future<String> Function(Uri uri);

/// GET [uri] with `Accept: application/json`
/// (client-confidential-asymmetric.html: "the server retrieves the
/// client's JWKS with a GET request for that URL, including a header of
/// `Accept: application/json`"). Not cached: the page allows caching only
/// as long as the app's own cache-control says, and fetching each time
/// is within that.
Future<String> fetchJwks(Uri uri) async {
  final reply = await http.get(uri, headers: {'Accept': 'application/json'});
  if (reply.statusCode != 200) {
    throw FormatException('the key set address answered ${reply.statusCode}');
  }
  return reply.body;
}

Response _error(String error, String description) => Response(
      // RFC 6749 §5.2: "The authorization server responds with an HTTP 400
      // (Bad Request) status code (unless specified otherwise)". The app
      // authenticates in the body, not the Authorization header, so the
      // 401 that §5.2 requires for header authentication does not apply.
      400,
      body: jsonEncode({'error': error, 'error_description': description}),
      headers: jsonNoStoreHeaders,
    );

/// The URLs an assertion's `aud` may name: this server's token endpoint,
/// as `/.well-known/smart-configuration` advertises it to the caller, and
/// under the operator's base URL when one is set. RFC 7523 §3 item 3: the
/// server "MUST reject any JWT that does not contain its own identity as
/// the intended audience", compared as simple strings.
Set<String> tokenEndpointUrls(Request request, String? baseUrl) {
  final u = request.requestedUri;
  final host = u.hasPort
      ? '${u.scheme}://${u.host}:${u.port}'
      : '${u.scheme}://${u.host}';
  return {
    '$host/auth/token',
    if (baseUrl != null && baseUrl.isNotEmpty)
      '${baseUrl.endsWith('/') ? baseUrl.substring(0, baseUrl.length - 1) : baseUrl}/auth/token',
  };
}

/// Answers a `client_credentials` token request whose form fields are
/// [body]. [audiences] is [tokenEndpointUrls] for the request.
Future<Response> clientCredentialsGrant(
  Map<String, dynamic> body,
  FhirAntDb db,
  JwtService jwtService, {
  required Set<String> audiences,
  JwksFetch fetch = fetchJwks,
  DateTime Function() now = DateTime.now,
}) async {
  final assertionType = body['client_assertion_type'];
  final assertion = body['client_assertion'];
  final scope = body['scope'];
  if (assertionType != jwtBearerAssertionType) {
    return _error(
      'invalid_client',
      'client_assertion_type must be $jwtBearerAssertionType',
    );
  }
  if (assertion is! String || assertion.isEmpty) {
    return _error('invalid_client', 'client_assertion is required');
  }
  // backend-services.html, Request: `scope` is required.
  if (scope is! String || scope.trim().isEmpty) {
    return _error('invalid_request', 'scope is required');
  }

  final Map<String, dynamic> header;
  final Map<String, dynamic> claims;
  try {
    final parts = assertion.split('.');
    if (parts.length != 3) throw const FormatException('not three parts');
    header = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
    ) as Map<String, dynamic>;
    claims = JWT.decode(assertion).payload as Map<String, dynamic>;
  } catch (_) {
    return _error('invalid_client', 'client_assertion is not a JWT');
  }

  // Header: alg, kid and typ are all required
  // (client-confidential-asymmetric.html, "Authentication JWT Header
  // Values"); typ is the fixed value `JWT`.
  final alg = header['alg'];
  final kid = header['kid'];
  if (!assertionAlgorithms.contains(alg)) {
    return _error(
      'invalid_client',
      'the assertion must be signed with RS384 or ES384',
    );
  }
  if (kid is! String || kid.isEmpty) {
    return _error('invalid_client', 'the assertion header must carry a kid');
  }
  if (header['typ'] != 'JWT') {
    return _error('invalid_client', 'the assertion header typ must be JWT');
  }

  // iss and sub are both the client_id (RFC 7523 §3 items 1 and 2B).
  final iss = claims['iss'];
  if (iss is! String || iss.isEmpty || claims['sub'] != iss) {
    return _error(
      'invalid_client',
      'the assertion iss and sub must both be the client_id',
    );
  }
  final named = body['client_id'];
  if (named != null && named != iss) {
    return _error('invalid_client', 'client_id does not match the assertion');
  }
  // "ensure that the `client_id` provided is known and matches the JWT's
  // `iss` claim" (client-confidential-asymmetric.html).
  final client = await db.getOAuthClient(iss);
  if (client == null || !client.signsInAsItself) {
    return _error(
      'invalid_client',
      'no app that signs in as itself is registered as this client_id',
    );
  }

  // The keys to try. With `jku`, it must be the address registered
  // ("verify that the `jku` is whitelisted"); without it, the registered
  // set, which for an app registered by address is the one published there.
  final jku = header['jku'];
  if (jku != null && jku != client.jwksUri) {
    return _error(
      'invalid_client',
      'the assertion jku is not the key set address registered',
    );
  }
  final List<Map<String, dynamic>> keys;
  try {
    final text = client.jwks ?? await fetch(Uri.parse(client.jwksUri!));
    final set = jsonDecode(text);
    final listed = set is Map<String, dynamic> ? set['keys'] : null;
    if (listed is! List) throw const FormatException('no keys');
    keys = listed.whereType<Map<String, dynamic>>().toList();
  } catch (e) {
    return _error('invalid_client', 'the app key set could not be read: $e');
  }
  // "the `kid` must match and `kty` must fit the algorithm. If no keys
  // match, or more than one key matches, the verification fails."
  final fitting = keys.where((k) {
    if (k['kid'] != kid) return false;
    if (alg == 'RS384') return k['kty'] == 'RSA';
    return k['kty'] == 'EC' && k['crv'] == 'P-384';
  }).toList();
  if (fitting.length != 1) {
    return _error(
      'invalid_client',
      'the app key set has ${fitting.length} keys for kid "$kid" and $alg; '
          'exactly one is needed',
    );
  }
  try {
    final key = JWTKey.fromJWK(fitting.single);
    // Signature only; the claims are checked below, each by its rule.
    JWT.verify(
      assertion,
      key,
      checkExpiresIn: false,
      checkNotBefore: false,
    );
  } catch (_) {
    return _error('invalid_client', 'the assertion signature is not valid');
  }

  // aud: this server's token endpoint (RFC 7523 §3 item 3).
  final aud = claims['aud'];
  final auds = aud is String ? [aud] : (aud is List ? aud : const <Object?>[]);
  if (!auds.any(audiences.contains)) {
    return _error(
      'invalid_client',
      'the assertion aud must be this token endpoint: ${audiences.first}',
    );
  }
  // exp: required, not past, and no more than five minutes ahead (RFC
  // 7523 §3 item 4; client-confidential-asymmetric.html).
  final exp = claims['exp'];
  final at = now();
  if (exp is! num) {
    return _error('invalid_client', 'the assertion must carry exp');
  }
  final expires =
      DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000, isUtc: true);
  if (expires.isBefore(at.subtract(assertionClockSkew))) {
    return _error('invalid_client', 'the assertion has expired');
  }
  if (expires.isAfter(at.add(assertionLifetime + assertionClockSkew))) {
    return _error(
      'invalid_client',
      'the assertion exp is more than five minutes ahead',
    );
  }
  // nbf, when present: not before it (RFC 7523 §3 item 5).
  final nbf = claims['nbf'];
  if (nbf is num &&
      DateTime.fromMillisecondsSinceEpoch(nbf.toInt() * 1000, isUtc: true)
          .isAfter(at.add(assertionClockSkew))) {
    return _error('invalid_client', 'the assertion is not valid yet');
  }
  // jti: required, and never seen before for this iss
  // (client-confidential-asymmetric.html).
  final jti = claims['jti'];
  if (jti is! String || jti.isEmpty) {
    return _error('invalid_client', 'the assertion must carry jti');
  }
  if (!await db.claimAssertionJti(iss, jti, expires)) {
    return _error('invalid_client', 'the assertion jti was used before');
  }

  // "the scope requested is within the scope pre-authorized to the
  // client" (backend-services.html). Every requested scope must parse; the
  // grant is what was asked, narrowed to what the app was registered for.
  final requested = scope.split(' ').where((s) => s.isNotEmpty).toList();
  if (!SmartScopeEnforcer.allScopesParse(requested)) {
    return _error(
      'invalid_scope',
      'scopes must use SMART v2 syntax (context/Resource.cruds)',
    );
  }
  final granted = SmartScopeEnforcer.grantScopes(
    requested,
    client.systemScopes,
    patientContext: false,
  );
  if (granted.isEmpty) {
    return _error(
      'invalid_scope',
      'none of the requested scopes is one this app was registered for',
    );
  }

  final issued = jwtService.issueAppToken(iss, scopes: granted);
  return Response.ok(
    jsonEncode({
      'access_token': issued.access,
      'token_type': 'bearer',
      'expires_in': issued.expiresIn,
      'scope': granted.join(' '),
    }),
    headers: jsonNoStoreHeaders,
  );
}
