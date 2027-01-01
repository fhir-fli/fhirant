import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart';
import 'package:fhirant_server/src/handlers/phone_people_handler.dart'
    show applyPhoneApproval, applyPhoneRefusal;
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show auditDescriptionKey;
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:shelf/shelf.dart';

/// The changes to the administrators that wait for a second
/// administrator's approval (`FhirAntDb.askAdminChange`; Grey 2026-12-31).
///
/// With two or more administrators who count, one asks (202 from the
/// account and phone routes) and another approves here. The one who asked
/// may not approve; the account the change is about may, when it can sign
/// in, as its own consent. Any administrator cancels. A change ends 24
/// hours after it was asked ([AdminChange.lifetime]).

/// `GET /admin/changes`: every change that waits, oldest first.
Future<Response> listAdminChangesHandler(
  Request request,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  return _json(200, {
    'changes': [for (final c in await db.adminChanges()) adminChangeJson(c)],
  });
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
  final change = taken.change!;
  FhirantLogging().logInfo(
    'Change ${change.id} (${change.kind.name}) to ${change.targetName}, '
    'asked by ${change.requestedByName}, approved by ${by.username}',
  );
  final made = await _apply(db, change, watch: watch, live: live);
  return made.change(
    context: {
      auditDescriptionKey: 'Approved change ${change.id}, asked by '
          '${change.requestedByName}: ${describeAdminChange(change)} '
          '(${_outcome(made.statusCode)})',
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
      return applyClientChange(db, change.detail);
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
    case AdminChangeKind.phone:
    case AdminChangeKind.refusePhone:
    case AdminChangeKind.removePhone:
    case AdminChangeKind.changeClient:
      throw StateError('made above');
  }
}

/// `DELETE /admin/changes/<id>`: any administrator drops the change [id];
/// 404 when none waits by that number.
Future<Response> cancelAdminChangeHandler(
  Request request,
  String rawId,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final id = int.tryParse(rawId);
  if (id == null || !await db.cancelAdminChange(id)) {
    return _json(404, {'error': 'No such change waits'});
  }
  return _json(200, {
    'changes': [for (final c in await db.adminChanges()) adminChangeJson(c)],
  });
}

Response _json(int status, Map<String, dynamic> body) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

/// How an approved change ended, for the access log.
String _outcome(int status) => status < 300 ? 'made' : 'not made: $status';
