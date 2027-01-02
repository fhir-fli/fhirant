/// A phone signing in at its main server as a person on it.
///
/// Grey 2026-12-16: a person is made on the phone (their one id on every
/// phone, their name, their PIN); when the phone joins a main server it asks
/// for the person's account there, which syncs once an administrator
/// approves it; the person needs only their PIN on the phone, the phone
/// vouching that they unlocked it. Simple.org works so: a person registers
/// on the phone and the server approves them before they sync
/// (simple-android doc/user-states.md, read 2026-12-16).
///
/// The phone vouches with a JWT it signs with its own key, the one it
/// registered when it joined (auth/device_join.dart): RFC 7523 §2.1, a JWT
/// as an authorization grant (rfc-editor.org txt, read 2026-12-16). Its
/// `sub` names the person ("the subject typically identifies an authorized
/// accessor for which the access token is being requested", §3 item 2A),
/// its `iss` the phone; `name` the person's full name. Every other check is
/// the phone's own sign-in's ([checkAssertion]). "Authentication of the
/// client is optional" (§2.1): the assertion is signed by the phone's key,
/// so it is both.
///
/// The first time a phone names a person, the ask is recorded and waits for
/// an administrator (`FhirAntDb.askPersonOnPhone`; the Accounts tab). Once
/// approved, the phone gets an access token for the person's account: their
/// role and scopes, naming the phone as its `client_id`, so removing the
/// phone ends it (token_bound.dart). It lives five minutes, as the phone's
/// own does (SMART backend-services.html: "SHOULD NOT exceed 300"), and
/// comes with no refresh token: the phone signs a new assertion instead, so
/// no long-lived secret of the person's is kept on the phone.
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/client_credentials.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show AuditSubject, auditSubjectsKey;
import 'package:fhirant_server/src/middlewares/auth_middleware.dart'
    show auditAgentKey;
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/no_store.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:shelf/shelf.dart';

/// The grant type (RFC 7523 §2.1; registered in §6.1).
const personGrantType = 'urn:ietf:params:oauth:grant-type:jwt-bearer';

/// A person id: a `urn:uuid` (RFC 9562), as Scarab makes them.
final _personId = RegExp(
  r'^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// Whether [value] is a person id as an account carries it ([_personId]).
bool isPersonId(String value) => _personId.hasMatch(value);

/// The longest name a phone may give; the shortest is one character.
const _maxName = 200;

/// A refusal; [reason], when given, says why in a word a phone can act on
/// without reading [description] (Scarab's sign-in shows "not approved
/// yet" apart from other refusals): `waiting`, `refused` or `deactivated`,
/// as `fhirant_reason`. RFC 6749 §8.2 (rfc-editor.org rfc6749.txt, read
/// 2026-12-18):
/// "Unregistered vendor-specific parameter extensions ... SHOULD utilize
/// a vendor-specific prefix ... (e.g., begin with 'companyname_')". IANA's
/// OAuth Parameters registry (oauth-parameters.xml, read 2026-12-18: 87
/// names, error_description among them) has no `reason`.
Response _refuse(String error, String description, {String? reason}) =>
    Response(
      400,
      body: jsonEncode({
        'error': error,
        'error_description': description,
        if (reason != null) 'fhirant_reason': reason,
      }),
      headers: jsonNoStoreHeaders,
    );

/// Answers a person grant whose form fields are [body]. [audiences] is
/// [tokenEndpointUrls] for the request.
Future<Response> personGrant(
  Map<String, dynamic> body,
  FhirAntDb db,
  JwtService jwtService, {
  required Set<String> audiences,
  JwksFetch fetch = fetchJwks,
  DateTime Function() now = DateTime.now,
}) async {
  final assertion = body['assertion'];
  if (assertion is! String || assertion.isEmpty) {
    // RFC 7523 §2.1: the `assertion` parameter "MUST contain a single JWT".
    return _refuse('invalid_request', 'assertion is required');
  }
  final checked = await checkAssertion(
    assertion,
    db,
    audiences: audiences,
    fetch: fetch,
    now: now,
    forPerson: true,
    namedClientId: body['client_id'],
  );
  if (checked is Response) return checked;
  final CheckedAssertion(:client, :claims) = checked as CheckedAssertion;

  // RFC 7523 §3.1: a JWT that is not valid as a grant is `invalid_grant`.
  final person = claims['sub'];
  // The phone's own id is a urn:uuid too: a phone is not a person on
  // itself.
  if (person is! String ||
      !_personId.hasMatch(person) ||
      person == client.clientId) {
    return _refuse(
      'invalid_grant',
      'the assertion sub must be the person id, a urn:uuid',
    );
  }
  final name = claims['name'];
  if (name is! String || name.trim().isEmpty || name.trim().length > _maxName) {
    return _refuse(
      'invalid_grant',
      "the assertion name must be the person's name, 1 to $_maxName "
          'characters',
    );
  }

  // The entry in the access log names who and which phone: it was
  // anonymous, so the sign-in a planted approval allowed pointed at
  // nobody (HIPAA review 2027-01-01).
  final phone = AuditSubject.app(client.clientId, client.name);
  final account = await db.getUserByPersonId(person);
  final tried = <String, Object>{
    'attempted_username': name.trim(),
    auditSubjectsKey: [
      if (account == null)
        AuditSubject.person(person, name.trim())
      else
        AuditSubject.account(account),
      phone,
    ],
  };
  final status =
      await db.askPersonOnPhone(person, client.clientId, name.trim());
  switch (status) {
    case PersonPhoneStatus.waiting:
      return _refuse(
        'invalid_grant',
        '${name.trim()} is waiting for an administrator of this server to '
            'approve them on ${client.name}',
        reason: 'waiting',
      ).change(context: tried);
    case PersonPhoneStatus.refused:
      return _refuse(
        'invalid_grant',
        'an administrator of this server refused ${name.trim()} on '
            '${client.name}',
        reason: 'refused',
      ).change(context: tried);
    case PersonPhoneStatus.approved:
      break;
  }
  if (account == null || !account.active) {
    return _refuse(
      'invalid_grant',
      "the person's account is deactivated",
      reason: 'deactivated',
    ).change(context: tried);
  }

  // The scopes asked for (RFC 6749 §3.3: optional), narrowed to what the
  // account holds; all it holds when none are asked for.
  final held = SmartScopeEnforcer.heldScopes(account);
  final asked = body['scope'];
  final List<String> scopes;
  if (asked is String && asked.trim().isNotEmpty) {
    final requested = asked.split(' ').where((s) => s.isNotEmpty).toList();
    if (!SmartScopeEnforcer.allScopesParse(requested)) {
      return _refuse(
        'invalid_scope',
        'scopes must use SMART v2 syntax (context/Resource.cruds)',
      );
    }
    scopes = SmartScopeEnforcer.grantScopes(
      requested,
      held,
      patientContext: account.patientId != null,
    );
    if (scopes.isEmpty) {
      return _refuse(
        'invalid_scope',
        "none of the requested scopes is one the person's account holds",
      );
    }
  } else {
    scopes = held;
  }

  final access = jwtService.generateToken(
    subject: account.accountKey,
    scopes: scopes,
    generation: account.tokenGeneration,
    clientId: client.clientId,
    notAfter: now().add(JwtService.appTokenLifetime),
  );
  return Response.ok(
    jsonEncode({
      'access_token': access,
      'token_type': 'bearer',
      'expires_in': JwtService.appTokenLifetime.inSeconds,
      'scope': scopes.join(' '),
    }),
    headers: jsonNoStoreHeaders,
    context: {
      auditAgentKey: <String, dynamic>{
        'userId': account.id,
        'username': account.username,
        'client_id': client.clientId,
      },
    },
  );
}
