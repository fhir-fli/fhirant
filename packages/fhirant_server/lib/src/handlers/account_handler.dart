import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/account_rules.dart';
import 'package:fhirant_server/src/auth/credential_check.dart';
import 'package:fhirant_server/src/auth/owner_claim.dart';
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/handlers/authorize_handler.dart'
    show redirectFormProblem;
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show AuditSubject, auditDescriptionKey, auditSubjectsKey;
import 'package:fhirant_server/src/sync/audit_forwarder.dart' show keepsRecords;
import 'package:fhirant_server/src/utils/breached_passwords.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/no_store.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:fhirant_server/src/utils/password_policy.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:shelf/shelf.dart';

/// Account management (REVIEW-2026-09-17 A14). Until this, no route changed
/// a password, deactivated an account, or changed a role or scopes: a
/// leaked password could only be fixed in the database.
///
/// Every change here that alters what the account can do — its password,
/// role, scopes or activation — also moves the account's token generation
/// on (`FhirAntDb.bumpTokenGeneration`), so every token issued before the
/// change stops working on its next use (OWASP Session Management Cheat
/// Sheet, "Renew the Session ID After Any Privilege Level Change";
/// `auth/token_bound.dart`). The password change answers with a fresh
/// token pair for the caller, as login does.
///
/// The admin routes require the admin role, as `/admin/unlock` does. The
/// administrator's own account can be changed by another administrator;
/// an administrator cannot deactivate or demote the last active
/// administrator, which would leave the server with nobody to run it.
///
/// A change that gives or takes administrator control — making an account
/// an administrator or an administrator not one, switching an
/// administrator off or on, resetting an administrator's password, or
/// approving the password an administrator's owner sent — is made by one
/// administrator only while fewer than two count
/// (`FhirAntDb.unlessTwoAdministrators`). With two or more it is kept for
/// another to approve (202, `FhirAntDb.askAdminChange`;
/// admin_change_handler.dart), so no administrator alone makes accounts
/// to stand for a second person or removes the others (Grey 2026-12-31).

/// `POST /auth/password`: the caller changes its own password. Body:
/// `current_password`, `new_password`. The current password is checked
/// through the one credential check (it counts failures and locks like a
/// login); the new one must meet the password policy.
Future<Response> changePasswordHandler(
  Request request,
  FhirAntDb dbInterface,
  JwtService jwtService, {
  BreachedPasswordLookup? breached,
  PasswordWatch? watch,
}) async {
  try {
    final authUser = request.context['auth_user'] as Map<String, dynamic>?;
    if (authUser == null) {
      return _json(401, {'error': 'Authentication required'});
    }
    final body = await _body(request);
    if (body == null) return _json(400, {'error': 'Invalid JSON body'});
    final current = body['current_password'];
    final next = body['new_password'];
    if (current is! String || next is! String) {
      return _json(
        400,
        {'error': 'current_password and new_password are required'},
      );
    }
    final policyError = await PasswordPolicy.check(next, breached: breached);
    if (policyError != null) return _json(400, {'error': policyError});

    final username = authUser['username'] as String? ?? '';
    final User user;
    switch (await checkCredentials(dbInterface, username, current)) {
      case CredentialOk(user: final u):
        user = u;
      case CredentialInvalid():
      case CredentialInactive():
      case CredentialLocked():
        // The same answer as a login, for the same reason (A12).
        return _json(401, {'error': 'Invalid username or password'});
    }

    await _setPassword(dbInterface, user.id, next);
    FhirantLogging().logInfo('Password changed for user ${user.id}');
    final changed = await _fresh(dbInterface, user.id);
    await tellWatch(watch, (w) => w.proven(changed, next));
    return Response.ok(
      jsonEncode(_tokenPair(jwtService, changed)),
      headers: jsonNoStoreHeaders,
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Password change failed', e, stackTrace);
    return _json(500, {'error': 'Password change failed'});
  }
}

/// `GET /admin/users`: every account, without its secrets.
Future<Response> listUsersHandler(
  Request request,
  FhirAntDb dbInterface,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final users = await dbInterface.getAllUsers();
  return Response.ok(
    jsonEncode({
      'users': [for (final u in users) _publicUser(u)],
    }),
  );
}

/// `POST /admin/users/<id>/password`: an administrator resets the
/// account's password. No body (or an empty JSON object): the
/// administrator neither chooses the new password nor is handed one. The
/// old password and every session from before stop working, and the
/// account waits for its owner to set their own (`auth/owner_claim.dart`;
/// OWASP ASVS 5.0.0 V6.4.6).
Future<Response> resetPasswordHandler(
  Request request,
  int userId,
  FhirAntDb dbInterface, {
  PasswordWatch? watch,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final user = await dbInterface.getUserById(userId);
  if (user == null) return _json(404, {'error': 'User not found'});
  // An administrator who reset its own password would lose its session and
  // have no way to approve its own new one; as the only administrator, the
  // server would be left with nobody who can sign in to run it (review of
  // fhirant #107). Its own password it changes as any caller does.
  final caller = request.context['auth_user'] as Map<String, dynamic>?;
  if (caller?['userId'] == userId) {
    return _json(409, {
      'error': 'An administrator cannot reset its own password; change it '
          'the way any user does, with the current one',
    });
  }
  final raw = await request.readAsString();
  if (raw.trim().isNotEmpty) {
    final Object? body;
    try {
      body = jsonDecode(raw);
    } on FormatException {
      return _json(400, {'error': 'Body must be a JSON object, or empty'});
    }
    if (body is! Map<String, dynamic>) {
      return _json(400, {'error': 'Body must be a JSON object, or empty'});
    }
    if (body.isNotEmpty) {
      return _json(400, {
        'error': "An administrator does not choose a user's password. Send "
            'no body: the user sets their own, and you approve it with the '
            'code they are shown.',
      });
    }
  }
  final none = await unusablePassword();
  final done = await _alone(
    dbInterface,
    user.role == 'admin',
    () => _resetWrite(dbInterface, userId, none),
  );
  if (done == false) return lastAdministratorAnswer;
  if (done == null) {
    return askAdminChange(
      request,
      dbInterface,
      kind: AdminChangeKind.reset,
      target: user,
      detail: const {},
    );
  }
  return resetDone(dbInterface, userId, watch: watch);
}

/// The password nobody holds, and the wait for its owner, that a reset
/// gives the account [userId]; false, and nothing written, for the last
/// administrator who counts (`FhirAntDb.awaitOwner`).
Future<bool> _resetWrite(
  FhirAntDb db,
  int userId,
  ({String hash, String salt}) none,
) =>
    db.awaitOwner(
      userId,
      none.hash,
      none.salt,
      DateTime.now().add(ownerWaitLifetime),
    );

/// Resets the password of [user], as asked for and approved
/// (admin_change_handler.dart).
Future<Response> applyReset(
  FhirAntDb db,
  User user, {
  PasswordWatch? watch,
}) async {
  if (!await _resetWrite(db, user.id, await unusablePassword())) {
    return lastAdministratorAnswer;
  }
  return resetDone(db, user.id, watch: watch);
}

/// The 409 for a change that would leave no administrator who counts.
Response get lastAdministratorAnswer => _json(409, {
      'error': 'That would leave no administrator who can sign in',
    });

/// What follows a reset of [userId]: its sessions end, and the answer.
Future<Response> resetDone(
  FhirAntDb db,
  int userId, {
  PasswordWatch? watch,
}) async {
  await db.bumpTokenGeneration(userId);
  FhirantLogging().logInfo('Password reset for user $userId by admin');
  final reset = await _fresh(db, userId);
  await tellWatch(watch, (w) => w.withdrawn(reset));
  return Response.ok(
    jsonEncode({
      'message': 'Password reset',
      ..._publicUser(reset),
    }),
  );
}

/// `POST /auth/claim`: the owner of an account waiting for them sets their
/// own password, from their own device. Body: `username`, `new_password`
/// (held to the password policy). The reply carries a code for the owner
/// to show the administrator, who approves with it
/// (`POST /admin/users/<id>/approve`; `auth/owner_claim.dart`).
///
/// The reply is the same whether or not the account exists and waits: a
/// different answer would tell anyone which accounts were just reset. For
/// an account that does not wait, the code is never stored and approves
/// nothing. The password is hashed either way, so the time taken does not
/// tell them apart. Rate-limited with the credential endpoints, and
/// recorded in the audit trail with the name sent.
Future<Response> claimHandler(
  Request request,
  FhirAntDb dbInterface, {
  BreachedPasswordLookup? breached,
}) async {
  try {
    final body = await _body(request);
    final username = body?['username'];
    final next = body?['new_password'];
    if (username is! String || next is! String) {
      return _json(400, {'error': 'username and new_password are required'});
    }
    final tried = {'attempted_username': username};
    final policyError = await PasswordPolicy.check(next, breached: breached);
    if (policyError != null) {
      return _json(400, {'error': policyError}).change(context: tried);
    }
    final salt = PasswordHasher.generateSalt();
    final hash = await PasswordHasher.hashPassword(next, salt);
    final code = newClaimCode();
    await dbInterface.holdClaim(
      username,
      hash,
      salt,
      canonicalClaimCode(code)!,
    );
    return Response(
      202,
      body: jsonEncode({
        'code': code,
        'message': 'Show this code to your administrator. Your password '
            'works once they approve it with the code. Sending a password '
            'again replaces this one and gives a new code.',
      }),
      headers: jsonNoStoreHeaders,
      context: tried,
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Password claim failed', e, stackTrace);
    return _json(500, {'error': 'Password claim failed'});
  }
}

/// `POST /admin/users/<id>/approve`: an administrator approves the
/// password the account's owner sent, with the code the owner was shown.
/// Body: `code` (dashes and case optional, RFC 8628 §6.1). A wrong code
/// drops the password the owner sent; they send it again for a new code.
Future<Response> approveClaimHandler(
  Request request,
  int userId,
  FhirAntDb dbInterface,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final body = await _body(request);
  final raw = body?['code'];
  if (raw is! String) return _json(400, {'error': 'code is required'});
  final code = canonicalClaimCode(raw);
  // Not a code at all is a typing slip: what the owner sent stays.
  if (code == null) return _json(400, {'error': 'That is not a code'});
  final user = await dbInterface.getUserById(userId);
  if (user == null) return _json(404, {'error': 'User not found'});
  final outcome = await _alone(
    dbInterface,
    user.role == 'admin' || accountInUse(user),
    () => dbInterface.approveClaim(userId, code),
  );
  if (outcome == null) {
    // What approving would answer comes now, a code that does not match
    // included (it drops what the owner sent, as always); the approval
    // itself waits for another administrator.
    final check = await dbInterface.approveClaim(userId, code, apply: false);
    if (check != ClaimApproval.approved) {
      return claimAnswer(dbInterface, userId, check);
    }
    return askAdminChange(
      request,
      dbInterface,
      kind: AdminChangeKind.claim,
      target: user,
      detail: {'code': code, 'administrator': user.role == 'admin'},
    );
  }
  return claimAnswer(dbInterface, userId, outcome);
}

/// Whether somebody has signed in to [user], or a phone was approved for
/// them: a new way to sign in to it is then approved by its owner or by a
/// second administrator, as for an administrator's. One administrator
/// reset a clinician's password, approved one of their own, and changed a
/// note the clinician had signed; and did the same with a phone of their
/// own approved as the clinician's (HIPAA review 2027-01-01).
///
/// NIST SP 800-63B-4 §4.1.2.1 (pages.nist.gov/800-63-4/sp800-63b.html,
/// read 2027-01-01): "When any new authenticator is bound to a subscriber
/// account, the CSP SHALL ensure that the process requires authentication
/// at either the maximum AAL currently available in the subscriber account
/// or the maximum AAL at which the new authenticator will be used,
/// whichever is lower."
///
/// An account has a person only from a phone's approval
/// (`FhirAntDb.approvePersonPhone`), and keeps them when the phone is
/// removed, so removing the phone first does not make it look unused.
bool accountInUse(User user) => user.personId != null || user.lastLogin != null;

/// Approves the password the owner of [user] sent, as asked for with
/// [code] and approved (admin_change_handler.dart). A code that no longer
/// matches, because the owner sent again since, drops nothing.
Future<Response> applyClaim(FhirAntDb db, User user, String code) async {
  final outcome = await db.approveClaim(user.id, code, dropOnWrongCode: false);
  if (outcome == ClaimApproval.wrongCode) {
    return _json(409, {
      'error': 'The owner sent a password again since this was asked; '
          'approve with the code they were shown then',
    });
  }
  return claimAnswer(db, user.id, outcome);
}

/// The answer to approving the password the owner of [userId] sent.
Future<Response> claimAnswer(
  FhirAntDb dbInterface,
  int userId,
  ClaimApproval outcome,
) async {
  switch (outcome) {
    case ClaimApproval.approved:
      await dbInterface.bumpTokenGeneration(userId);
      FhirantLogging().logInfo('Password of user $userId approved by admin');
      return Response.ok(
        jsonEncode(_publicUser(await _fresh(dbInterface, userId))),
      );
    case ClaimApproval.noAccount:
      return _json(404, {'error': 'User not found'});
    case ClaimApproval.notAwaiting:
      return _json(409, {
        'error': 'This account is not waiting for a password',
      });
    case ClaimApproval.expired:
      return _json(409, {
        'error': 'The wait for this account ran out; reset its password again',
      });
    case ClaimApproval.nothingSent:
      return _json(409, {
        'error': 'The owner has not sent a password yet',
      });
    case ClaimApproval.wrongCode:
      return _json(400, {
        'error': 'The code does not match. The password the owner sent was '
            'dropped; they send it again for a new code.',
      });
  }
}

/// `POST /admin/users/<id>/activate` and `/deactivate`.
Future<Response> setActiveHandler(
  Request request,
  int userId,
  FhirAntDb dbInterface, {
  required bool active,
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final user = await dbInterface.getUserById(userId);
  if (user == null) return _json(404, {'error': 'User not found'});
  final set = await _alone(
    dbInterface,
    user.role == 'admin' && user.active != active,
    () => _activeWrite(dbInterface, userId, active: active),
  );
  if (set == null) {
    return askAdminChange(
      request,
      dbInterface,
      kind: AdminChangeKind.active,
      target: user,
      detail: {'active': active},
    );
  }
  if (!set) return _lastActiveAdmin;
  return activeDone(
    dbInterface,
    userId,
    active: active,
    watch: watch,
    live: live,
  );
}

/// Switches the account [userId] on or off; false, with nothing changed,
/// for the last active administrator.
Future<bool> _activeWrite(
  FhirAntDb db,
  int userId, {
  required bool active,
}) async {
  if (!active) return db.deactivateUnlessLastAdmin(userId);
  await db.activateUser(userId);
  return true;
}

/// Switches [user] on or off, as asked for and approved
/// (admin_change_handler.dart).
Future<Response> applyActive(
  FhirAntDb db,
  User user, {
  required bool active,
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  if (!await _activeWrite(db, user.id, active: active)) {
    return _lastActiveAdmin;
  }
  return activeDone(db, user.id, active: active, watch: watch, live: live);
}

/// What follows switching [userId] on or off: its sessions end, its
/// phones are told, and the answer.
Future<Response> activeDone(
  FhirAntDb dbInterface,
  int userId, {
  required bool active,
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  await dbInterface.bumpTokenGeneration(userId);
  final updated = await _fresh(dbInterface, userId);
  FhirantLogging().logInfo(
    'User $userId ${active ? 'activated' : 'deactivated'} by admin',
  );
  if (!active) await tellWatch(watch, (w) => w.withdrawn(updated));
  // Each phone that asked for this person, listening as itself, is told
  // something changed: it signs them in again and learns which.
  final personId = updated.personId;
  if (live != null && personId != null) {
    for (final ask in await dbInterface.personPhones()) {
      if (ask.personId == personId) {
        await live.nudge(LiveUpdates.phonePeopleTopicUrl, ask.clientId);
      }
    }
  }
  return Response.ok(jsonEncode(_publicUser(updated)));
}

/// `PUT /admin/users/<id>/role`. Body: `role`, one of [validRoles].
Future<Response> setRoleHandler(
  Request request,
  int userId,
  FhirAntDb dbInterface, {
  PasswordWatch? watch,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final user = await dbInterface.getUserById(userId);
  if (user == null) return _json(404, {'error': 'User not found'});
  final body = await _body(request);
  final role = body?['role'];
  if (role is! String || !validRoles.contains(role)) {
    return _json(
      400,
      {'error': 'Invalid role. Must be one of: ${validRoles.join(', ')}'},
    );
  }
  final set = await _alone(
    dbInterface,
    (role == 'admin') != (user.role == 'admin'),
    () => _roleWrite(dbInterface, user, role),
  );
  if (set == null) {
    return askAdminChange(
      request,
      dbInterface,
      kind: AdminChangeKind.role,
      target: user,
      detail: {
        'role': role,
        // Made an administrator, the account signs in by its phones as
        // one: the approver sees each (review 2026-12-31: an
        // administrator's own device, approved alone as a clinician's
        // phone, came with an approval that named none).
        if (role == 'admin') 'phones': await phonesOf(dbInterface, user),
      },
    );
  }
  if (!set) return _lastActiveAdmin;
  return roleDone(dbInterface, user, role, watch: watch);
}

/// Gives [user] the role [role]; false, with nothing changed, for the
/// last administrator.
///
/// The scopes stored on an account at its registration are its role's
/// (register_handler.dart), and they stayed when the role changed: an
/// administrator made a clinician kept `system/*.*`, and a clinician made
/// an administrator was refused every approval (measured 2027-01-01). They
/// go with the old role. Scopes chosen for the account stay, unless they
/// are a former administrator's `system/` ones.
Future<bool> _roleWrite(FhirAntDb db, User user, String role) =>
    db.transaction(() async {
      if (!await db.setRoleUnlessLastAdmin(user.id, role)) return false;
      final stored = user.scopes;
      if (role == user.role || stored == null || stored.isEmpty) return true;
      final held = (jsonDecode(stored) as List).cast<String>();
      final was = SmartScopeEnforcer.defaultScopesForRole(user.role);
      if ((held.length == was.length && held.toSet().containsAll(was)) ||
          (role != 'admin' && held.any((s) => s.startsWith('system/')))) {
        await db.updateUserScopes(user.id, null);
      }
      return true;
    });

/// Gives [user] the role [role], as asked for and approved
/// (admin_change_handler.dart).
/// [phones] are those the approver saw ([phonesOf]); when the account
/// signs in by others now, nothing is made (409), to be asked again.
Future<Response> applyRole(
  FhirAntDb db,
  User user,
  String role, {
  List<Object?>? phones,
  PasswordWatch? watch,
}) async {
  if (phones != null &&
      jsonEncode(await phonesOf(db, user)) != jsonEncode(phones)) {
    return _json(409, {
      'error': 'The phones this account signs in by changed since this was '
          'asked; ask again',
    });
  }
  if (!await _roleWrite(db, user, role)) return _lastActiveAdmin;
  return roleDone(db, user, role, watch: watch);
}

/// The phones [user] signs in by: each approved for their person and
/// registered as a device, by id, name and when it was registered.
Future<List<Map<String, Object?>>> phonesOf(FhirAntDb db, User user) async {
  final person = user.personId;
  if (person == null) return const [];
  final phones = <Map<String, Object?>>[];
  for (final p in await db.personPhones()) {
    if (p.personId != person || p.status != PersonPhoneStatus.approved) {
      continue;
    }
    final client = await db.getOAuthClient(p.clientId);
    if (client == null || !client.device) continue;
    phones.add({
      'client_id': p.clientId,
      'name': client.name,
      'registered': client.registered.toUtc().toIso8601String(),
    });
  }
  phones.sort(
    (a, b) => (a['client_id']! as String).compareTo(b['client_id']! as String),
  );
  return phones;
}

/// What follows giving [user] the role [role]: its sessions end, and the
/// answer.
Future<Response> roleDone(
  FhirAntDb dbInterface,
  User user,
  String role, {
  PasswordWatch? watch,
}) async {
  final userId = user.id;
  await dbInterface.bumpTokenGeneration(userId);
  FhirantLogging().logInfo('Role of user $userId set to $role by admin');
  final changed = await _fresh(dbInterface, userId);
  if (role != user.role) {
    await tellWatch(watch, (w) => w.withdrawn(changed));
  }
  return Response.ok(jsonEncode(_publicUser(changed)));
}

/// `PUT /admin/users/<id>/scopes`. Body: `scopes`, an array of SMART
/// scopes, or null for the role's defaults.
Future<Response> setScopesHandler(
  Request request,
  int userId,
  FhirAntDb dbInterface,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final user = await dbInterface.getUserById(userId);
  if (user == null) return _json(404, {'error': 'User not found'});
  final body = await _body(request);
  if (body == null || !body.containsKey('scopes')) {
    return _json(400, {'error': 'scopes is required (an array, or null)'});
  }
  final raw = body['scopes'];
  if (raw != null) {
    final error = scopesError(raw);
    if (error != null) return _json(400, {'error': error});
  }
  final scopes = (raw as List?)?.cast<String>();
  // An administrator whose scopes another cut alone could list, approve
  // and undo nothing, and still counted (HIPAA review 2027-01-01).
  final set = await _alone(
    dbInterface,
    user.role == 'admin',
    () => _scopesWrite(dbInterface, userId, scopes),
  );
  if (set == null) {
    return askAdminChange(
      request,
      dbInterface,
      kind: AdminChangeKind.scopes,
      target: user,
      detail: {'scopes': scopes},
    );
  }
  if (!set) return lastAdministratorAnswer;
  return scopesDone(dbInterface, userId);
}

/// Gives the account [userId] [scopes] (null for its role's); false, with
/// nothing changed, when no administrator would be left who counts.
Future<bool> _scopesWrite(
  FhirAntDb db,
  int userId,
  List<String>? scopes,
) async {
  final guard = await db.guardAdministrators(
    () => db.updateUserScopes(
      userId,
      scopes == null ? null : jsonEncode(scopes),
    ),
    mayAsk: false,
  );
  return guard.outcome == AdministratorsGuard.made;
}

/// Gives [user] [scopes], as asked for and approved
/// (admin_change_handler.dart).
Future<Response> applyScopes(
  FhirAntDb db,
  User user,
  List<String>? scopes,
) async {
  if (!await _scopesWrite(db, user.id, scopes)) return lastAdministratorAnswer;
  return scopesDone(db, user.id);
}

/// What follows a change of scopes: the sessions end, and the answer.
Future<Response> scopesDone(FhirAntDb db, int userId) async {
  await db.bumpTokenGeneration(userId);
  FhirantLogging().logInfo('Scopes of user $userId changed by admin');
  return Response.ok(jsonEncode(_publicUser(await _fresh(db, userId))));
}

/// `PUT /admin/users/<id>/can-add-people`. Body: `can_add_people`, true
/// or false: whether the account may write other people's staff records
/// (`User.canAddPeople`). Its sessions end, as for a role change.
Future<Response> setCanAddPeopleHandler(
  Request request,
  int userId,
  FhirAntDb dbInterface,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final user = await dbInterface.getUserById(userId);
  if (user == null) return _json(404, {'error': 'User not found'});
  final body = await _body(request);
  final value = body?['can_add_people'];
  if (value is! bool) {
    return _json(400, {'error': 'can_add_people is required (true or false)'});
  }
  await dbInterface.setCanAddPeople(userId, value);
  await dbInterface.bumpTokenGeneration(userId);
  FhirantLogging().logInfo(
    'User $userId ${value ? 'may' : 'may not'} add people, set by admin',
  );
  return Response.ok(
    jsonEncode(_publicUser(await _fresh(dbInterface, userId))),
  );
}

/// Runs [write] when the change does not give or take administrator
/// control ([gated] false), or while fewer than two administrators count
/// (`FhirAntDb.unlessTwoAdministrators`); null, with nothing run, when it
/// is to be asked for instead ([askAdminChange]).
Future<T?> _alone<T extends Object>(
  FhirAntDb db,
  bool gated,
  Future<T> Function() write,
) =>
    gated ? db.unlessTwoAdministrators(write) : write();

/// The account [request] is made as, or null when it is made as none here
/// (authentication is off, or a device or app signed in as itself).
Future<User?> callerAccount(Request request, FhirAntDb db) async {
  final caller = request.context['auth_user'];
  final id = caller is Map<String, dynamic> ? caller['userId'] : null;
  if (id is! int || id < 0) return null;
  return db.getUserById(id);
}

/// Keeps the change for another administrator to approve, as asked by the
/// account [request] is made as, and answers 202 with it
/// (`FhirAntDb.askAdminChange`). [target] is the account it changes, null
/// for a phone's person who has none yet ([targetName] then names them).
Future<Response> askAdminChange(
  Request request,
  FhirAntDb db, {
  required AdminChangeKind kind,
  required User? target,
  String? targetName,
  required Map<String, dynamic> detail,
}) async {
  final by = await callerAccount(request, db);
  if (by == null) {
    return _json(403, {
      'error': 'A change to the administrators is asked for from an '
          "administrator's own account",
    });
  }
  final change = await db.askAdminChange(
    kind: kind,
    targetKey: target?.accountKey,
    targetName: targetName ?? target?.username ?? '',
    detail: detail,
    by: by.accountKey,
    byName: by.username,
  );
  FhirantLogging().logInfo(
    'Change ${change.id} (${kind.name}) to ${change.targetName} asked by '
    '${by.username}; another administrator approves it',
  );
  return _json(202, {
    'message': kind.isWayIn && target != null
        ? 'The owner of the account, or another administrator, approves '
            'this before it is made'
        : 'Another administrator approves this before it is made',
    'change': adminChangeJson(change),
  }).change(
    context: {
      auditDescriptionKey: 'Asked change ${change.id}: '
          '${describeAdminChange(change)}',
      auditSubjectsKey: await subjectsOfChange(db, change),
    },
  );
}

/// What [c] does, in a line, for the access log.
String describeAdminChange(AdminChange c) {
  // A new way in is asked for an account of any role; the other changes
  // are all to administrators.
  final admin = c.detail['administrator'] == false ? '' : ', an administrator';
  final who = c.targetName;
  return switch (c.kind) {
    AdminChangeKind.role => c.detail['role'] == 'admin'
        ? 'make $who an administrator${_phonesNamed(c.detail['phones'])}'
        : 'make $who ${c.detail['role']}, not an administrator',
    AdminChangeKind.active => c.detail['active'] == true
        ? 'switch on $who, an administrator'
        : 'switch off $who, an administrator',
    AdminChangeKind.reset => 'reset the password of $who, an administrator',
    AdminChangeKind.claim => 'approve the password $who sent$admin',
    AdminChangeKind.phone =>
      'let phone ${c.detail['client_id']} sync as $who$admin',
    AdminChangeKind.scopes => 'give $who, an administrator, '
        '${_scopesNamed(c.detail['scopes'])}',
    AdminChangeKind.relay => 'let ${c.detail['client_id']} ($who) send '
        "other people's records here",
    AdminChangeKind.refusePhone => 'refuse phone ${c.detail['client_id']}, '
        'the only one $who, an administrator, signs in by',
    AdminChangeKind.removePhone => 'remove app ${c.detail['client_id']}, '
        'the only phone $who, an administrator, signs in by',
    AdminChangeKind.changeClient => 'change app ${c.detail['client_id']}, '
        'the only phone $who, an administrator, signs in by: a new key or '
        'no longer a phone',
  };
}

String _scopesNamed(Object? scopes) => scopes is List
    ? 'the scopes ${scopes.isEmpty ? '(none)' : scopes.join(' ')}'
    : "the administrator's own scopes";

/// ", who signs in by the phones …" for the phones of a change, or
/// nothing when there are none.
String _phonesNamed(Object? phones) {
  if (phones is! List || phones.isEmpty) return '';
  final named = [
    for (final p in phones.cast<Map<String, Object?>>())
      '${p['name']} (${p['client_id']})',
  ];
  return ', who signs in by the phones ${named.join(', ')}';
}

/// The accounts and the app [c] is about, for the access log
/// ([auditSubjectsKey]).
Future<List<AuditSubject>> subjectsOfChange(FhirAntDb db, AdminChange c) async {
  final client = c.detail['client_id'];
  final person = c.detail['person_id'];
  final accounts = [
    for (final key in c.targets)
      if (await db.getUserByAccountKey(key) case final user?) user,
  ];
  return [
    for (final user in accounts) AuditSubject.account(user),
    if (accounts.isEmpty && person is String)
      AuditSubject.person(person, c.targetName),
    if (client is String) await appSubject(db, client),
  ];
}

/// The app or phone [clientId], for the access log: with its name while
/// it is registered.
Future<AuditSubject> appSubject(FhirAntDb db, String clientId) async =>
    AuditSubject.app(clientId, (await db.getOAuthClient(clientId))?.name);

/// A waiting change as the routes show it. A password approval's code is
/// not shown: it is the owner's. Nor are account keys. With [viewer], the
/// account it is shown to, whether they may cancel it
/// (`FhirAntDb.mayCancelAdminChange`).
Map<String, dynamic> adminChangeJson(AdminChange c, {User? viewer}) => {
      'id': c.id,
      'kind': c.kind.name,
      'target': c.targetName,
      'detail': {
        for (final e in c.detail.entries)
          if (e.key != 'code' && e.key != 'targets') e.key: e.value,
      },
      if (viewer != null)
        'may_cancel': FhirAntDb.mayCancelAdminChange(c, viewer.accountKey),
      'requested_by': c.requestedByName,
      'requested_at': c.requestedAt.toUtc().toIso8601String(),
      'ends_at':
          c.requestedAt.add(AdminChange.lifetime).toUtc().toIso8601String(),
    };

/// The 403 for a caller who is not an administrator, or null for one.
Response? requireAdmin(Request request) {
  final authUser = request.context['auth_user'] as Map<String, dynamic>?;
  if (authUser == null || authUser['role'] != 'admin') {
    return _json(403, {'error': 'Only administrators can manage accounts'});
  }
  return null;
}

/// The refusal when the account is the last active administrator:
/// deactivating or demoting it would leave nobody who can manage the
/// server. The store checks and changes in one statement
/// (`setRoleUnlessLastAdmin`, `deactivateUnlessLastAdmin`); the count and
/// the change were separate, and two admins demoting each other at once
/// left none (REVIEW-2026-10-17, ASVS 5.0.0 V15.4.2).
Response get _lastActiveAdmin => _json(
      409,
      {'error': 'This is the last active administrator; add another first'},
    );

Future<void> _setPassword(FhirAntDb db, int userId, String password) async {
  final salt = PasswordHasher.generateSalt();
  await db.updatePassword(
    userId,
    await PasswordHasher.hashPassword(password, salt),
    salt,
  );
  await db.bumpTokenGeneration(userId);
}

Future<User> _fresh(FhirAntDb db, int userId) async =>
    (await db.getUserById(userId))!;

Map<String, dynamic> _publicUser(User u) => {
      'id': u.id,
      'username': u.username,
      'role': u.role,
      'active': u.active,
      'scopes': SmartScopeEnforcer.heldScopes(u),
      'can_add_people': u.canAddPeople,
      if (u.patientId != null) 'patient': u.patientId,
      'locked': u.lockedUntil != null && u.lockedUntil!.isAfter(DateTime.now()),
      if (u.awaitingOwnerUntil != null)
        'awaiting_owner_until': u.awaitingOwnerUntil!.toUtc().toIso8601String(),
      if (u.awaitingOwnerUntil != null) 'password_sent': u.claimSent,
      if (u.lastLogin != null) 'last_login': u.lastLogin!.toIso8601String(),
    };

/// A fresh token pair for [user], as login issues it.
Map<String, dynamic> _tokenPair(JwtService jwtService, User user) {
  final scopes = SmartScopeEnforcer.heldScopes(user);
  final session = jwtService.issueSession(user, scopes: scopes);
  return {
    'token': session.access,
    'refresh_token': session.refresh,
    'token_type': 'Bearer',
    'username': user.username,
    'role': user.role,
    'scopes': scopes,
    if (user.patientId != null) 'patient': user.patientId,
  };
}

/// The JSON object in the body, or null when the body is not one (the
/// caller's 400). Only a parse failure is null; this used to swallow
/// every failure.
Future<Map<String, dynamic>?> _body(Request request) async {
  try {
    final decoded = jsonDecode(await request.readAsString());
    return decoded is Map<String, dynamic> ? decoded : null;
  } on FormatException {
    return null;
  }
}

Response _json(int status, Map<String, dynamic> body) =>
    Response(status, body: jsonEncode(body));

// ── Registered apps (OAuth clients) ──────────────────────────────────────

/// `GET /admin/clients`: every app registered to sign people in, with its
/// addresses.
Future<Response> listClientsHandler(Request request, FhirAntDb db) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  return Response.ok(
    jsonEncode({
      'apps': [for (final c in await db.getOAuthClients()) _publicClient(c)],
    }),
  );
}

/// `PUT /admin/clients/<clientId>`: registers an app, or changes one. The
/// body is `name` (for people) and `redirect_uris`, every address the app
/// may be sent back to after sign-in; the list replaces the one held.
///
/// `"device": true` registers a phone of this server ([OAuthClient.device]):
/// it signs in as itself with a key set, and is never given this server's
/// own authority, whatever `system/*` scope it holds (deviceRole,
/// SmartScopeEnforcer.isSystemAuthorized).
///
/// `"audit_forwarder": true` lets the app send AuditEvents naming other
/// devices, not only itself ([OAuthClient.auditForwarder], audit_feed.dart):
/// the server on the ground, registered at the cloud server, passing its
/// phones' access logs on. Only an administrator grants it, here; it too
/// signs in as itself.
///
/// An app that signs in as itself (SMART Backend Services; a phone sending
/// its access log) gives instead, or as well, its public key set, by value
/// (`jwks`, a JWK Set) or by address (`jwks_uri`), and `system_scopes`, the
/// scopes it may be granted. SMART App Launch 2.2.0
/// client-confidential-asymmetric.html (read 2026-12-06): servers "SHALL
/// support registration of client JWKs using both of the following
/// techniques"; "each JWK SHALL represent an asymmetric key by including
/// `kty` and `kid` properties"; an RSA key "SHALL include `n` and `e`", an
/// EC key "`crv`, `x`, and `y`"; the address "SHALL be accessible via TLS".
///
/// OWASP ASVS 5.0.0 V10.4.1 (0x19-V10-OAuth-and-OIDC.md at tag v5.0.0,
/// read 2026-11-22, verbatim): "Verify that the authorization server
/// validates redirect URIs based on a client-specific allowlist of
/// pre-registered URIs using exact string comparison." Each address must
/// be one `/auth/authorize` would accept (`redirectFormProblem`). The
/// client_id is RFC 6749 Appendix A.1 (rfc6749.txt, read 2026-11-22):
/// `client-id = *VSCHAR`, `VSCHAR = %x20-7E`; here 1 to 200 of them.
Future<Response> putClientHandler(
  Request request,
  String clientId,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final idError = clientIdError(clientId);
  if (idError != null) return _json(400, {'error': idError});
  final body = await _body(request);
  if (body == null) {
    return _json(400, {'error': 'The body must be a JSON object'});
  }
  final name = body['name'];
  if (name is! String || name.trim().isEmpty) {
    return _json(400, {'error': 'name is required'});
  }
  final keys = appKeysProblem(body);
  if (keys.problem != null) return _json(400, {'error': keys.problem});
  final signsInAsItself = keys.jwks != null || keys.jwksUri != null;
  final device = body['device'] ?? false;
  if (device is! bool) {
    return _json(400, {'error': 'device must be true or false'});
  }
  if (device && !signsInAsItself) {
    return _json(400, {
      'error': 'A device signs in as itself: give its key set (jwks or '
          'jwks_uri) and system_scopes',
    });
  }
  final forwarder = body['audit_forwarder'] ?? false;
  if (forwarder is! bool) {
    return _json(400, {'error': 'audit_forwarder must be true or false'});
  }
  if (forwarder && !signsInAsItself) {
    return _json(400, {
      'error': 'An app that passes on access logs signs in as itself: give '
          'its key set (jwks or jwks_uri) and system_scopes',
    });
  }
  final raw =
      body['redirect_uris'] ?? (signsInAsItself ? const <String>[] : null);
  if (raw is! List ||
      (raw.isEmpty && !signsInAsItself) ||
      raw.any((u) => u is! String)) {
    return _json(400, {
      'error': 'redirect_uris is required: at least one address, unless the '
          'app signs in as itself (jwks or jwks_uri)',
    });
  }
  final uris = raw.cast<String>().map((u) => u.trim()).toList();
  for (final u in uris) {
    final problem = redirectFormProblem(u);
    if (problem != null) return _json(400, {'error': '$problem: $u'});
  }
  final was = await db.getOAuthClient(clientId);
  final put = <String, dynamic>{
    'name': name.trim(),
    'redirect_uris': uris,
    'jwks': keys.jwks,
    'jwks_uri': keys.jwksUri,
    'system_scopes': keys.systemScopes,
    'device': device,
    'audit_forwarder': forwarder,
  };
  // A new key, or no longer a device, ends the person sign-ins of the
  // phone (FhirAntDb.putOAuthClient): taking out an administrator who
  // signs in by it alone is asked for when two or more count, refused
  // when none would be left (review 2026-12-31).
  //
  // The phone of an administrator who has a password too is changed,
  // removed and refused (refusePhonePersonHandler) at once: they still
  // sign in and still count, and a lost phone cannot wait a day. NIST SP
  // 800-63B-4 §4.3 (pages.nist.gov/800-63-4/sp800-63b.html, read
  // 2027-01-01): "The CSP SHALL suspend, invalidate, or destroy
  // compromised authenticators from the subscriber's account promptly
  // following compromise detection", and "The consequences of not
  // invalidating a compromised authenticator are usually more significant
  // than the denial-of-service potential of invalidating one in error."
  Future<({AdministratorsGuard outcome, List<(String, String)> lost})>
      write() => db.guardAdministrators(
            () => _putClient(db, clientId, put),
            mayAsk: true,
          );
  // A device that sends other people's records here is not asked who
  // wrote a note (request_authorization.dart _relaysRecords): one
  // administrator registered one of their own and changed a clinician's
  // signed note as it (HIPAA review 2027-01-01).
  final relays = _relays(
    device: device,
    scopes: keys.systemScopes,
  );
  final relayed = was != null &&
      _relays(device: was.device, scopes: was.systemScopes) &&
      was.jwks == keys.jwks &&
      was.jwksUri == keys.jwksUri;
  final guard = await _alone(db, relays && !relayed, write);
  if (guard == null) {
    return askAdminChange(
      request,
      db,
      kind: AdminChangeKind.relay,
      target: null,
      targetName: name.trim(),
      detail: {
        'client_id': clientId,
        'registered': was?.registered.millisecondsSinceEpoch,
        'was': was == null ? null : _registration(was),
        'put': put,
      },
    );
  }
  switch (guard.outcome) {
    case AdministratorsGuard.asks:
      return askAdminChange(
        request,
        db,
        kind: AdminChangeKind.changeClient,
        target: await db.getUserByAccountKey(guard.lost.first.$1),
        targetName: _names(guard.lost),
        detail: {
          'client_id': clientId,
          'registered': was!.registered.millisecondsSinceEpoch,
          'was': _registration(was),
          'put': put,
          'targets': _keys(guard.lost),
        },
      );
    case AdministratorsGuard.lastAdministrator:
      return lastAdministratorAnswer;
    case AdministratorsGuard.made:
      FhirantLogging().logInfo(
        'App ${was != null ? 'changed' : 'registered'} by admin',
      );
      return _json(
        was != null ? 200 : 201,
        _publicClient((await db.getOAuthClient(clientId))!),
      );
  }
}

/// Whether a registration is a device that sends other people's records
/// (audit_forwarder.dart [keepsRecords]).
bool _relays({required bool device, required List<String> scopes}) =>
    device && keepsRecords(scopes);

/// Writes the registration [put] of [clientId].
Future<void> _putClient(
  FhirAntDb db,
  String clientId,
  Map<String, dynamic> put,
) =>
    db.putOAuthClient(
      clientId,
      name: put['name'] as String,
      redirectUris: (put['redirect_uris'] as List).cast<String>(),
      jwks: put['jwks'] as String?,
      jwksUri: put['jwks_uri'] as String?,
      systemScopes: (put['system_scopes'] as List).cast<String>(),
      device: put['device'] as bool,
      auditForwarder: put['audit_forwarder'] as bool,
    );

/// What of [c] decides who signs in by it, to check an approval against.
Map<String, dynamic> _registration(OAuthClient c) => {
      'jwks': c.jwks,
      'jwks_uri': c.jwksUri,
      'device': c.device,
    };

/// The keys of [accounts], for a change about each.
List<String> _keys(List<(String, String)> accounts) =>
    [for (final a in accounts) a.$1];

/// The usernames of [accounts], for a change that names each.
String _names(List<(String, String)> accounts) =>
    accounts.map((a) => a.$2).join(', ');

/// Whether the registration of [clientId] is still the one [detail] was
/// asked about: not removed and registered again, nor changed since.
Future<bool> _sameRegistration(
  FhirAntDb db,
  String clientId,
  Map<String, dynamic> detail,
) async {
  final now = await db.getOAuthClient(clientId);
  if (now == null) return detail['registered'] == null;
  if (now.registered.millisecondsSinceEpoch != detail['registered']) {
    return false;
  }
  final was = detail['was'];
  if (was is! Map) return true;
  final current = _registration(now);
  return current.keys.every((k) => current[k] == was[k]);
}

/// Makes the approved [AdminChangeKind.changeClient] or
/// [AdminChangeKind.relay] of [detail]: 409
/// when the registration changed since it was asked, or none would be
/// left who counts.
Future<Response> applyClientChange(
  FhirAntDb db,
  Map<String, dynamic> detail,
) async {
  final clientId = detail['client_id'] as String;
  if (!await _sameRegistration(db, clientId, detail)) {
    return _json(409, {
      'error': 'The app was changed or registered again since this was '
          'asked; ask again',
    });
  }
  final guard = await db.guardAdministrators(
    () => _putClient(
      db,
      clientId,
      (detail['put'] as Map).cast<String, dynamic>(),
    ),
    mayAsk: false,
  );
  if (guard.outcome == AdministratorsGuard.lastAdministrator) {
    return lastAdministratorAnswer;
  }
  FhirantLogging().logInfo('App changed by admin');
  return _json(200, _publicClient((await db.getOAuthClient(clientId))!));
}

/// `DELETE /admin/clients/<clientId>`: removes an app. Its addresses and
/// unused authorization codes go, and its sessions are refused from then
/// on (`tokenAppRemoved`).
Future<Response> deleteClientHandler(
  Request request,
  String clientId,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  if (!await db.isOAuthClientRegistered(clientId)) {
    return _json(404, {'error': 'No app is registered as "$clientId"'});
  }
  // Removing a phone drops what it was approved to sync as: removing the
  // only phone an administrator signs in by takes them out of the count
  // (review 2026-12-31), so it is asked for when two or more count, and
  // refused when none would be left.
  final guard = await db.guardAdministrators(
    () => db.deleteOAuthClient(clientId),
    mayAsk: true,
  );
  switch (guard.outcome) {
    case AdministratorsGuard.asks:
      return askAdminChange(
        request,
        db,
        kind: AdminChangeKind.removePhone,
        target: await db.getUserByAccountKey(guard.lost.first.$1),
        targetName: _names(guard.lost),
        detail: {
          'client_id': clientId,
          'registered': (await db.getOAuthClient(clientId))!
              .registered
              .millisecondsSinceEpoch,
          'targets': _keys(guard.lost),
        },
      );
    case AdministratorsGuard.lastAdministrator:
      return lastAdministratorAnswer;
    case AdministratorsGuard.made:
      FhirantLogging().logInfo('App removed by admin');
      return Response(204);
  }
}

/// Removes the app of an approved [AdminChangeKind.removePhone] of
/// [detail]: refused when none would be left who counts, 404 when it is
/// gone, 409 when another has been registered under its id since.
Future<Response> applyClientRemoval(
  FhirAntDb db,
  Map<String, dynamic> detail,
) async {
  final clientId = detail['client_id'] as String;
  if (!await db.isOAuthClientRegistered(clientId)) {
    return _json(404, {'error': 'No app is registered as "$clientId"'});
  }
  if (!await _sameRegistration(db, clientId, detail)) {
    return _json(409, {
      'error': 'Another app has been registered as "$clientId" since this '
          'was asked; ask again',
    });
  }
  final guard = await db.guardAdministrators(
    () => db.deleteOAuthClient(clientId),
    mayAsk: false,
  );
  if (guard.outcome == AdministratorsGuard.lastAdministrator) {
    return lastAdministratorAnswer;
  }
  FhirantLogging().logInfo('App removed by admin');
  return Response(204);
}

/// The key set and system scopes of an app that signs in as itself, from a
/// registration [body], or why they cannot be registered. All three are
/// absent for an app that only signs people in.
({String? problem, String? jwks, String? jwksUri, List<String> systemScopes})
    appKeysProblem(Map<String, dynamic> body) {
  ({
    String? problem,
    String? jwks,
    String? jwksUri,
    List<String> systemScopes
  }) no(String problem) =>
      (problem: problem, jwks: null, jwksUri: null, systemScopes: const []);
  final jwks = body['jwks'];
  final jwksUri = body['jwks_uri'];
  final scopes = body['system_scopes'];
  if (jwks == null && jwksUri == null) {
    if (scopes != null) {
      return no('system_scopes needs a key set: jwks or jwks_uri');
    }
    return (problem: null, jwks: null, jwksUri: null, systemScopes: const []);
  }
  if (jwks != null && jwksUri != null) {
    return no('Give the key set one way: jwks or jwks_uri, not both');
  }
  String? uri;
  if (jwksUri != null) {
    final parsed = jwksUri is String ? Uri.tryParse(jwksUri.trim()) : null;
    if (parsed == null || parsed.scheme != 'https' || parsed.host.isEmpty) {
      return no('jwks_uri must be an https address');
    }
    uri = parsed.toString();
  }
  String? set;
  if (jwks != null) {
    final listed = jwks is Map<String, dynamic> ? jwks['keys'] : null;
    if (listed is! List || listed.isEmpty) {
      return no('jwks must be a JWK Set: an object with a non-empty "keys"');
    }
    final kids = <String>{};
    for (final k in listed) {
      if (k is! Map<String, dynamic>) return no('each key must be an object');
      final kid = k['kid'];
      if (kid is! String || kid.isEmpty) return no('each key needs a kid');
      if (!kids.add(kid)) return no('kid "$kid" appears twice in the set');
      if (k.containsKey('d')) {
        return no('key "$kid" is a private key; register the public key');
      }
      switch (k['kty']) {
        case 'RSA':
          if (k['n'] is! String || k['e'] is! String) {
            return no('RSA key "$kid" needs n and e');
          }
        case 'EC':
          if (k['crv'] is! String || k['x'] is! String || k['y'] is! String) {
            return no('EC key "$kid" needs crv, x and y');
          }
        default:
          return no('key "$kid" must have kty RSA or EC');
      }
    }
    set = jsonEncode(jwks);
  }
  if (scopes is! List || scopes.isEmpty || scopes.any((s) => s is! String)) {
    return no('system_scopes is required: the system/ scopes the app may '
        'be granted');
  }
  for (final s in scopes.cast<String>()) {
    if (SmartScope.parse(s)?.context != 'system') {
      return no('"$s" is not a system/ scope');
    }
  }
  return (
    problem: null,
    jwks: set,
    jwksUri: uri,
    systemScopes: scopes.cast<String>(),
  );
}

/// Why [clientId] cannot be a client_id, or null.
String? clientIdError(String clientId) {
  if (clientId.isEmpty || clientId.length > 200) {
    return 'client_id must be 1 to 200 characters';
  }
  if (clientId.codeUnits.any((c) => c < 0x20 || c > 0x7E)) {
    return 'client_id may hold only printable ASCII (RFC 6749 Appendix A.1)';
  }
  return null;
}

Map<String, dynamic> _publicClient(OAuthClient c) => {
      'client_id': c.clientId,
      'name': c.name,
      'registered': c.registered.toIso8601String(),
      'redirect_uris': c.redirectUris,
      if (c.jwks != null) 'jwks': jsonDecode(c.jwks!),
      if (c.jwksUri != null) 'jwks_uri': c.jwksUri,
      if (c.systemScopes.isNotEmpty) 'system_scopes': c.systemScopes,
      if (c.device) 'device': true,
      if (c.auditForwarder) 'audit_forwarder': true,
    };
