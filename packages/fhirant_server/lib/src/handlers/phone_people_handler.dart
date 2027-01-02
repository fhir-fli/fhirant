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
    show
        accountInUse,
        appSubject,
        askAdminChange,
        lastAdministratorAnswer,
        requireAdmin;
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show AuditSubject, auditSubjectsKey;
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

/// The person and the phone [body] names, for the access log.
Future<List<AuditSubject>> _subjects(
  FhirAntDb db,
  Map<String, dynamic> body,
) async {
  final person = body['person_id'] as String;
  final client = body['client_id'] as String;
  final account = await db.getUserByPersonId(person);
  return [
    if (account == null)
      AuditSubject.person(person, (await db.personPhone(person, client))?.name)
    else
      AuditSubject.account(account),
    await appSubject(db, client),
  ];
}

/// `POST /admin/phone-people/approve`. The phone, when it listens as
/// itself, is told something changed ([LiveUpdates.nudge]).
///
/// A phone let sync as an administrator — a person whose account here is
/// one, or is made one by this approval — signs in as that administrator.
/// So does one let sync as anybody else who has an account already. While
/// two or more administrators count, those approvals are kept for another
/// to approve, or for the account's owner (202; account_handler.dart,
/// askAdminChange, [accountInUse]).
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
  final answer = await _approvePhonePerson(request, db, body, live: live);
  return answer.change(
    context: {auditSubjectsKey: await _subjects(db, body)},
  );
}

Future<Response> _approvePhonePerson(
  Request request,
  FhirAntDb db,
  Map<String, dynamic> body, {
  LiveUpdates? live,
}) async {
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
  final password = await unusablePassword();
  // Read and made in one transaction: a phone given a new key meanwhile
  // asks again, and an approval meant for the old one let it in (review
  // 2027-01-01).
  final (:asked, :existing, :account, :registration) =
      await db.transaction(() async {
    final asked = await db.personPhone(person, client);
    final existing = await db.getUserByPersonId(person);
    Future<User> write() => db.approvePersonPhone(
          person,
          client,
          passwordHash: password.hash,
          salt: password.salt,
          role: role,
          canAddPeople: canAddPeople,
        );
    // A phone for somebody who has an account already is a new way to
    // sign in to it ([accountInUse]): their own yes, or a second
    // administrator. A phone approved already is no new one.
    final gated = (existing?.role ?? role) == 'admin' ||
        (existing != null && asked?.status != PersonPhoneStatus.approved);
    return (
      asked: asked,
      existing: existing,
      account: asked == null
          ? null
          : gated
              ? await db.unlessTwoAdministrators(write)
              : await write(),
      registration: await _registrationOf(db, client),
    );
  });
  if (asked == null) {
    return _json(404, {'error': 'No phone asked for this person'});
  }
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
        'administrator': (existing?.role ?? role) == 'admin',
        'registration': registration,
      },
    );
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
  final password = await unusablePassword();
  // Checked and made in one transaction, as above.
  final (:asks, :same, :account) = await db.transaction(() async {
    final asks = await db.personPhone(person, client) != null;
    // The phone the approver saw: a new key, or another phone under its
    // id, is not what they said yes to.
    final same = !detail.containsKey('registration') ||
        jsonEncode(await _registrationOf(db, client)) ==
            jsonEncode(detail['registration']);
    return (
      asks: asks,
      same: same,
      account: asks && same
          ? await db.approvePersonPhone(
              person,
              client,
              passwordHash: password.hash,
              salt: password.salt,
              role: detail['role'] as String,
              canAddPeople: detail['can_add_people'] as bool,
            )
          : null,
    );
  });
  if (!asks) {
    return _json(404, {'error': 'No phone asks for this person now'});
  }
  if (!same || account == null) {
    return _json(409, {
      'error': 'The phone was registered again or changed since this was '
          'asked; ask again',
    });
  }
  return phoneApproved(db, person, client, account, live: live);
}

/// What decides who signs in by the phone [client], and its name; null
/// while it is not registered.
Future<Map<String, Object?>?> _registrationOf(
  FhirAntDb db,
  String client,
) async {
  final c = await db.getOAuthClient(client);
  return c == null
      ? null
      : {
          'name': c.name,
          'registered': c.registered.millisecondsSinceEpoch,
          'jwks': c.jwks,
          'jwks_uri': c.jwksUri,
          'device': c.device,
        };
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
  final answer = await _refusePhonePerson(request, db, body, live: live);
  return answer.change(
    context: {auditSubjectsKey: await _subjects(db, body)},
  );
}

Future<Response> _refusePhonePerson(
  Request request,
  FhirAntDb db,
  Map<String, dynamic> body, {
  LiveUpdates? live,
}) async {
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
        detail: {
          'person_id': person,
          'client_id': client,
          'targets': [for (final a in guard.lost) a.$1],
        },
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
