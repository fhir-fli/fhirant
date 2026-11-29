import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show requireAdmin;
import 'package:shelf/shelf.dart';

/// `GET /admin/search-parameters` (admin): every stored `SearchParameter`
/// and where the store stands in indexing by it, for the Administration
/// screen's Search index tab.
///
/// A saved parameter is indexed by itself, in the background, by whichever
/// connection to the store holds its indexing (fhir_db 0.15.7+, as HAPI's
/// default "marked as needing reindexing when a SearchParameter resource is
/// added or changed"); this route only reports.
///
/// Each stored `SearchParameter` is one row in `parameters`, by id:
/// - `use`: `indexed` (the store indexes by it), `inactive` (its `status`
///   is not `active`: kept, indexed by nothing, as Smile CDR does), or
///   `rejected` (the store could not register it; `reason` says why).
/// - for `indexed`, `type`, `bases` and `expression` as registered.
/// - `indexing`: the store's record of re-indexing its `code`
///   (`SearchParameterIndexing.status`), absent when none was queued.
///
/// The record is kept per code, so a code queued for a parameter that is
/// no longer stored (deleted, or its code changed) is listed under
/// `removed` with its record: its index rows were being, or were, dropped.
Future<Response> searchParametersHandler(Request request, FhirAntDb db) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;

  // The registry is read again when any connection changed a stored
  // SearchParameter (the store's generation counter), so it is current.
  final registry = await db.customSearchParameters;
  final registered = {
    for (final p in registry?.all ?? const <Never>[])
      if (p.id != null) p.id!: p,
  };
  final rejected = {
    for (final (id, reason) in registry?.rejected ?? const <(String, String)>[])
      id: reason,
  };
  final indexing = {
    for (final s in await db.searchParameterIndexing.status()) s.code: s,
  };

  final rows = await (db.select(db.resources)
        ..where((r) => r.resourceType.equals('SearchParameter'))
        ..orderBy([(r) => OrderingTerm.asc(r.id)]))
      .get();
  final codes = <String>{};
  final parameters = <Map<String, Object?>>[];
  for (final row in rows) {
    Map<String, dynamic> json;
    try {
      json = jsonDecode(row.resource) as Map<String, dynamic>;
    } on Object {
      json = const {};
    }
    final code = json['code'] is String ? json['code'] as String : null;
    final p = registered[row.id];
    final reason = rejected[row.id];
    if (code != null) codes.add(code);
    final status = code == null ? null : indexing[code];
    parameters.add({
      'id': row.id,
      if (code != null) 'code': code,
      if (json['name'] is String) 'name': json['name'],
      if (json['url'] is String) 'url': json['url'],
      if (json['status'] is String) 'status': json['status'],
      'use': p != null
          ? 'indexed'
          : reason != null
              ? 'rejected'
              : 'inactive',
      if (reason != null) 'reason': reason,
      if (p != null) ...{
        'type': p.type,
        'bases': p.bases.toList()..sort(),
        'expression': p.expression,
      },
      if (status != null) 'indexing': indexingJson(status),
    });
  }

  return Response.ok(
    jsonEncode({
      'parameters': parameters,
      'removed': [
        for (final s in indexing.values)
          if (!codes.contains(s.code)) {'code': s.code, ...indexingJson(s)},
      ],
    }),
    headers: {'Content-Type': 'application/json'},
  );
}

/// One code's re-indexing record as the route writes it.
Map<String, Object?> indexingJson(SearchParameterIndexStatus s) => {
      'state': switch (s.state) {
        SearchParameterIndexState.waiting => 'waiting',
        SearchParameterIndexState.running => 'running',
        SearchParameterIndexState.done => 'done',
        SearchParameterIndexState.failed => 'failed',
      },
      'interrupted': s.interrupted,
      'queued': _instant(s.queued),
      if (s.runningSince != null) 'running_since': _instant(s.runningSince!),
      if (s.started != null) 'started': _instant(s.started!),
      if (s.finished != null) 'finished': _instant(s.finished!),
      if (s.resourcesRead != null) 'resources_read': s.resourcesRead,
      if (s.error != null) 'error': s.error,
    };

String _instant(DateTime t) => t.toUtc().toIso8601String();
