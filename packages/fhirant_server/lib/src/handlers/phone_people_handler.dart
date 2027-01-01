/// The people phones ask to sync as (auth/person_grant.dart), for an
/// administrator to approve or refuse (the Accounts tab).
///
/// `GET /admin/phone-people`: every ask, those waiting first.
/// `POST /admin/phone-people/approve`: `person_id`, `client_id`, and the
/// `role` the person's account gets when this approval makes it (one of
/// [validRoles]; `clinician` when none is given) and, optionally,
/// `can_add_people` (true or false; false when none is given).
/// Both apply only when the approval makes the account.
/// `POST /admin/phone-people/refuse`: `person_id`, `client_id`.
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/account_rules.dart';
import 'package:fhirant_server/src/auth/owner_claim.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show askAdminChange, lastAdministratorAnswer, requireAdmin;
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:shelf/shelf.dart';

Response _json(int status, Object body) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

/// `GET /admin/phone-people`.
Future<Response> listPhonePeopleHandler(Request request, FhirAntDb db) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final phones = {
    for (final c in await db.getOAuthClients()) c.clientId: c.name,
  };
  return _json(200, {
    'people': [
      for (final p in await db.personPhones())
        {
          'person_id': p.personId,
          'name': p.name,
          'client_id': p.clientId,
          if (phones[p.clientId] case final phone?) 'phone': phone,
          'status': p.status.name,
          'asked': p.asked.toUtc().toIso8601String(),
          if (p.decided case final d?) 'decided': d.toUtc().toIso8601String(),
          if (p.username case final u?) 'username': u,
        },
    ],
  });
}

/// The body's `person_id` and `client_id`, or the refusal.
Future<Object> _ask(Request request) async {
  final Object? body;
  try {
    body = jsonDecode(await request.readAsString());
  } on FormatException {
    return _json(400, {'error': 'The body must be JSON'});
  }
  if (body is! Map<String, dynamic>) {
    return _json(400, {'error': 'The body must be a JSON object'});
  }
  final person = body['person_id'];
  final client = body['client_id'];
  if (person is! String || client is! String) {
    return _json(400, {'error': 'person_id and client_id are required'});
  }
  return body;
}

/// `POST /admin/phone-people/approve`. The phone, when it listens as
/// itself, is told something changed ([LiveUpdates.nudge]).
///
/// A phone let sync as an administrator — a person whose account here is
/// one, or is made one by this approval — signs in as that administrator.
/// While two or more administrators count, that approval is kept for
/// another to approve (202; account_handler.dart, askAdminChange).
Future<Response> approvePhonePersonHandler(
  Request request,
  FhirAntDb db, {
  LiveUpdates? live,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final ask = await _ask(request);
  if (ask is Response) return ask;
  final body = ask as Map<String, dynamic>;
  final person = body['person_id'] as String;
  final client = body['client_id'] as String;
  final role = body['role'] ?? 'clinician';
  if (role is! String || !validRoles.contains(role)) {
    return _json(400, {
      'error': 'Invalid role. Must be one of: ${validRoles.join(', ')}',
    });
  }
  final canAddPeople = body['can_add_people'] ?? false;
  if (canAddPeople is! bool) {
    return _json(400, {'error': 'can_add_people must be true or false'});
  }
  final asked = await db.personPhone(person, client);
  if (asked == null) {
    return _json(404, {'error': 'No phone asked for this person'});
  }
  final existing = await db.getUserByPersonId(person);
  final password = await unusablePassword();
  Future<User> write() => db.approvePersonPhone(
        person,
        client,
        passwordHash: password.hash,
        salt: password.salt,
        role: role,
        canAddPeople: canAddPeople,
      );
  final User? account;
  if ((existing?.role ?? role) == 'admin') {
    account = await db.unlessTwoAdministrators(write);
    if (account == null) {
      return askAdminChange(
        request,
        db,
        kind: AdminChangeKind.phone,
        target: existing,
        targetName: asked.name,
        detail: {
          'person_id': person,
          'client_id': client,
          'role': role,
          'can_add_people': canAddPeople,
        },
      );
    }
  } else {
    account = await write();
  }
  return phoneApproved(db, person, client, account, live: live);
}

/// Lets the phone sync as the person, as asked for in [detail] and
/// approved (admin_change_handler.dart): 404 when the phone's ask is gone.
Future<Response> applyPhoneApproval(
  FhirAntDb db,
  Map<String, dynamic> detail, {
  LiveUpdates? live,
}) async {
  final person = detail['person_id'] as String;
  final client = detail['client_id'] as String;
  if (await db.personPhone(person, client) == null) {
    return _json(404, {'error': 'No phone asks for this person now'});
  }
  final password = await unusablePassword();
  final account = await db.approvePersonPhone(
    person,
    client,
    passwordHash: password.hash,
    salt: password.salt,
    role: detail['role'] as String,
    canAddPeople: detail['can_add_people'] as bool,
  );
  return phoneApproved(db, person, client, account, live: live);
}

/// What follows letting [client] sync as [person]: the phone is told,
/// and the answer.
Future<Response> phoneApproved(
  FhirAntDb db,
  String person,
  String client,
  User account, {
  LiveUpdates? live,
}) async {
  await live?.nudge(LiveUpdates.phonePeopleTopicUrl, client);
  return _json(200, {
    'person_id': person,
    'client_id': client,
    'username': account.username,
    'role': account.role,
    'can_add_people': account.canAddPeople,
  });
}

/// `POST /admin/phone-people/refuse`. The phone, when it listens as
/// itself, is told something changed ([LiveUpdates.nudge]).
Future<Response> refusePhonePersonHandler(
  Request request,
  FhirAntDb db, {
  LiveUpdates? live,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final ask = await _ask(request);
  if (ask is Response) return ask;
  final body = ask as Map<String, dynamic>;
  final person = body['person_id'] as String;
  final client = body['client_id'] as String;
  if (await db.personPhone(person, client) == null) {
    return _json(404, {'error': 'No phone asked for this person'});
  }
  // Refusing the only phone an administrator signs in by takes them out
  // of the count (review 2026-12-31: one administrator refused the
  // other's phone and then acted alone): asked for when two or more
  // count, refused when none would be left.
  final guard = await db.guardAdministrators(
    () => db.refusePersonPhone(person, client),
    mayAsk: true,
  );
  switch (guard.outcome) {
    case AdministratorsGuard.asks:
      return askAdminChange(
        request,
        db,
        kind: AdminChangeKind.refusePhone,
        target: await db.getUserByAccountKey(guard.lost.first.$1),
        targetName: guard.lost.map((a) => a.$2).join(', '),
        detail: {'person_id': person, 'client_id': client},
      );
    case AdministratorsGuard.lastAdministrator:
      return lastAdministratorAnswer;
    case AdministratorsGuard.made:
      return phoneRefused(person, client, live: live);
  }
}

/// Refuses the phone of an approved [AdminChangeKind.refusePhone]:
/// refused when none would be left who counts, 404 when the ask is gone.
Future<Response> applyPhoneRefusal(
  FhirAntDb db,
  Map<String, dynamic> detail, {
  LiveUpdates? live,
}) async {
  final person = detail['person_id'] as String;
  final client = detail['client_id'] as String;
  if (await db.personPhone(person, client) == null) {
    return _json(404, {'error': 'No phone asked for this person'});
  }
  final guard = await db.guardAdministrators(
    () => db.refusePersonPhone(person, client),
    mayAsk: false,
  );
  if (guard.outcome == AdministratorsGuard.lastAdministrator) {
    return lastAdministratorAnswer;
  }
  return phoneRefused(person, client, live: live);
}

/// What follows a refusal: the phone is told, and the answer.
Future<Response> phoneRefused(
  String person,
  String client, {
  LiveUpdates? live,
}) async {
  await live?.nudge(LiveUpdates.phonePeopleTopicUrl, client);
  return _json(200, {'person_id': person, 'client_id': client});
}
