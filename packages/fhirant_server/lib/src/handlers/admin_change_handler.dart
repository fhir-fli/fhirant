import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart';
import 'package:fhirant_server/src/handlers/phone_people_handler.dart'
    show applyPhoneApproval, applyPhoneRefusal;
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show auditDescriptionKey, auditSubjectsKey;
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:shelf/shelf.dart';

/// The changes to the administrators that wait for a second
/// administrator's approval (`FhirAntDb.askAdminChange`; Grey 2026-12-31).
///
/// With two or more administrators who count, one asks (202 from the
/// account and phone routes) and another approves here. The one who asked
/// may not approve; the account the change is about may, when it can sign
/// in, as its own consent. The one who asked cancels, or an administrator
/// it is not about. A change ends 24 hours after it was asked
/// ([AdminChange.lifetime]).
///
/// A new way to sign in to an account in use (another phone, or a new
/// password after a reset) is asked for the same way, whatever the
/// account's role, and its owner may approve or refuse it at
/// `/auth/changes`.

/// `GET /admin/changes`: every change that waits, oldest first.
Future<Response> listAdminChangesHandler(
  Request request,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  return _json(200, {
    'changes': await _changesFor(request, db),
  });
}

Future<List<Map<String, dynamic>>> _changesFor(
  Request request,
  FhirAntDb db,
) async {
  final viewer = await callerAccount(request, db);
  return [
    for (final c in await db.adminChanges()) adminChangeJson(c, viewer: viewer),
  ];
}

/// `POST /admin/changes/<id>/approve`: another administrator approves the
/// change [id], and it is made now, as the route that asked for it would
/// have made it (its answer is that route's). 404 when none waits by that
/// number; 403 for the one who asked, and for an account that is not an
/// administrator who counts.
///
/// What waits of the access log is sent to the receiving server first,
/// the ask included, as for a change of the receiving server
/// (audit_forwarding_handler.dart): who changed the administrators is on
/// record where this server cannot take it back. A receiving server that
/// cannot be reached does not hold the change up.
Future<Response> approveAdminChangeHandler(
  Request request,
  String rawId,
  FhirAntDb db,
  AuditForwarder forwarder, {
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final id = int.tryParse(rawId);
  if (id == null) return _json(404, {'error': 'No such change waits'});
  final by = await callerAccount(request, db);
  if (by == null) {
    return _json(403, {
      'error': 'A change to the administrators is approved from an '
          "administrator's own account",
    });
  }
  // An app somebody let in does not say yes for them, as at
  // [approveOwnChangeHandler].
  if (await _owner(request, db) == null) {
    return _json(403, {
      'error': 'Approve it signed in with your password here, or on a phone '
          'already approved for you, not through an app',
    });
  }
  await forwarder.run();
  final taken = await db.takeAdminChange(id, by: by.accountKey);
  switch (taken.outcome) {
    case AdminChangeTake.none:
      return _json(404, {
        'error': 'No such change waits: it was approved, cancelled, or '
            'ended 24 hours after it was asked',
      });
    case AdminChangeTake.notAnother:
      return _json(403, {
        'error': 'Another administrator approves this: not the one who '
            'asked it',
      });
    case AdminChangeTake.taken:
      break;
  }
  return _make(db, taken.change!, by, watch: watch, live: live);
}

/// Makes [change], approved by [by], and answers as the route that asked
/// for it would have.
Future<Response> _make(
  FhirAntDb db,
  AdminChange change,
  User by, {
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  FhirantLogging().logInfo(
    'Change ${change.id} (${change.kind.name}) to ${change.targetName}, '
    'asked by ${change.requestedByName}, approved by ${by.username}',
  );
  // Read before it is made: a removed phone has no name after.
  final subjects = await subjectsOfChange(db, change);
  final made = await _apply(db, change, watch: watch, live: live);
  return made.change(
    context: {
      auditDescriptionKey: 'Approved change ${change.id}, asked by '
          '${change.requestedByName}: ${describeAdminChange(change)} '
          '(${_outcome(made.statusCode)})',
      auditSubjectsKey: subjects,
    },
  );
}

/// Makes the approved [change], as the route that asked for it would have.
Future<Response> _apply(
  FhirAntDb db,
  AdminChange change, {
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  switch (change.kind) {
    case AdminChangeKind.phone:
      return applyPhoneApproval(db, change.detail, live: live);
    case AdminChangeKind.refusePhone:
      return applyPhoneRefusal(db, change.detail, live: live);
    case AdminChangeKind.removePhone:
      return applyClientRemoval(db, change.detail);
    case AdminChangeKind.changeClient:
    case AdminChangeKind.relay:
      return applyClientChange(db, change.detail);
    case AdminChangeKind.scopes:
    case AdminChangeKind.role:
    case AdminChangeKind.active:
    case AdminChangeKind.reset:
    case AdminChangeKind.claim:
      break;
  }
  final key = change.targetKey;
  final user = key == null ? null : await db.getUserByAccountKey(key);
  if (user == null) {
    return _json(404, {'error': 'The account this change was for is gone'});
  }
  switch (change.kind) {
    case AdminChangeKind.role:
      return applyRole(
        db,
        user,
        change.detail['role'] as String,
        phones: change.detail['phones'] as List<Object?>? ??
            (change.detail['role'] == 'admin' ? const [] : null),
        watch: watch,
      );
    case AdminChangeKind.active:
      return applyActive(
        db,
        user,
        active: change.detail['active'] as bool,
        watch: watch,
        live: live,
      );
    case AdminChangeKind.reset:
      return applyReset(db, user, watch: watch);
    case AdminChangeKind.claim:
      return applyClaim(db, user, change.detail['code'] as String);
    case AdminChangeKind.scopes:
      return applyScopes(
        db,
        user,
        (change.detail['scopes'] as List?)?.cast<String>(),
      );
    case AdminChangeKind.phone:
    case AdminChangeKind.refusePhone:
    case AdminChangeKind.removePhone:
    case AdminChangeKind.changeClient:
    case AdminChangeKind.relay:
      throw StateError('made above');
  }
}

/// `DELETE /admin/changes/<id>`: an administrator drops the change [id]:
/// the one who asked, or one it is not about
/// (`FhirAntDb.mayCancelAdminChange`; 403 for one it is). 404 when none
/// waits by that number.
Future<Response> cancelAdminChangeHandler(
  Request request,
  String rawId,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final by = await callerAccount(request, db);
  if (by == null) {
    return _json(403, {
      'error': 'A change to the administrators is cancelled from an '
          "administrator's own account",
    });
  }
  final answer = await _cancel(db, rawId, by);
  if (answer.statusCode != 200) return answer;
  return answer.change(
    body: jsonEncode({'changes': await _changesFor(request, db)}),
  );
}

/// [by] drops the change [rawId]: 200 with nothing, 404 or 403.
Future<Response> _cancel(FhirAntDb db, String rawId, User by) async {
  final id = int.tryParse(rawId);
  final change = id == null ? null : await db.adminChange(id);
  if (change == null) return _json(404, {'error': 'No such change waits'});
  final said = {
    auditSubjectsKey: await subjectsOfChange(db, change),
  };
  switch (await db.cancelAdminChange(change.id, by: by.accountKey)) {
    case AdminChangeCancel.none:
      return _json(404, {'error': 'No such change waits'});
    case AdminChangeCancel.aboutCaller:
      return _json(403, {
        'error': 'This change is about you; the administrator who asked for '
            'it, or another one, cancels it',
      }).change(
        context: {
          ...said,
          auditDescriptionKey: 'May not cancel change ${change.id}, about '
              'themself: ${describeAdminChange(change)}',
        },
      );
    case AdminChangeCancel.cancelled:
      return _json(200, const {}).change(
        context: {
          ...said,
          auditDescriptionKey: 'Cancelled change ${change.id}, asked by '
              '${change.requestedByName}: ${describeAdminChange(change)}',
        },
      );
  }
}

/// The account whose owner [request] comes from, for the changes that
/// give a new way to sign in to it; null for anybody else. Signed in with
/// the password here, or on a phone approved for them: not through an app
/// they let in, which could then approve a phone of its maker's.
Future<User?> _owner(Request request, FhirAntDb db) async {
  final user = await callerAccount(request, db);
  if (user == null) return null;
  final caller = request.context['auth_user']! as Map<String, dynamic>;
  final client = caller['client_id'];
  if (client == null) return user;
  final person = user.personId;
  if (client is! String || person == null) return null;
  final app = await db.getOAuthClient(client);
  final phone = await db.personPhone(person, client);
  return app != null &&
          app.device &&
          phone?.status == PersonPhoneStatus.approved
      ? user
      : null;
}

Response get _ownerOnly => _json(401, {
      'error': 'Sign in with your password here, or on a phone already '
          'approved for you',
    });

/// `GET /auth/changes`: the new ways to sign in to the caller's own
/// account that wait for their yes: another phone, or a new password
/// after a reset ([AdminChangeKind.isWayIn]).
Future<Response> listOwnChangesHandler(Request request, FhirAntDb db) async {
  final owner = await _owner(request, db);
  if (owner == null) return _ownerOnly;
  return _json(200, {
    'changes': [
      for (final c in await db.adminChanges())
        if (c.kind.isWayIn && c.targetKey == owner.accountKey)
          adminChangeJson(c, viewer: owner),
    ],
  });
}

/// `POST /auth/changes/<id>/approve`: the caller says yes to the new way
/// to sign in to their own account that [rawId] asks for, and it is made.
/// 404 when none of theirs waits by that number; 403 for one they asked
/// for themself.
Future<Response> approveOwnChangeHandler(
  Request request,
  String rawId,
  FhirAntDb db,
  AuditForwarder forwarder, {
  PasswordWatch? watch,
  LiveUpdates? live,
}) async {
  final owner = await _owner(request, db);
  if (owner == null) return _ownerOnly;
  final id = int.tryParse(rawId);
  if (id == null) return _json(404, {'error': 'No such change waits'});
  await forwarder.run();
  final taken =
      await db.takeAdminChange(id, by: owner.accountKey, asOwner: true);
  return switch (taken.outcome) {
    AdminChangeTake.none => _json(404, {'error': 'No such change waits'}),
    AdminChangeTake.notAnother => _json(403, {
        'error': 'You asked for this; another administrator approves it',
      }),
    AdminChangeTake.taken =>
      await _make(db, taken.change!, owner, watch: watch, live: live),
  };
}

/// `DELETE /auth/changes/<id>`: the caller says no to it: it is dropped.
Future<Response> refuseOwnChangeHandler(
  Request request,
  String rawId,
  FhirAntDb db,
) async {
  final owner = await _owner(request, db);
  if (owner == null) return _ownerOnly;
  final id = int.tryParse(rawId);
  final change = id == null ? null : await db.adminChange(id);
  if (change == null ||
      !change.kind.isWayIn ||
      change.targetKey != owner.accountKey) {
    return _json(404, {'error': 'No such change waits'});
  }
  return _cancel(db, rawId, owner);
}

Response _json(int status, Map<String, dynamic> body) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

/// How an approved change ended, for the access log.
String _outcome(int status) => status < 300 ? 'made' : 'not made: $status';
