/// The values that lost to a later save in a sync, for an administrator to
/// review (Grey 2026-12-18: the main server lists each lost value with the
/// value that won, who saved each and when; an administrator marks it
/// reviewed once a clinician has put the record right in Scarab. As ODK
/// Central flags a parallel update "Conflict" for a project manager to
/// review and "Mark as Resolved", central-entities.rst read 2026-12-18).
///
/// `GET /admin/sync-clashes`: those not yet reviewed, newest first, and
/// their `count`; `?reviewed=true` for those reviewed.
/// `POST /admin/sync-clashes/<clashId>/reviewed`: marks one reviewed by the
/// administrator calling; 404 for no such clash, 409 when already
/// reviewed.
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show requireAdmin;
import 'package:shelf/shelf.dart';

Response _json(int status, Object body) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

String _at(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

Object? _value(String? json) => json == null ? null : jsonDecode(json);

/// One clash as the list gives it: the side kept and the side lost, each
/// with its value, who saved it and when, where known.
Map<String, dynamic> _clash(SyncClash c) {
  final keptBelow = c.keptFromBelow;
  final kept = (
    value: keptBelow ? c.below : c.above,
    by: keptBelow ? c.belowBy : c.aboveBy,
    at: keptBelow ? c.belowAt : c.aboveAt,
  );
  final lost = (
    value: keptBelow ? c.above : c.below,
    by: keptBelow ? c.aboveBy : c.belowBy,
    at: keptBelow ? c.aboveAt : c.belowAt,
  );
  return {
    'id': c.id,
    'key': c.key,
    'field': c.field,
    'kept': keptBelow ? 'below' : 'above',
    'keptValue': _value(kept.value),
    'lostValue': _value(lost.value),
    if (kept.by != null) 'keptBy': kept.by,
    if (lost.by != null) 'lostBy': lost.by,
    if (kept.at case final int at) 'keptAt': _at(at),
    if (lost.at case final int at) 'lostAt': _at(at),
    'settledAt': c.settledAt ?? 'here',
    if (c.sentBy != null) 'sentBy': c.sentBy,
    'recorded': c.recorded.toUtc().toIso8601String(),
    if (c.reviewedBy != null) 'reviewedBy': c.reviewedBy,
    if (c.reviewedAt case final DateTime at)
      'reviewedAt': at.toUtc().toIso8601String(),
  };
}

/// `GET /admin/sync-clashes`.
Future<Response> listSyncClashesHandler(Request request, FhirAntDb db) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final reviewed = request.url.queryParameters['reviewed'] == 'true';
  final clashes = await db.syncClashes(reviewed: reviewed);
  // The list shows values from each record in it: each is recorded as a
  // read of that record, as a Bundle's entries are (audit_middleware.dart),
  // so the trail names each subject of care (ISO 27789).
  return _json(200, {
    'count': await db.countSyncClashes(),
    'clashes': [for (final c in clashes) _clash(c)],
  }).change(
    context: {
      'audit_entries': [
        for (final key in {for (final c in clashes) c.key})
          {'method': 'GET', 'url': key, 'status': 200},
      ],
    },
  );
}

/// `POST /admin/sync-clashes/<clashId>/reviewed`.
Future<Response> reviewSyncClashHandler(
  Request request,
  FhirAntDb db,
  String id,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final n = int.tryParse(id);
  final by =
      (request.context['auth_user'] as Map<String, dynamic>?)?['username'];
  if (n == null || by is! String) {
    return _json(404, {'error': 'No such clash'});
  }
  final clash = [
    ...await db.syncClashes(),
    ...await db.syncClashes(reviewed: true),
  ].where((c) => c.id == n).firstOrNull;
  if (clash == null) return _json(404, {'error': 'No such clash'});
  // The trail names the record the clash is on.
  final named = {'audit_entity': clash.key};
  if (await db.markSyncClashReviewed(n, by: by, at: DateTime.now())) {
    return _json(200, {'id': n, 'reviewedBy': by}).change(context: named);
  }
  return _json(409, {'error': 'Already reviewed'}).change(context: named);
}
