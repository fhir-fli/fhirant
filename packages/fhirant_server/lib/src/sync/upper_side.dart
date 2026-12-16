/// The level above's side of a sync (Grey 2026-12-15): a ground server for
/// its phones, the cloud server for the ground server. The lower side sends
/// the versions it saved (`POST [base]/$sync-up`); this side settles each
/// against what it holds (decide.dart) and keeps the result; the lower side
/// then asks for the current records (`POST [base]/$sync-down`).
///
/// Both run through this server's own request handling as the caller
/// (`FhirAntServer.syncLocalHandler`): every read and write is checked
/// against the caller's scopes, audited as the caller's, scanned for files
/// and held to the storage floor, as the caller's own requests are. A
/// person who may not read or write a record gets that record's refusal,
/// not the whole call's.
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show outcomeResponse;
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_job.dart' show isSpecVersion;
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:shelf/shelf.dart';

/// Reads a request's Parameters body, or the 400 that refuses it.
Future<({Map<String, dynamic>? parameters, Response? refusal})> _readBody(
  Request request,
) async {
  final Object? body;
  try {
    body = jsonDecode(await request.readAsString());
  } on FormatException catch (e) {
    return (
      parameters: null,
      refusal:
          outcomeResponse(400, 'invalid', 'Body is not JSON: ${e.message}'),
    );
  }
  if (body is! Map<String, dynamic> || body['resourceType'] != 'Parameters') {
    return (
      parameters: null,
      refusal: outcomeResponse(400, 'invalid', 'Body must be a Parameters.'),
    );
  }
  final problem = parametersProblem(body);
  if (problem != null) {
    return (
      parameters: null,
      refusal: outcomeResponse(400, 'invalid', problem),
    );
  }
  return (parameters: body, refusal: null);
}

/// This server as the caller of [request], through [router]
/// (`syncLocalHandler`), for [db].
SyncClient _asCaller(Request request, Handler router) {
  final origin = request.requestedUri;
  final claims = request.context['auth_user'];
  return SyncClient(
    LocalEndpoint(
      router,
      Uri(
        scheme: origin.scheme,
        host: origin.host,
        port: origin.hasPort ? origin.port : null,
      ),
      claims is Map<String, dynamic> ? claims : null,
    ),
  );
}

/// Each of [keys]' history here, oldest first, read as the caller: in one
/// batch, then one at a time for any the batch left out. A key the caller
/// may not read, or that cannot be read, maps to the refusal.
Future<Map<String, ({List<SyncVersion>? versions, String? refusal})>>
    _histories(SyncClient client, List<String> keys) async {
  final out = <String, ({List<SyncVersion>? versions, String? refusal})>{};
  final batch = await client.histories(keys);
  for (final key in keys) {
    final read = batch[key];
    if (read != null) {
      out[key] = (versions: read, refusal: null);
      continue;
    }
    try {
      out[key] = (versions: await client.history(key), refusal: null);
    } on SyncFailure catch (e) {
      out[key] = (versions: null, refusal: e.message);
    }
  }
  return out;
}

/// The status a refusal's message carries (`... answered 403: ...`), else
/// 500.
int _statusOf(String refusal) =>
    int.tryParse(
      RegExp(r'answered (\d{3})').firstMatch(refusal)?.group(1) ?? '',
    ) ??
    500;

/// What this server holds of a record, from its [versions] here (oldest
/// first) and their `sync_times` [rows].
///
/// The specification's own copy (spec_tag.dart) has no times: each server
/// loads it at set-up, so its time says when that server was set up, not
/// when anyone changed it, and any change from below is newer.
Held heldOf(
  List<SyncVersion> versions,
  Map<String, ({String hash, String times})> rows,
) {
  if (versions.isEmpty) return Held.nothing;
  final current = versions.last;
  if (isSpecVersion(current.json)) {
    return Held(current.json, RecordTimes.none, exists: true);
  }
  return Held(
    current.json,
    timesThrough(versions, rows).last,
    exists: true,
  );
}

/// `POST [base]/$sync-up`: settles the versions the lower side sends
/// (sync_wire.dart [readUpRequest]) record by record, oldest first, and
/// keeps the result here. Every record's writes go in one history Bundle
/// (R4B http.html §3.1.0.11.4, applied as a transaction), each record's
/// oldest entry with `If-Match` on the version read, and the field times
/// are kept in the same commit ([SyncWrittenHook]). When that Bundle is
/// refused, each record's writes go in a Bundle of their own; a record
/// changed here between the read and the write (412) is read and settled
/// once more. Answers what it did with
/// each record ([upResponse]); a record it could not write is that
/// record's status, and the others go on.
Future<Response> syncUpHandler(
  Request request, {
  required FhirAntDb db,
  required Handler router,
  DateTime Function() clock = DateTime.now,
}) async {
  final read = await _readBody(request);
  if (read.refusal != null) return read.refusal!;
  final parsed = readUpRequest(read.parameters!);
  if (parsed.problem != null) {
    return outcomeResponse(400, 'invalid', parsed.problem!);
  }
  final byKey = <String, List<UpVersion>>{};
  for (final v in parsed.versions) {
    (byKey[v.key] ??= []).add(v.version);
  }
  if (byKey.length > syncWireMaxKeys) {
    return outcomeResponse(
      400,
      'too-costly',
      'At most $syncWireMaxKeys records in one call.',
    );
  }
  final client = _asCaller(request, router);
  final keys = byKey.keys.toList();
  final histories = await _histories(client, keys);
  final rows = await db.syncTimes(keys);
  final now = clock();
  final plans = <String, _Plan>{};
  for (final key in keys) {
    plans[key] = _plan(key, byKey[key]!, histories[key]!, rows[key], now);
  }
  // Every record's writes in one Bundle, applied whole, rather than a
  // Bundle each. When it is refused, each record goes on its own, so a
  // refusal holds back only its own record.
  final toWrite = [
    for (final key in keys)
      if (plans[key]!.result == null) plans[key]!,
  ];
  final written = toWrite.length > 1 &&
      (await _write(db, client, toWrite, now)).refusal == null;
  final results = <UpResult>[];
  for (final key in keys) {
    var plan = plans[key]!;
    if (plan.result == null && !written) {
      var outcome = await _write(db, client, [plan], now);
      if (outcome.status == 412) {
        // Changed here meanwhile: read it again and settle once more.
        final again = await _histories(client, [key]);
        final againRows = await db.syncTimes([key]);
        plan = _plan(key, byKey[key]!, again[key]!, againRows[key], clock());
        if (plan.result == null) {
          outcome = await _write(db, client, [plan], now);
        }
      }
      if (plan.result == null && outcome.refusal != null) {
        plan = plan.refused(outcome.status, outcome.refusal!);
      }
    }
    results.add(plan.answer());
  }
  return Response.ok(
    jsonEncode(upResponse(results)),
    headers: {'Content-Type': 'application/fhir+json'},
  );
}

/// What this server does with one record sent up: the versions it writes
/// ([writes], empty when it holds the result already) over the version
/// held now ([current]), or the answer already known ([result]: a record
/// it could not read, or one with nothing to write).
class _Plan {
  _Plan(this.key, this.writes, this.current, this.held, this.clashes);

  _Plan.answered(this.key, UpResult this.result)
      : writes = const [],
        current = null,
        held = Held.nothing,
        clashes = const [];

  final String key;
  final List<Write> writes;
  final SyncVersion? current;
  final Held held;
  final List<String> clashes;
  UpResult? result;

  /// The newest version id this server wrote for it, once written.
  String? newest;

  _Plan refused(int status, String detail) => _Plan.answered(
        key,
        (
          key: key,
          status: status,
          versionId: null,
          wrote: 0,
          deleted: false,
          clashes: const [],
          detail: detail,
        ),
      );

  UpResult answer() =>
      result ??
      (
        key: key,
        status: 200,
        versionId: newest,
        wrote: writes.length,
        deleted: !held.present,
        clashes: clashes,
        detail: null,
      );
}

/// Settles [ups], oldest first, against [key]'s [history] here.
_Plan _plan(
  String key,
  List<UpVersion> ups,
  ({List<SyncVersion>? versions, String? refusal}) history,
  Map<String, ({String hash, String times})>? rows,
  DateTime now,
) {
  final versions = history.versions;
  if (versions == null) {
    return _Plan.answered(
      key,
      (
        key: key,
        status: _statusOf(history.refusal!),
        versionId: null,
        wrote: 0,
        deleted: false,
        clashes: const [],
        detail: history.refusal,
      ),
    );
  }
  var held = heldOf(versions, rows ?? const {});
  final writes = <Write>[];
  final clashes = <String>[];
  for (final up in ups) {
    final d = decide(held, up.distrustingAfter(now));
    writes.addAll(d.writes);
    clashes.addAll(d.clashes);
    held = d.after;
  }
  final current = versions.isEmpty ? null : versions.last;
  if (writes.isEmpty) {
    return _Plan.answered(
      key,
      (
        key: key,
        status: 200,
        versionId: current?.versionId,
        wrote: 0,
        deleted: !held.present,
        clashes: clashes,
        detail: null,
      ),
    );
  }
  return _Plan(key, writes, current, held, clashes);
}

/// Writes [plans]' versions in one history Bundle (R4B http.html
/// §3.1.0.11.4, applied as a transaction), each record's oldest entry
/// carrying `If-Match` on the version read, and their field times in the
/// same commit ([SyncWrittenHook]). Sets each plan's newest version; the
/// refusal and its status when the Bundle was refused.
Future<({String? refusal, int status})> _write(
  FhirAntDb db,
  SyncClient client,
  List<_Plan> plans,
  DateTime now,
) async {
  final byKey = {for (final p in plans) p.key: p};
  Future<void> keepTimes(List<WrittenVersion> written) async {
    final seen = <String, int>{};
    for (final w in written) {
      final plan = byKey[w.key];
      if (plan == null) throw StateError('${w.key}: not one sent');
      final i = seen[w.key] = (seen[w.key] ?? -1) + 1;
      if (i >= plan.writes.length) {
        throw StateError('${w.key}: more versions written than sent');
      }
      final slash = w.key.indexOf('/');
      final versionId = w.versionId ??
          await db.latestVersionId(
            w.key.substring(0, slash),
            w.key.substring(slash + 1),
          );
      if (versionId == null) throw StateError('${w.key}: no version written');
      await db.setSyncTimes(
        w.key,
        versionId,
        contentHash: contentHash(w.json),
        times: plan.writes[i].times.toJson(),
      );
      plan.newest = versionId;
    }
    for (final p in plans) {
      if ((seen[p.key] ?? -1) + 1 != p.writes.length) {
        throw StateError(
          '${p.key}: the Bundle wrote ${(seen[p.key] ?? -1) + 1} versions, '
          'not ${p.writes.length}',
        );
      }
    }
  }

  final entries = [
    for (final p in plans)
      ...SyncClient.historyEntries(
        p.key,
        [for (final w in p.writes) SyncVersion('', now, w.json)],
        ifMatch: p.current != null && !p.current!.deleted
            ? p.current!.versionId
            : null,
      ),
  ];
  final List<({int status, String? versionId, String detail})> answers;
  try {
    answers = await client.bundle(
      'history',
      entries,
      context: {syncWrittenHookKey: keepTimes},
    );
  } on SyncFailure catch (e) {
    for (final p in plans) {
      p.newest = null;
    }
    return (refusal: e.message, status: _statusOf(e.message));
  }
  final failed = answers.where((a) => a.status < 200 || a.status >= 300);
  if (failed.isNotEmpty) {
    for (final p in plans) {
      p.newest = null;
    }
    final first = failed.first;
    return (refusal: first.detail, status: first.status);
  }
  for (final p in plans) {
    FhirantLogging().logInfo(
      '\$sync-up ${p.key}: wrote ${p.writes.length} version(s)'
      '${p.clashes.isEmpty ? '' : ', ${p.clashes.join('; ')}'}',
    );
  }
  return (refusal: null, status: 200);
}

/// `POST [base]/$sync-down`: the current record and field times of each
/// key asked for ([readDownRequest], at most [syncWireMaxKeys]), as the
/// caller may read them; a key never held here is its 404, one the caller
/// may not read its refusal.
Future<Response> syncDownHandler(
  Request request, {
  required FhirAntDb db,
  required Handler router,
}) async {
  final read = await _readBody(request);
  if (read.refusal != null) return read.refusal!;
  final parsed = readDownRequest(read.parameters!);
  if (parsed.problem != null) {
    return outcomeResponse(400, 'invalid', parsed.problem!);
  }
  final client = _asCaller(request, router);
  final histories = await _histories(client, parsed.keys);
  final rows = await db.syncTimes(parsed.keys);
  final records = <DownRecord>[];
  for (final key in parsed.keys) {
    final h = histories[key]!;
    final versions = h.versions;
    if (versions == null) {
      records.add(
        (
          key: key,
          status: _statusOf(h.refusal!),
          versionId: null,
          json: null,
          times: RecordTimes.none,
        ),
      );
      continue;
    }
    if (versions.isEmpty) {
      records.add(
        (
          key: key,
          status: 404,
          versionId: null,
          json: null,
          times: RecordTimes.none,
        ),
      );
      continue;
    }
    records.add(
      (
        key: key,
        status: 200,
        versionId: versions.last.versionId,
        json: versions.last.json,
        times: timesThrough(versions, rows[key] ?? const {}).last,
      ),
    );
  }
  return Response.ok(
    jsonEncode(downResponse(records)),
    headers: {'Content-Type': 'application/fhir+json'},
  );
}
