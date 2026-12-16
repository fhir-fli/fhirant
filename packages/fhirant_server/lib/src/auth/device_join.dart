/// A phone joins the main server with one scan.
///
/// The main server's administrator taps "Add a phone" and the main server
/// shows a QR code
/// carrying its address, its certificate fingerprint and a one-time code
/// ([DeviceInvitation]). The phone scans it and registers itself with the
/// code: its client_id and public key ([registerDeviceHandler]). The main
/// server registers it as a device, which never has the main server's own
/// authority (SmartScopeEnforcer.isSystemAuthorized), with the scopes a
/// phone signs in for ([deviceJoinScopes]).
///
/// The pattern is ODK Central's: an App User's QR code "contains
/// information about how to find your ODK Central server" and "how to
/// prove to the server that the mobile device belongs to a valid App
/// User" (docs.getodk.org/central-users, read 2026-12-07).
///
/// The registration is OAuth 2.0 Dynamic Client Registration (RFC 7591,
/// rfc-editor.org txt, read 2026-12-07) with an initial access token,
/// which §3 allows: the endpoint "MAY accept an initial access token in
/// the form of an OAuth 2.0 access token to limit registration to only
/// previously authorized parties", and how it is "obtained by the client
/// or developer is generally out of band". It is sent as RFC 6750 §2.1
/// says a client "SHOULD": the `Authorization` header, `Bearer` scheme.
///
/// One departure, and why: RFC 7591 §3.2.1 has the server issue the client_id.
/// Here the phone proposes its own (`client_id` in the request), because that
/// id is already in every record of its access log
/// (`AuditEvent.source.observer`, written from first start) and the main
/// server's audit feed keeps an entry only when the device sending it is the
/// one it names (audit_feed.dart). §2 lets the server "reject any requested
/// client metadata values"; this server refuses an id already registered, so a
/// code can never replace an existing app's key.
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show appKeysProblem, clientIdError, requireAdmin;
import 'package:fhirant_server/src/sync/audit_forwarder.dart'
    show auditForwardScope;
import 'package:shelf/shelf.dart';

/// The scopes a phone that joins the main server is registered for: to
/// send its access log, nothing more. Its records go up and come down as
/// the people on it (MainServerSync.startAsPeople; Grey 2026-12-15: "it
/// should be the person, not the device").
const List<String> deviceJoinScopes = [auditForwardScope];

/// How long a one-time code stays usable. NIST SP 800-63A-4 §3.8
/// (pages.nist.gov/800-63-4/sp800-63a.html, read 2026-12-07) gives a
/// confirmation code at most "10 minutes when sent to a validated telephone
/// number (SMS or voice)"; a code shown on the main server's own screen to the
/// person holding the phone is nearest that channel.
const Duration deviceInvitationLifetime = Duration(minutes: 10);

/// Random bytes in a code: 128 bits. NIST SP 800-63A-4 §3.9: a
/// continuation code "SHALL include at least 64 bits from an approved
/// random bit generator"; §3.8 asks at least 6 decimal digits of a
/// confirmation code. The code travels in a QR code, so it is never typed
/// and its length costs nothing.
const int _codeBytes = 16;

/// The SHA-256 of [code], as the store keeps it.
String deviceInvitationHash(String code) =>
    sha256.convert(utf8.encode(code)).toString();

/// What the main server's QR code carries: where the main server is, the
/// fingerprint of its certificate, and a one-time code.
class DeviceInvitation {
  const DeviceInvitation({
    required this.mainServer,
    required this.code,
    this.certificate,
  });

  /// The invitation in [text] (a scanned QR code), or null when it is not
  /// one.
  static DeviceInvitation? tryParse(String text) {
    final Object? j;
    try {
      j = jsonDecode(text);
    } on FormatException {
      return null;
    }
    if (j is! Map<String, dynamic>) return null;
    final url = j['url'];
    final code = j['code'];
    final sha = j['sha256'];
    if (url is! String || code is! String || code.isEmpty) return null;
    if (sha != null && sha is! String) return null;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) return null;
    return DeviceInvitation(
      mainServer: url,
      code: code,
      certificate: sha as String?,
    );
  }

  /// The main server's base address, https.
  final String mainServer;

  /// The one-time code.
  final String code;

  /// The SHA-256 fingerprint of the main server's certificate, for one
  /// whose certificate no authority signed.
  final String? certificate;

  /// The QR code's text: the same `url` and `sha256` the main server's network
  /// card already carries, and the code.
  String toQr() => jsonEncode({
        'url': mainServer,
        if (certificate != null) 'sha256': certificate,
        'code': code,
      });
}

Response _json(
  int status,
  Map<String, dynamic> body, [
  Map<String, String> headers = const {},
]) =>
    Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json', ...headers},
    );

/// `POST /admin/device-invitations` `{"name": "Ward 3 phone"}`: a one-time
/// code that lets one phone register itself as a device named `name`,
/// for [deviceInvitationLifetime]. Answers `{"code", "expires"}`; the
/// screen puts the code in a QR code with the main server's address
/// ([DeviceInvitation.toQr]). The code is shown once: only its SHA-256 is
/// kept.
Future<Response> createDeviceInvitationHandler(
  Request request,
  FhirAntDb db, {
  Random? random,
  DateTime Function()? now,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final Object? body;
  try {
    body = jsonDecode(await request.readAsString());
  } on FormatException {
    return _json(400, {'error': 'The body must be a JSON object'});
  }
  final name = body is Map<String, dynamic> ? body['name'] : null;
  if (name is! String || name.trim().isEmpty || name.trim().length > 200) {
    return _json(400, {'error': 'name is required: 1 to 200 characters'});
  }
  final rng = random ?? Random.secure();
  final code = base64Url
      .encode(List<int>.generate(_codeBytes, (_) => rng.nextInt(256)))
      .replaceAll('=', '');
  final expires = (now ?? DateTime.now)().add(deviceInvitationLifetime);
  await db.addDeviceInvitation(
    deviceInvitationHash(code),
    name: name.trim(),
    systemScopes: deviceJoinScopes,
    expires: expires,
  );
  return _json(201, {
    'code': code,
    'expires': expires.toUtc().toIso8601String(),
  });
}

/// RFC 7591 §3.2.2 error response: HTTP 400, `error` and
/// `error_description`.
Response _metadataError(String description) => _json(400, {
      'error': 'invalid_client_metadata',
      'error_description': description,
    });

/// `POST /auth/register-device`, `Authorization: Bearer <one-time code>`,
/// with the phone's metadata: `client_id` (its own `urn:uuid:`), `jwks`
/// (its public key set) and, if given, `token_endpoint_auth_method`
/// `private_key_jwt` (the only way a device signs in here). The code goes
/// with the registration, in one transaction.
///
/// Answers 201 with the registered metadata (RFC 7591 §3.2.1); 401 with
/// `WWW-Authenticate: Bearer error="invalid_token"` (RFC 6750 §3.1) for a
/// missing, unknown, used or expired code; 400 `invalid_client_metadata`
/// (RFC 7591 §3.2.2) otherwise.
Future<Response> registerDeviceHandler(
  Request request,
  FhirAntDb db, {
  DateTime Function()? now,
}) async {
  final auth = request.headers['authorization'] ?? '';
  final match =
      RegExp(r'^Bearer\s+(\S+)$', caseSensitive: false).firstMatch(auth.trim());
  Response badCode() => _json(
        401,
        {
          'error': 'invalid_token',
          'error_description': 'The one-time code is missing, unknown, '
              'used or past its time. Ask the administrator of the main server '
              'for a new one.',
        },
        {'WWW-Authenticate': 'Bearer error="invalid_token"'},
      );
  if (match == null) return badCode();
  final Object? body;
  try {
    body = jsonDecode(await request.readAsString());
  } on FormatException {
    return _metadataError('The body must be a JSON object');
  }
  if (body is! Map<String, dynamic>) {
    return _metadataError('The body must be a JSON object');
  }
  final clientId = body['client_id'];
  if (clientId is! String ||
      clientIdError(clientId) != null ||
      !RegExp(
        '^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-'
        r'[0-9a-f]{12}$',
      ).hasMatch(clientId)) {
    return _metadataError("client_id must be the device's urn:uuid: id");
  }
  final method = body['token_endpoint_auth_method'];
  if (method != null && method != 'private_key_jwt') {
    return _metadataError(
      'token_endpoint_auth_method must be private_key_jwt: a device signs '
      'in with its own key',
    );
  }
  if (body['jwks_uri'] != null) {
    return _metadataError('Give the key set as jwks, not jwks_uri');
  }
  final keys = appKeysProblem({
    'jwks': body['jwks'],
    'system_scopes': deviceJoinScopes,
  });
  if (keys.problem != null || keys.jwks == null) {
    return _metadataError(keys.problem ?? 'jwks is required');
  }
  final redeemed = await db.redeemDeviceInvitation(
    deviceInvitationHash(match.group(1)!),
    clientId: clientId,
    jwks: keys.jwks!,
    now: now?.call(),
  );
  switch (redeemed.refused) {
    case 'unknown':
      return badCode();
    case 'taken':
      return _metadataError(
        'An app is already registered as $clientId. Remove it on the '
        "main server's Apps screen first.",
      );
  }
  final issuedAt = (now ?? DateTime.now)();
  return _json(201, {
    'client_id': clientId,
    'client_id_issued_at': issuedAt.millisecondsSinceEpoch ~/ 1000,
    'client_name': redeemed.name,
    'jwks': jsonDecode(keys.jwks!),
    'token_endpoint_auth_method': 'private_key_jwt',
    'grant_types': ['client_credentials'],
    'scope': redeemed.scopes.join(' '),
  });
}
