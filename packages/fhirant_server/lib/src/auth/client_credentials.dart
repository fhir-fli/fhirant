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
import 'package:fhirant_server/src/sync/clock_check.dart';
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

/// How long a key set fetch may take. A choice, not a specification
/// number: a network round trip with room to spare.
const jwksFetchTimeout = Duration(seconds: 10);

/// Fetches the key set an app publishes at [uri]; replaced in tests.
typedef JwksFetch = Future<String> Function(Uri uri);

/// GET [uri] with `Accept: application/json`
/// (client-confidential-asymmetric.html: "the server retrieves the
/// client's JWKS with a GET request for that URL, including a header of
/// `Accept: application/json`"). Not cached: the page allows caching only
/// as long as the app's own cache-control says, and fetching each time
/// is within that. Bounded by [jwksFetchTimeout]: a token request from
/// anyone names an app, and a slow key set address must not hold the
/// request open.
Future<String> fetchJwks(Uri uri) async {
  final reply = await http.get(
    uri,
    headers: {'Accept': 'application/json'},
  ).timeout(jwksFetchTimeout);
  if (reply.statusCode != 200) {
    throw FormatException('the key set address answered ${reply.statusCode}');
  }
  return reply.body;
}

/// The checks every signed assertion this server takes passes, each one
/// a rule of RFC 7523 §3 or client-confidential-asymmetric.html: the
/// client's own (`client_credentials`), or a phone's for a person on it
/// ([forPerson], auth/person_grant.dart). Returns the refusal, or the
/// registered client and the assertion's claims. [namedClientId] is the
/// request's `client_id`, when it sent one.
Future<Object> checkAssertion(
  String assertion,
  FhirAntDb db, {
  required Set<String> audiences,
  required JwksFetch fetch,
  required DateTime Function() now,
  bool forPerson = false,
  Object? namedClientId,
}) async {
  // RFC 7523 §3.1, for a JWT used as a grant: "The value of the "error"
  // parameter MUST be the "invalid_grant" error code." As client
  // authentication (§3.2 by way of RFC 7521 §5.2), invalid_client.
  final bad = forPerson ? 'invalid_grant' : 'invalid_client';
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
    return _error(bad, 'client_assertion is not a JWT');
  }

  // Header: alg, kid and typ are all required
  // (client-confidential-asymmetric.html, "Authentication JWT Header
  // Values"); typ is the fixed value `JWT`.
  final alg = header['alg'];
  final kid = header['kid'];
  if (!assertionAlgorithms.contains(alg)) {
    return _error(
      bad,
      'the assertion must be signed with RS384 or ES384',
    );
  }
  if (kid is! String || kid.isEmpty) {
    return _error(bad, 'the assertion header must carry a kid');
  }
  if (header['typ'] != 'JWT') {
    return _error(bad, 'the assertion header typ must be JWT');
  }

  // iss is the client_id (RFC 7523 §3 item 1). In a client's own
  // assertion so is sub (item 2B); in a phone's assertion for a person,
  // sub is the person (item 2A), which the caller checks.
  final iss = claims['iss'];
  if (iss is! String || iss.isEmpty || (!forPerson && claims['sub'] != iss)) {
    return _error(
      bad,
      forPerson
          ? 'the assertion iss must be the client_id'
          : 'the assertion iss and sub must both be the client_id',
    );
  }
  if (namedClientId != null && namedClientId != iss) {
    return _error(bad, 'client_id does not match the assertion');
  }
  // "ensure that the `client_id` provided is known and matches the JWT's
  // `iss` claim" (client-confidential-asymmetric.html).
  final client = await db.getOAuthClient(iss);
  if (client == null ||
      !client.signsInAsItself ||
      (forPerson && !client.device)) {
    return _error(
      bad,
      forPerson
          ? 'no phone is registered as this client_id'
          : 'no app that signs in as itself is registered as this client_id',
      reason: forPerson ? 'unknownPhone' : null,
    );
  }

  // The keys to try. With `jku`, it must be the address registered
  // ("verify that the `jku` is whitelisted"); without it, the registered
  // set, which for an app registered by address is the one published there.
  final jku = header['jku'];
  if (jku != null && jku != client.jwksUri) {
    return _error(
      bad,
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
    return _error(bad, 'the app key set could not be read: $e');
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
      bad,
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
    return _error(bad, 'the assertion signature is not valid');
  }

  // aud: this server's token endpoint (RFC 7523 §3 item 3).
  if (audiences.isEmpty) {
    return _error(
      bad,
      'this server has no address set, so no assertion can name it',
    );
  }
  final aud = claims['aud'];
  final auds = aud is String ? [aud] : (aud is List ? aud : const <Object?>[]);
  if (!auds.any(audiences.contains)) {
    return _error(
      bad,
      'the assertion aud must be this token endpoint: ${audiences.first}',
    );
  }
  final at = now();
  // iat, when present: the device's clock when it signed (RFC 7519
  // §4.1.6), kept for this server's clock check (clock_check.dart) and
  // named in a refusal for time, so the device can say whose clock is off.
  final iat = claims['iat'];
  final deviceAhead = iat is num
      ? DateTime.fromMillisecondsSinceEpoch(iat.toInt() * 1000, isUtc: true)
          .difference(at)
      : null;
  // Only a phone's (an app registered as a device): its clock is set by
  // its mobile network. Recorded before the time checks, so a phone this
  // clock refuses still counts; a replayed assertion could set an old
  // reading, and the middle of the phones (clock_check.dart) keeps one
  // phone from moving the verdict alone.
  if (deviceAhead != null && client.device) {
    await db.recordClockReading(
      source: 'client:${client.clientId}',
      kind: ClockKind.client,
      ahead: deviceAhead,
      readAt: at.toUtc(),
    );
  }
  String clocks() => deviceAhead == null
      ? ''
      : ' (this server reads ${at.toUtc().toIso8601String()}, '
          '${_minutes(deviceAhead)} '
          '${deviceAhead.isNegative ? 'ahead of' : 'behind'} the device)';
  // exp: required, not past, and no more than five minutes ahead (RFC
  // 7523 §3 item 4; client-confidential-asymmetric.html).
  final exp = claims['exp'];
  if (exp is! num) {
    return _error(bad, 'the assertion must carry exp');
  }
  final expires =
      DateTime.fromMillisecondsSinceEpoch(exp.toInt() * 1000, isUtc: true);
  if (expires.isBefore(at.subtract(assertionClockSkew))) {
    return _error(bad, 'the assertion has expired${clocks()}');
  }
  if (expires.isAfter(at.add(assertionLifetime + assertionClockSkew))) {
    return _error(
      bad,
      'the assertion exp is more than five minutes ahead${clocks()}',
    );
  }
  // nbf, when present: not before it (RFC 7523 §3 item 5).
  final nbf = claims['nbf'];
  if (nbf is num &&
      DateTime.fromMillisecondsSinceEpoch(nbf.toInt() * 1000, isUtc: true)
          .isAfter(at.add(assertionClockSkew))) {
    return _error(bad, 'the assertion is not valid yet${clocks()}');
  }
  // jti: required, and never seen before for this iss
  // (client-confidential-asymmetric.html).
  final jti = claims['jti'];
  if (jti is! String || jti.isEmpty) {
    return _error(bad, 'the assertion must carry jti');
  }
  // Kept as long as the assertion could still be taken: past its exp by
  // the clock skew allowed above. Kept only until exp, an assertion
  // replayed inside that minute was taken again (review 2026-12-06).
  // RFC 7523 §3 item 7: kept "for the length of time for which the JWT
  // would be considered valid based on the applicable exp instant".
  if (!await db.claimAssertionJti(
    iss,
    jti,
    expires.add(assertionClockSkew),
  )) {
    return _error(bad, 'the assertion jti was used before');
  }

  return CheckedAssertion(client, claims);
}

/// An assertion that passed [checkAssertion].
class CheckedAssertion {
  /// The registered client that signed it, and its claims.
  CheckedAssertion(this.client, this.claims);

  /// The client that signed it.
  final OAuthClient client;

  /// Its claims.
  final Map<String, dynamic> claims;
}

/// [reason], when given, says why in a word a phone can act on, as
/// `fhirant_reason` (person_grant.dart says why the prefix).
Response _error(String error, String description, {String? reason}) => Response(
      // RFC 6749 §5.2: "The authorization server responds with an HTTP 400
      // (Bad Request) status code (unless specified otherwise)". The app
      // authenticates in the body, not the Authorization header, so the
      // 401 that §5.2 requires for header authentication does not apply.
      400,
      body: jsonEncode({
        'error': error,
        'error_description': description,
        if (reason != null) 'fhirant_reason': reason,
      }),
      headers: jsonNoStoreHeaders,
    );

/// The URL an assertion's `aud` must name: this server's token endpoint
/// under the address it is configured with ([baseUrl]), or none when it
/// has no address. RFC 7523 §3 item 3 (rfc-editor.org, read 2026-12-06):
/// the server "MUST reject any JWT that does not contain its own identity
/// as the intended audience", and the audience values "must be configured
/// out of band". The address a request's `Host` header names is the
/// caller's word, not this server's identity: accepting it let an
/// assertion made for another server be posted here with that server's
/// `Host` and be taken (review 2026-12-06, reproduced over HTTP).
Set<String> tokenEndpointUrls(String? baseUrl) {
  final base = baseUrl?.trim();
  if (base == null || base.isEmpty) return const {};
  final trimmed =
      base.endsWith('/') ? base.substring(0, base.length - 1) : base;
  return {'$trimmed/auth/token'};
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

  final checked = await checkAssertion(
    assertion,
    db,
    audiences: audiences,
    fetch: fetch,
    now: now,
    namedClientId: body['client_id'],
  );
  if (checked is Response) return checked;
  final CheckedAssertion(:client) = checked as CheckedAssertion;
  final iss = client.clientId;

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

/// [d], unsigned: seconds under a minute, else the nearest whole minute
/// (`iat` is in whole seconds, so a seventh minute reads 6 min 59 s).
String _minutes(Duration d) {
  final s = d.abs().inSeconds;
  return s < 60 ? '$s s' : '${(s / 60).round()} min';
}
