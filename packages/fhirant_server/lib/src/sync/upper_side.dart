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

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/person_grant.dart' show isPersonId;
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show
        NoteJudge,
        auditForwarderReceiverKey,
        authenticationOffKey,
        lastStoodAs,
        noteStanding,
        outcomeResponse,
        staffRecordIdOf,
        syncNoteJudgeKey;
import 'package:fhirant_server/src/middlewares/auth_middleware.dart'
    show appRole;
import 'package:fhirant_server/src/sync/clash_rows.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_job.dart' show isSpecVersion;
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:meta/meta.dart' show visibleForTesting;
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
      carried: {
        if (request.context[authenticationOffKey] == true)
          authenticationOffKey: true,
      },
    ),
  );
}

/// This server itself, to read the history of one of [caller]'s own
/// staff records that they read as not held ([_historiesHeld]); it writes
/// nothing. The access log names the person the read was made for.
SyncClient _asServer(Request request, Handler router, String caller) {
  final origin = request.requestedUri;
  const name = 'fhirant-sync-up';
  return SyncClient(
    LocalEndpoint(
      router,
      Uri(
        scheme: origin.scheme,
        host: origin.host,
        port: origin.hasPort ? origin.port : null,
      ),
      {
        'userId': -1,
        'username': '$name for $caller',
        'role': appRole,
        'client_id': name,
        'scopes': const [
          'system/Practitioner.rs',
          'system/PractitionerRole.rs',
        ],
      },
    ),
  );
}

/// Of [keys], the staff records that are [person]'s by their id: the
/// Practitioner kept at the id of their person id ([staffRecordIdOf]),
/// and a PractitionerRole that names it as it last stood here.
Future<Set<String>> _ownStaffKeys(
  FhirAntDb db,
  String person,
  Iterable<String> keys,
) async {
  final staff = 'Practitioner/${staffRecordIdOf(person)}';
  final own = <String>{};
  for (final key in keys) {
    if (key == staff) {
      own.add(key);
    } else if (key.startsWith('PractitionerRole/')) {
      final stood = await lastStoodAs(
        db,
        fhir.R4ResourceType.PractitionerRole,
        key.substring('PractitionerRole/'.length),
      );
      if (stood is fhir.PractitionerRole &&
          stood.practitioner?.reference?.valueString == staff) {
        own.add(key);
      }
    }
  }
  return own;
}

/// [_histories] as the caller, and, for a staff record that is the
/// caller's by its id ([_ownStaffKeys]) and that they read as not held,
/// its history as this server reads it.
///
/// A person may write their own staff record before they may read it:
/// one an administrator made for them, at their id, is not theirs to
/// read until a version carries their person id (own_staff_read.dart).
/// Their version was settled against nothing: it replaced the record
/// whole, with no value merged and none listed (review 2026-12-30: an
/// administrator's name and phone number on a clerk's staff record were
/// gone after her first sync). Settled against what is held, her version
/// is merged like any other, its oldest entry names the version read in
/// `If-Match`, and whether she may write the result is still the write's
/// own question, asked as her.
///
/// Those records and no other: read for any record the caller reads as
/// not held, the answer told a caller which records they may not read
/// exist, how many versions each has and when it was saved, and a guess
/// at its content was confirmed (review 2026-12-30, second: a clerk on a
/// colleague's staff record, a patient's token on another patient's
/// signed note). Any other record the caller reads as not held is
/// settled against nothing and written as the caller, which is refused
/// or not as their own write would be, the same whether it is held.
///
/// [heldUnread] is brought up to date for [keys]: the records the store
/// holds that the caller reads as not held and that are not theirs. Such
/// a record is not written as one not held ([syncExpectAbsentKey]): that
/// answered 412 where one not held answers the write's own refusal, at
/// every sync (review 2026-12-30), and told the caller it is held.
///
/// The store is read first, so a record made between that and the
/// caller's read is caught by the write (`If-None-Match`) and settled
/// again, with the store read again: what a first read held is not gone
/// by (review 2026-12-30: a record deleted and made again during the
/// call was written over).
Future<
        Map<String,
            ({List<SyncVersion>? versions, String? refusal, int status})>>
    _historiesHeld(
  FhirAntDb db,
  SyncClient caller,
  SyncClient? server,
  String? person,
  List<String> keys,
  Set<String> heldUnread,
) async {
  final own = person == null || server == null
      ? const <String>{}
      : await _ownStaffKeys(db, person, keys);
  final held = await storeHolds(db, keys);
  final out = await _histories(caller, keys);
  final unseen = <String>[];
  for (final key in keys) {
    heldUnread.remove(key);
    if (!(out[key]?.versions?.isEmpty ?? false)) continue;
    if (own.contains(key)) {
      unseen.add(key);
    } else if (held.contains(key)) {
      heldUnread.add(key);
    }
  }
  if (unseen.isNotEmpty) out.addAll(await _histories(server!, unseen));
  return out;
}

/// Each of [keys]' history here, oldest first, read as the caller: in one
/// batch, then one at a time for any the batch left out. A key the caller
/// may not read, or that cannot be read, maps to the refusal.
Future<
        Map<String,
            ({List<SyncVersion>? versions, String? refusal, int status})>>
    _histories(SyncClient client, List<String> keys) async {
  final out =
      <String, ({List<SyncVersion>? versions, String? refusal, int status})>{};
  final batch = await client.histories(keys);
  for (final key in keys) {
    final read = batch[key];
    if (read != null) {
      out[key] = (versions: read, refusal: null, status: 200);
      continue;
    }
    try {
      out[key] = (
        versions: await client.history(key),
        refusal: null,
        status: 200,
      );
    } on SyncFailure catch (e) {
      out[key] = (
        versions: null,
        refusal: e.answer ?? e.message,
        status: e.status ?? 500,
      );
    }
  }
  return out;
}

/// What this server holds of a record, from its [versions] here (oldest
/// first).
///
/// The specification's own copy (spec_tag.dart) has no times: each server
/// loads it at set-up, so its time says when that server was set up, not
/// when anyone changed it, and any change from below is newer.
Held heldOf(
  List<SyncVersion> versions, {
  Map<String, Map<String, dynamic>?> tombstones = const {},
}) {
  if (versions.isEmpty) return Held.nothing;
  final current = versions.last;
  if (isSpecVersion(current.json)) {
    return Held(current.json, RecordTimes.none, exists: true);
  }
  return Held(
    current.json,
    timesThrough(versions, tombstones: tombstones).last,
    exists: true,
  );
}

/// One version sent up, as this server settles it ([upChain]).
typedef ChainedUp = ({
  /// Its index in the versions sent of its record.
  int index,

  /// It, with the fields it changed and when, and the times of the values
  /// they replaced below.
  UpVersion up,

  /// Whether it is a server's copy of a version as sent to it (fhirant_db
  /// `localSentCopyUrl`): settled like any other, but not the version the
  /// next one changed.
  bool copy,
});

/// [sent] (one record's versions sent up, oldest first) with what each
/// changed: this server compares each with the version before it, the
/// first with the one the lower side built on ([base], the first sent's
/// [UpVersion.base], in [versions], this server's history, whose times are
/// [times]), and dates each change at the version's save (Grey
/// 2026-12-19: the level above works out the changes; the lower side sends
/// only its versions). A version that changed nothing is left out, unless
/// it made the record.
///
/// Only from a server trusted to say when its versions were saved
/// ([trusted]) is a version taken as a copy, or dated by its local-save
/// extensions; a phone's is dated by its `meta.lastUpdated`, its save
/// there, and a delete by its `deletedAt`.
///
/// A [base] this server does not hold leaves every field the
/// first version has as changed over values whose time below is not known:
/// each clashes with any value held here (decide.dart), never taken
/// silently over a value the lower side never had.
List<ChainedUp> upChain(
  List<SyncVersion> versions,
  List<RecordTimes> times,
  List<UpVersion> sent, {
  required String? base,
  required bool trusted,
  String? callerId,
}) {
  if (sent.isEmpty) return const [];
  final at =
      base == null ? -1 : versions.indexWhere((v) => v.versionId == base);
  // The record as the lower side had it before each version: none when it
  // made the record; unknown when its base is not held here.
  var unknown = base != null && at < 0;
  var before = at < 0 ? null : versions[at].json;
  var beforeTimes = at < 0 ? RecordTimes.none : times[at];
  final out = <ChainedUp>[];
  for (final (i, v) in sent.indexed) {
    final copy = trusted && (v.deleted ? v.sentCopy : isSentCopy(v.json));
    if (v.deleted) {
      if (before == null && !unknown) continue;
      // A server's delete is dated where it was first made; 0 when that
      // time is marked ahead of a server's clock ([clashTimeOf]).
      final deletedAt = (trusted
              ? (v.deletedClockAhead ? 0 : msOf(v.deletedSavedAt))
              : null) ??
          v.deletedAt!;
      out.add(
        (
          index: i,
          up: UpVersion(
            json: null,
            changed: const {},
            deletedAt: deletedAt,
            replaced: beforeTimes.fields,
            deletedBy: v.deletedBy,
            deletedSavedAt: v.deletedSavedAt,
            deletedClockAhead: v.deletedClockAhead,
          ),
          copy: copy,
        ),
      );
      if (copy) continue;
      unknown = false;
      before = null;
      beforeTimes = RecordTimes(beforeTimes.fields, deletedAt: deletedAt);
      continue;
    }
    final json = v.json!;
    final savedAt = clashTimeOf(upStamp(v, callerId, fromServer: trusted)) ?? 0;
    final made = before == null && !unknown;
    final now = syncFields(json);
    final was = before == null ? const <String, Object?>{} : syncFields(before);
    final changed = <String, int>{
      for (final name in {...was.keys, ...now.keys})
        if (before == null || !sameJson(was[name], now[name])) name: savedAt,
    };
    if (changed.isEmpty && !made) continue;
    out.add(
      (
        index: i,
        up: UpVersion(
          json: json,
          changed: changed,
          createdAt: made ? savedAt : null,
          replaced: {
            for (final name in changed.keys)
              if (beforeTimes.fields[name] case final t?) name: t,
          },
        ),
        copy: copy,
      ),
    );
    if (copy) continue;
    unknown = false;
    before = json;
    beforeTimes = RecordTimes({...beforeTimes.fields, ...changed});
  }
  return out;
}

/// `POST [base]/$sync-up`: settles the versions the lower side sends
/// (sync_wire.dart [readUpRequest]) record by record, oldest first, and
/// keeps the result here. Every record's writes go in one history Bundle
/// (R4B http.html §3.1.0.11.4, applied as a transaction), each record's
/// oldest entry with `If-Match` on the version read, and the version ids
/// written are kept in the same commit ([SyncWrittenHook]). When that Bundle is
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
  final claims = request.context['auth_user'];
  final caller =
      claims is Map<String, dynamic> ? claims : const <String, dynamic>{};
  // A person id as accounts carry it; anything else names no staff record.
  final person = switch (caller['person_id']) {
    final String person when isPersonId(person) => person,
    _ => null,
  };
  final server = person == null
      ? null
      : _asServer(request, router, '${caller['username'] ?? person}');
  final heldUnread = <String>{};
  final histories = await _historiesHeld(
    db,
    client,
    server,
    person,
    keys,
    heldUnread,
  );
  final tombstones = await tombstoneMetas(db, keys);
  final now = clock();
  // Who saved what, by name, for the clashes kept for review.
  final names = await PeopleNames.load(db);
  final savers = await db.versionSavers(keys);
  await names.addAccounts([
    if (caller['person_id'] case final String person) person,
    for (final byVersion in savers.values) ...byVersion.values,
  ]);
  // A person, as a phone sends what they saved; a server sending up for
  // its own people names none of them, so who saved it is not known here.
  final callerName = switch (caller['person_id']) {
    final String person => names.of(person),
    _ => null,
  };
  // Who deleted a record held deleted here, for a delete written again.
  final deleters = <String, Map<String, LocalStamp>>{
    for (final key in keys)
      if (histories[key]!.versions case final v?
          when v.isNotEmpty && v.last.deleted)
        key: await deletersOf(db, key, savers[key]),
  };
  // Only a server registered here to keep its records and pass its
  // phones' on (the cloud's main server: `audit_forwarder`, set by this
  // server's administrator) says when, and by whom, what it sends was first
  // saved; anyone else, a phone or an app, cannot (Grey 2026-12-19).
  final stampsTrusted = caller[auditForwarderReceiverKey] is String;
  _Plan settle(
    String key,
    ({List<SyncVersion>? versions, String? refusal, int status}) history,
    DateTime at, {
    Set<int> leaveOut = const {},
  }) {
    // Each version kept, and its index among all those sent of [key].
    final kept = [
      for (final (i, _) in byKey[key]!.indexed)
        if (!leaveOut.contains(i)) i,
    ];
    final sent = [for (final i in kept) byKey[key]![i]];
    final versions = history.versions ?? const <SyncVersion>[];
    final chain = upChain(
      versions,
      timesThrough(versions, tombstones: tombstones[key] ?? const {}),
      sent,
      base: byKey[key]!.first.base,
      trusted: stampsTrusted,
      callerId: caller['person_id'] as String?,
    );
    return _plan(
      key,
      [for (final c in chain) c.up],
      history,
      at,
      tombstones: tombstones[key] ?? const {},
      sentIndex: [for (final c in chain) kept[c.index]],
      copies: [for (final c in chain) c.copy],
      base: byKey[key]!.first.base,
      caller: callerName,
      callerIsServer: caller['person_id'] == null,
      stampsTrusted: stampsTrusted,
      callerId: caller['person_id'] as String?,
      saverIdOf: (version) => savers[key]?[version],
      deleterOf: (version) => deleters[key]?[version],
      saverOf: (version) => switch (savers[key]?[version]) {
        final String person => names.of(person),
        null => null,
      },
    );
  }

  final plans = <String, _Plan>{};
  for (final key in keys) {
    plans[key] = settle(key, histories[key]!, now);
  }
  // Every record's writes in one Bundle, applied whole, rather than a
  // Bundle each. When it is refused, each record goes on its own, so a
  // refusal holds back only its own record.
  final toWrite = [
    for (final key in keys)
      if (plans[key]!.result == null) plans[key]!,
  ];
  final written = toWrite.length > 1 &&
      (await _write(
            db,
            client,
            toWrite,
            now,
            overDeletes: stampsTrusted,
            heldUnread: heldUnread,
          ))
              .refusal ==
          null;
  // One record's writes in a Bundle of their own: a record changed here
  // between the read and the write (412) is read and settled once more,
  // and a version this server cannot store is left out. Returns the plan,
  // answered when refused, and the refusal's status.
  Future<(_Plan, int?)> alone(String key, _Plan first) async {
    var plan = first;
    var history = histories[key]!;
    var at = now;
    var outcome = await _write(
      db,
      client,
      [plan],
      now,
      overDeletes: stampsTrusted,
      heldUnread: heldUnread,
    );
    if (outcome.status == 412) {
      // Changed here meanwhile: read it again and settle once more.
      history = (await _historiesHeld(
        db,
        client,
        server,
        person,
        [key],
        heldUnread,
      ))[key]!;
      tombstones[key] = (await tombstoneMetas(db, [key]))[key] ?? {};
      // Who saved and deleted what here, as read again: a save or delete
      // made here meanwhile is among it.
      savers[key] = (await db.versionSavers([key]))[key] ?? {};
      if (history.versions case final v? when v.isNotEmpty && v.last.deleted) {
        deleters[key] = await deletersOf(db, key, savers[key]);
      }
      at = clock();
      plan = settle(key, history, at);
      if (plan.result == null) {
        outcome = await _write(
          db,
          client,
          [plan],
          now,
          overDeletes: stampsTrusted,
          heldUnread: heldUnread,
        );
      }
    }
    // A version this server cannot store (fhirant#194; Grey 2026-12-19:
    // "don't save invalid resources") is left out and the rest written,
    // as CouchDB replication stores no intermediate body and DHIS2's
    // Android SDK sends the corrected object. Not the newest: that is
    // the record as it stands, and the record is refused.
    //
    // The rest is settled again without it: each version holds every
    // change before it, so the record ends as the newest sent, and the
    // values that lost are those to the versions kept (review
    // 2026-12-19: a value the left-out version replaced was listed as
    // lost to it, a value never stored).
    final leftOut = <int>{};
    while (plan.result == null &&
        outcome.refusal != null &&
        _cannotStore(outcome.status)) {
      final bad = plan.writeOfEntry(outcome.entry);
      if (bad == null || bad == plan.writes.length - 1) break;
      FhirantLogging().logInfo(
        '\$sync-up $key: left out version ${bad + 1} of '
        '${plan.writes.length} sent: ${outcome.refusal}',
      );
      // The newest version sent, as kept here, is what the lower side
      // builds on next (`sentAs`): without it the record is refused.
      if (plan.isSentAs(bad)) break;
      leftOut.add(plan.sentIndexOf(bad));
      // Settled again without it: the next version is compared with the
      // one before the left-out one, so it carries the left-out one's
      // other changes, and what is written and what is listed as lost
      // agree (review 2026-12-20: the writes of the first settling with
      // the second's clashes listed a value as kept that was not).
      plan = settle(key, history, at, leaveOut: leftOut);
      if (plan.result != null) break;
      outcome = await _write(
        db,
        client,
        [plan],
        now,
        overDeletes: stampsTrusted,
        heldUnread: heldUnread,
      );
    }
    if (plan.result == null && outcome.refusal != null) {
      return (plan.refused(outcome.status, outcome.refusal!), outcome.status);
    }
    return (plan, null);
  }

  final results = <UpResult>[];
  // Records refused as not the sender's to write (403), by their place in
  // [results], with the plan that was refused: whether a record is the
  // sender's can rest on another record in the same call written after
  // it (a note on its writer's Practitioner, a copied-from Provenance on
  // its note: request_authorization.dart), so each is tried again once
  // the others are written, the same way as the first time.
  final notYours = <int, ({String key, _Plan plan})>{};
  var wroteAlone = false;
  for (final key in keys) {
    var plan = plans[key]!;
    if (plan.result == null && !written) {
      final tried = plan;
      final (answered, status) = await alone(key, plan);
      plan = answered;
      if (status == 403) {
        notYours[results.length] = (key: key, plan: tried);
      } else if (status == null && plan.result == null) {
        wroteAlone = true;
      }
    }
    results.add(plan.answer());
  }
  // Again while a round writes one: a record can rest on one that rests
  // on another. A record refused again for another reason is answered
  // with that refusal.
  for (var more = wroteAlone; more && notYours.isNotEmpty;) {
    more = false;
    for (final i in [...notYours.keys]) {
      final (:key, :plan) = notYours[i]!;
      final (answered, status) = await alone(key, plan);
      if (status == 403) continue;
      results[i] = answered.answer();
      notYours.remove(i);
      if (status == null) more = true;
    }
  }
  // Every value that lost, kept for an administrator to review (Grey
  // 2026-12-18), once what settled it is written.
  final lost = [
    for (final r in results)
      if (r.status == 200)
        for (final c in r.clashes) (key: r.key, clash: c),
  ];
  if (lost.isNotEmpty) {
    final sentBy = switch (caller['client_id']) {
      final String id => (await db.getOAuthClient(id))?.name ?? id,
      _ => caller['username'] as String?,
    };
    await db.addSyncClashes(
      [
        for (final l in lost)
          clashRow(l.key, l.clash, settledAt: null, sentBy: sentBy),
      ],
      at: clock(),
    );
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
  _Plan(
    this.key,
    this.writes,
    this.current,
    this.held,
    this.clashes, {
    required this.upOf,
    required this.stamps,
    required this.copies,
    required this.judges,
    required this.sentAs,
    this.sentAsBefore,
  });

  _Plan.answered(this.key, UpResult this.result)
      : writes = const [],
        upOf = const [],
        stamps = const [],
        copies = const [],
        judges = const [],
        sentAs = null,
        sentAsBefore = null,
        current = null,
        held = Held.nothing,
        clashes = const [];

  final String key;
  final List<Write> writes;

  /// The index, in the versions sent, of the one each of [writes] settles.
  final List<int> upOf;

  /// When, and by whom, each of [writes] was first saved.
  final List<LocalStamp> stamps;

  /// Whether each of [writes] is a copy of a version as sent (fhirant_db
  /// `localSentCopyUrl`): history, not the record as it stood.
  final List<bool> copies;

  /// For a note, how each of [writes] is asked about where it is written
  /// (request_authorization.dart [NoteJudge]). A phone's version: as a
  /// change to the version it was made from (to what was held before it,
  /// when its base is not a version here), and, when it is to stand, as
  /// its sender's to write over what is held; what stood, written again:
  /// not at all. A trusted server's: only the last, as a copy is. Null
  /// for any other record's write.
  final List<NoteJudge?> judges;

  /// The index in [writes] of the one holding the newest version sent
  /// that the lower side builds on next (`sentAs`).
  final int? sentAs;

  /// What the lower side builds on next when no write holds it: the
  /// version held here before this call, or the base it sent.
  final String? sentAsBefore;

  /// The version id each of [writes] was written as, once written.
  final List<String> writtenIds = [];

  /// Whether the write at [index] holds what the lower side builds on next.
  bool isSentAs(int index) => index == sentAs;

  /// The index, among the versions sent, of the one the write at [index]
  /// settles.
  int sentIndexOf(int index) => upOf[index];
  final SyncVersion? current;
  final Held held;
  final List<Clash> clashes;
  UpResult? result;

  /// The newest version id this server wrote for it, once written.
  String? newest;

  /// The index in [writes] of the Bundle's [entry], when this plan's
  /// writes were the whole Bundle: [SyncClient.historyEntries] lists them
  /// newest first.
  int? writeOfEntry(int? entry) =>
      entry == null || entry < 0 || entry >= writes.length
          ? null
          : writes.length - 1 - entry;

  _Plan refused(int status, String detail) => _Plan.answered(
        key,
        (
          key: key,
          status: status,
          versionId: null,
          sentAs: null,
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
        sentAs: sentAs == null
            ? sentAsBefore
            : sentAs! < writtenIds.length
                ? writtenIds[sentAs!]
                : null,
        wrote: writes.length,
        deleted: !held.present,
        clashes: clashes,
        detail: null,
      );
}

/// Settles [ups], oldest first, against [key]'s [history] here.
/// The values [ups] (one call's versions of [key]) lose or win against
/// [versions] (the history here), as [_plan] lists them.
@visibleForTesting
List<Clash> planClashes(
  String key,
  List<UpVersion> ups,
  List<SyncVersion> versions,
  DateTime now, {
  required String? caller,
  required bool callerIsServer,
  String? Function(String versionId)? saverOf,
  String? base,
}) =>
    _plan(
      key,
      ups,
      (versions: versions, refusal: null, status: 200),
      now,
      caller: caller,
      callerIsServer: callerIsServer,
      saverOf: saverOf ?? (_) => caller,
      base: base,
    ).clashes;

/// What [_plan] makes of [ups], one call's versions of the note [key]:
/// each write's content, whether it is kept as history only, and how it
/// is asked about ([_Plan.judges]); the values listed as lost; and the
/// version the lower side builds on next when no write holds it.
@visibleForTesting
({
  List<Map<String, dynamic>?> writes,
  List<bool> copies,
  List<NoteJudge?> judges,
  List<Clash> clashes,
  String? sentAsBefore,
}) planNote(
  String key,
  List<UpVersion> ups,
  List<SyncVersion> versions,
  DateTime now, {
  required bool callerIsServer,
  String? base,
  List<bool>? copies,
}) {
  final p = _plan(
    key,
    ups,
    (versions: versions, refusal: null, status: 200),
    now,
    caller: 'caller',
    callerIsServer: callerIsServer,
    stampsTrusted: callerIsServer,
    saverOf: (_) => 'someone',
    base: base,
    copies: copies,
  );
  return (
    writes: [for (final w in p.writes) w.json],
    copies: p.copies,
    judges: p.judges,
    clashes: p.result?.clashes ?? p.clashes,
    sentAsBefore: p.result?.sentAs ?? p.sentAsBefore,
  );
}

/// When, and by whom, each version [_plan] writes for [ups] was first
/// saved, in the order it writes them.
@visibleForTesting
List<LocalStamp> planStamps(
  String key,
  List<UpVersion> ups,
  List<SyncVersion> versions,
  DateTime now, {
  required String? callerId,
  String? Function(String versionId)? saverIdOf,
  LocalStamp? Function(String versionId)? deleterOf,
  bool stampsTrusted = false,
}) =>
    _plan(
      key,
      ups,
      (versions: versions, refusal: null, status: 200),
      now,
      caller: callerId,
      callerIsServer: callerId == null,
      stampsTrusted: stampsTrusted,
      saverOf: (_) => callerId,
      callerId: callerId,
      saverIdOf: saverIdOf,
      deleterOf: deleterOf,
    ).stamps;

_Plan _plan(
  String key,
  List<UpVersion> ups,
  ({List<SyncVersion>? versions, String? refusal, int status}) history,
  DateTime now, {
  required String? caller,
  required bool callerIsServer,
  required String? Function(String versionId) saverOf,
  String? callerId,
  bool stampsTrusted = false,
  String? Function(String versionId)? saverIdOf,
  LocalStamp? Function(String versionId)? deleterOf,
  Map<String, Map<String, dynamic>?> tombstones = const {},
  List<int>? sentIndex,
  List<bool>? copies,
  String? base,
}) {
  final versions = history.versions;
  if (versions == null) {
    return _Plan.answered(
      key,
      (
        key: key,
        status: history.status,
        versionId: null,
        sentAs: null,
        wrote: 0,
        deleted: false,
        clashes: const [],
        detail: history.refusal,
      ),
    );
  }
  var held = heldOf(versions, tombstones: tombstones);
  // What changed here since the version the lower side built on: a change
  // to anything else is no clash (decide.dart, Grey 2026-12-20).
  final changedAbove = changedAboveSince(
    versions,
    base,
    tombstones: tombstones,
    own: {
      for (final up in ups)
        if (msOf(upStamp(up, callerId, fromServer: stampsTrusted).savedAt)
            case final at?)
          (contentHash(up.json), at),
    },
  );
  final writes = <Write>[];
  final clashes = <Clash>[];
  // Who saved each held value: the version here that gave the field the
  // time it has ([timesThrough]), or the caller, once one of its versions
  // in this call gave it that time.
  final historyTimes = versions.isEmpty
      ? const <RecordTimes>[]
      : timesThrough(versions, tombstones: tombstones);
  final byCaller = <String, int>{};
  String? savedHere(String field, int? at) {
    if (at == null) return null;
    if (byCaller[field] == at) return caller;
    for (var i = 0; i < versions.length; i++) {
      final t = historyTimes[i];
      // A '(deleted)' clash's held side is the delete, or the newest of
      // the values a delete removes: the first version with that time set
      // it.
      final match = field == '(deleted)'
          ? t.deletedAt == at || t.fields.containsValue(at)
          : t.fields[field] == at;
      if (match) {
        return saverOf(versions[i].versionId);
      }
    }
    return null;
  }

  // Two kinds of loss are no clash here, and are not listed:
  //
  // - A server's version whose field a later version of its own in this
  //   call gives a newer time. The server settled it below already: its
  //   value went into the history there first (decide.dart) and is listed
  //   there (measured 2026-12-18: the ground server sent the cloud a
  //   phone's losing version and its winner, and both servers listed the
  //   one lost value). Only a server: a phone settles nothing. (A
  //   person's save built on their own earlier one is no clash, and is
  //   taken whatever its time, decide.dart `changedAbove`; one whose base
  //   is not known here and loses to their own earlier one is listed.)
  // - A value this server held already, at the same time, and replaced
  //   (measured 2026-12-18: a consultant on the cloud replaced a value the
  //   ground had sent up; the ground sending it again listed it as lost
  //   to the consultant's).
  //
  // The same clash twice in one call (a version sent again) is listed once.
  //
  // A time of 0 (one not trusted, or not known) proves nothing: two saves
  // at 0 are not the same save.
  final newestSent = <String, int>{};
  if (callerIsServer) {
    for (final (i, up) in ups.indexed) {
      // Not a copy: a version that lost below can be the later save (a
      // note that lost to a signed one, decide.dart), and a value older
      // than it did not lose to it (review 2026-12-30).
      if (copies != null && copies[i]) continue;
      final u = up.distrustingAfter(now);
      for (final MapEntry(key: f, value: at) in u.changed.entries) {
        if ((newestSent[f] ?? at) <= at) newestSent[f] = at;
      }
      // A delete the server sends after a value settles the record below:
      // a field value older than it lost there.
      if (u.deletedAt case final at?) {
        final d = newestSent['(deleted)'];
        if (d == null || d <= at) newestSent['(deleted)'] = at;
      }
    }
  }
  int? newerSent(String field) {
    final f = newestSent[field];
    final d = field == '(deleted)' ? null : newestSent['(deleted)'];
    if (f == null) return d;
    if (d == null) return f;
    return f > d ? f : d;
  }

  bool heldAlready(String field, int? at, Object? value) {
    if (at == null || at <= 0) return false;
    for (var i = 0; i < versions.length; i++) {
      final json = versions[i].json;
      if (field == '(deleted)') {
        if (json == null && historyTimes[i].deletedAt == at) return true;
        continue;
      }
      if (json == null || historyTimes[i].fields[field] != at) continue;
      if (sameJson(syncFields(json)[field], value)) return true;
    }
    return false;
  }

  final listed = <(String, bool, int?, int?)>{};
  final upOf = <int>[];
  final stamps = <LocalStamp>[];
  final copied = <bool>[];
  // For a note, the version the next one sent was made from, when known:
  // first [base], as held here (nothing, for a note the lower side made
  // without one: review 2026-12-30, a new note whose first answer was
  // lost waited for good once a co-author signed it), then each version
  // sent. Not known for a base that is no version here: its first version
  // is asked about as a change to what is held.
  final isNote = key.startsWith('DocumentReference/');
  final baseAt =
      base == null ? -1 : versions.indexWhere((v) => v.versionId == base);
  var madeFromKnown = isNote && (base == null || baseAt >= 0);
  var madeFrom = baseAt >= 0 ? versions[baseAt].json : null;
  final heldAtFirst = held;
  final judges = <NoteJudge?>[];
  // Where the newest version sent (not a server's copy) is kept: an index
  // in [writes]; -1 for the version held here before this call; null for
  // [base], when no version sent changed anything.
  int? sentAt;
  // Where what is held now is kept: as [sentAt].
  var heldAt = -1;
  // The save of what is held: null while it is this server's own current
  // version; the stamp of the write that made it, once one in this call
  // did (a decision's last write is what it leaves held, decide.dart).
  LocalStamp? heldNow;
  for (final (i, up) in ups.indexed) {
    final u = up.distrustingAfter(now);
    final before = held;
    if (copies != null && copies[i]) {
      // A server's copy of a version as sent to it: settled there (its
      // values lost or were merged there, and are listed there), so kept
      // here as history only (Grey 2026-12-19: both servers keep every
      // version). A delete of a record deleted here already is kept as a
      // second tombstone (FhirAntDb.addTombstoneOverDelete), so both
      // servers hold both deletes and date the delete alike (review
      // 2026-12-20).
      writes.add((json: u.json, times: RecordTimes.none));
      upOf.add(sentIndex?[i] ?? i);
      copied.add(true);
      judges.add(isNote ? const NoteJudge.unjudged() : null);
      stamps.add(
        _trusting(upStamp(up, callerId, fromServer: stampsTrusted), now),
      );
      continue;
    }
    final d = decide(held, u, changedAbove: changedAbove);
    // Every version sent is kept (Grey 2026-12-19: "Version B and Version
    // C are both saved as historical versions"). When what this server
    // keeps from it is not the version itself, the version as sent goes
    // into the history first, marked as a copy: the lower side's next
    // version is compared with it (`sentAs`), and a record kept from a
    // merge holds values the lower side never had.
    bool same(Map<String, dynamic>? a) =>
        a == null ? u.json == null : u.json != null && sameContent(a, u.json);
    final dWrites = [...d.writes];
    var own = dWrites.indexWhere((w) => same(w.json));
    // A server's delete of a record deleted here already is its own
    // version: kept as sent, then the delete held written again, each as
    // a tombstone (FhirAntDb.addTombstoneOverDelete; review 2026-12-20:
    // the cloud kept no trace of the ground's delete).
    final deleteOverDelete = stampsTrusted && up.deleted && !before.present;
    Write? heldAgain;
    if (own < 0 &&
        !d.unfiled &&
        (deleteOverDelete || !(dWrites.isEmpty && same(before.json)))) {
      own = 0;
      dWrites.insert(0, (json: u.json, times: RecordTimes.none));
      // Nothing written by the decision: what is held is written again
      // after the copy, so the record stands as it was.
      if (dWrites.length == 1) {
        heldAgain = (json: before.json, times: before.times);
        dWrites.add(heldAgain);
      }
    }
    // A delete kept nowhere ([Decision.unfiled]) is no version to build
    // on: the lower side builds on what it did before.
    if (!d.unfiled) sentAt = own < 0 ? heldAt : writes.length + own;
    for (var w = 0; w < dWrites.length; w++) {
      copied.add(w < dWrites.length - 1);
      judges.add(
        !isNote
            ? null
            : w != own
                // What stood, written again; or the note held with the
                // sender's withdrawal put on it (decide.dart), which is
                // the sender's withdrawal of that note.
                ? (w == dWrites.length - 1 &&
                        !sameContent(dWrites[w].json, before.json)
                    ? NoteJudge.madeFrom(
                        before.json,
                        standsOver: before.json,
                        // Made from an earlier signed version of the
                        // note: its sender had not seen what is held.
                        // One sent with no version it was made from, or
                        // made from the draft, is asked as any other
                        // (review 2026-12-30: sent with no base, a
                        // withdrawal repeated the reason of a note its
                        // sender had seen).
                        heldUnseen: madeFromKnown &&
                            noteStanding(madeFrom) == 1 &&
                            !sameContent(madeFrom, before.json),
                      )
                    : const NoteJudge.unjudged())
                // A base that is no version here: as a change to what
                // was held before it. One that is to stand is its
                // sender's to write over what is held, too.
                : NoteJudge.madeFrom(
                    madeFromKnown ? madeFrom : before.json,
                    standsOver: w < dWrites.length - 1 ? null : before.json,
                  ),
      );
    }
    if (isNote) {
      madeFromKnown = true;
      madeFrom = u.json;
    }
    writes.addAll(dWrites);
    upOf.addAll([for (final _ in dWrites) sentIndex?[i] ?? i]);
    if (dWrites.isNotEmpty) heldAt = writes.length - 1;
    // When, and by whom, each written version was first saved (fhirant_db
    // local_save.dart): the held record written again (a losing edit or
    // delete is written, then what is held) is the held record's save;
    // every other write is [up]'s.
    for (final w in dWrites) {
      // The held content written again: as it was ([_lost]), or rebuilt
      // with no field of [up]'s won (field by field, decide.dart).
      final restoresHeld = before.json != null &&
          w.json != null &&
          !identical(w.json, u.json) &&
          sameContent(w.json, before.json);
      final redeletes =
          w.json == null && (!up.deleted || identical(w, heldAgain));
      stamps.add(
        restoresHeld
            ? heldNow ?? heldStamp(before.json!, saverIdOf)
            : redeletes
                ? heldNow ??
                    (versions.isEmpty
                        ? null
                        : deleterOf?.call(versions.last.versionId)) ??
                    (
                      savedAt: _instant(before.times.deletedAt),
                      savedBy: null,
                      clockAhead: false,
                    )
                : _trusting(
                    upStamp(up, callerId, fromServer: stampsTrusted),
                    now,
                  ),
      );
    }
    if (dWrites.isNotEmpty) heldNow = stamps.last;
    // The specification's own copy held here was saved by no one: a value
    // of it replaced is no loss to review ([heldOf]; the lower side, which
    // never sends its own copy, cannot say it built on it).
    final fromSpec = isSpecVersion(before.json);
    for (final c in d.clashes) {
      if (fromSpec) continue;
      if (!c.keptFromBelow) {
        final newer = newerSent(c.field);
        if (newer != null && c.belowAt != null && c.belowAt! < newer) {
          continue;
        }
        if (heldAlready(c.field, c.belowAt, c.below)) continue;
      }
      if (!listed.add((c.field, c.keptFromBelow, c.belowAt, c.aboveAt))) {
        continue;
      }
      clashes.add(
        c.savedBy(below: caller, above: savedHere(c.field, c.aboveAt)),
      );
    }
    for (final MapEntry(key: f, value: at) in u.changed.entries) {
      if (d.after.times.fields[f] == at) byCaller[f] = at;
    }
    if (u.deletedAt case final at? when d.after.times.deletedAt == at) {
      byCaller['(deleted)'] = at;
    }
    held = d.after;
  }
  // A copy is never the record as it stands: what is held is written
  // again after one that ends the writes.
  if (copied.isNotEmpty && copied.last) {
    writes.add((json: held.json, times: held.times));
    upOf.add(upOf.last);
    copied.add(false);
    judges.add(isNote ? const NoteJudge.unjudged() : null);
    stamps.add(
      heldNow ??
          (held.json != null
              ? heldStamp(held.json!, saverIdOf)
              : (versions.isEmpty
                      ? null
                      : deleterOf?.call(versions.last.versionId)) ??
                  (
                    savedAt: _instant(held.times.deletedAt),
                    savedBy: null,
                    clockAhead: false,
                  )),
    );
  }
  // A server that keeps the rule itself (the cloud's main server) sends
  // its history: only the note as that leaves it is asked about, as a
  // copy is, against the note held before ([NoteJudge.relayed]).
  if (isNote && stampsTrusted) {
    for (var w = 0; w < judges.length; w++) {
      judges[w] = const NoteJudge.unjudged(fromServer: true);
    }
    if (judges.isNotEmpty && !sameJson(writes.last.json, heldAtFirst.json)) {
      judges.last = NoteJudge.relayed(heldAtFirst.json);
    }
  }
  final current = versions.isEmpty ? null : versions.last;
  if (writes.isEmpty) {
    return _Plan.answered(
      key,
      (
        key: key,
        status: 200,
        versionId: current?.versionId,
        sentAs: sentAt == null ? base : current?.versionId,
        wrote: 0,
        deleted: !held.present,
        clashes: clashes,
        detail: null,
      ),
    );
  }
  return _Plan(
    key,
    writes,
    current,
    held,
    clashes,
    upOf: upOf,
    stamps: stamps,
    copies: copied,
    judges: judges,
    sentAs: sentAt != null && sentAt >= 0 ? sentAt : null,
    sentAsBefore: sentAt == null ? base : current?.versionId,
  );
}

/// [up]'s. From a server ([fromServer]): what it carries, as it holds it
/// (its local-save extensions; a delete's [UpVersion.deletedSavedAt],
/// [UpVersion.deletedClockAhead] and [UpVersion.deletedBy]). From a
/// person's phone, never what it carries (only our servers set these): its
/// save time on the phone (its `meta.lastUpdated`, as the phone's store
/// wrote it; a delete's time) by [callerId].
@visibleForTesting
LocalStamp upStamp(
  UpVersion up,
  String? callerId, {
  required bool fromServer,
}) {
  if (fromServer) {
    final own = localSaveOf(up.json);
    if (own != null) return own;
    if (up.deleted && up.deletedSavedAt != null) {
      return (
        savedAt: up.deletedSavedAt!,
        savedBy: up.deletedBy,
        clockAhead: up.deletedClockAhead,
      );
    }
  }
  final at = switch (up.json?['meta']) {
    {'lastUpdated': final String at} => at,
    _ => _instant(up.deletedAt ?? up.createdAt ?? up.latest),
  };
  return (
    savedAt: at,
    savedBy: fromServer ? (up.deleted ? up.deletedBy : null) : callerId,
    clockAhead: false,
  );
}

/// When [stamp] counts as saved in a clash, in milliseconds since 1970: 0
/// when it is marked ahead of a server's clock (fhirant_db
/// `localClockAheadUrl`), else its time; null when it is not an instant.
int? clashTimeOf(LocalStamp stamp) =>
    stamp.clockAhead ? 0 : msOf(stamp.savedAt);

/// [stamp] as this server keeps it at [now]: a save time more than
/// [maxClockDrift] past [now] is kept as it is, marked ahead of the clock
/// (fhirant_db `localClockAheadUrl`), so it counts as 0 in a clash here and
/// at every level above ([clashTimeOf], [distrusted]) while every server
/// can still tell it is the same save (Grey 2026-12-20: kept as 0, the
/// server whose clock was ahead kept the real time, and the two no longer
/// matched).
LocalStamp _trusting(LocalStamp stamp, DateTime now) {
  final at = msOf(stamp.savedAt);
  if (stamp.clockAhead || at == null || distrusted(at, now) != 0) {
    return stamp;
  }
  return (savedAt: stamp.savedAt, savedBy: stamp.savedBy, clockAhead: true);
}

/// The held record's own, written again: its local-save extensions, else
/// its save here (its lastUpdated, by whoever saved that version here).
@visibleForTesting
LocalStamp heldStamp(
  Map<String, dynamic> json,
  String? Function(String versionId)? saverIdOf,
) {
  final own = localSaveOf(json);
  if (own != null) return own;
  final meta = json['meta'] as Map?;
  return (
    savedAt: meta?['lastUpdated'] as String? ?? _instant(null),
    savedBy: switch (meta?['versionId']) {
      final String v => saverIdOf?.call(v),
      _ => null,
    },
    clockAhead: false,
  );
}

/// [ms] since 1970 as an instant; 1970 itself when unknown or not trusted
/// (a time of 0, record_times.dart).
String _instant(int? ms) => DateTime.fromMillisecondsSinceEpoch(
      ms == null || ms < 0 ? 0 : ms,
      isUtc: true,
    ).toIso8601String();

/// Writes [plans]' versions in one history Bundle (R4B http.html
/// §3.1.0.11.4, applied as a transaction), each record's oldest entry
/// carrying `If-Match` on the version read, and the version ids written in
/// the same commit ([SyncWrittenHook]). Sets each plan's newest version; the
/// refusal and its status when the Bundle was refused.
Future<({String? refusal, int status, int? entry})> _write(
  FhirAntDb db,
  SyncClient client,
  List<_Plan> plans,
  DateTime now, {
  bool overDeletes = false,
  Set<String> heldUnread = const {},
}) async {
  final byKey = {for (final p in plans) p.key: p};
  for (final p in plans) {
    p.writtenIds.clear();
  }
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
      plan.writtenIds.add(versionId);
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

  // Each version with when, and by whom, it was first saved (fhirant_db
  // local_save.dart); a delete's go in its tombstone, by entry index.
  final entries = <Map<String, dynamic>>[];
  final tombstones = <int, Map<String, dynamic>>{};
  // The deletes written over a record read as deleted
  // (syncTombstoneOverDeleteKey).
  final overDeleted = <int>{};
  // The oldest entry of each record read as not held
  // (syncExpectAbsentKey).
  final expectAbsent = <int>{};
  // How each note's entry is asked about (syncNoteJudgeKey), by entry
  // index.
  final judges = <int, NoteJudge>{};
  for (final p in plans) {
    final at = entries.length;
    for (final (i, j) in p.judges.indexed) {
      // historyEntries lists them newest first.
      if (j != null) judges[at + p.writes.length - 1 - i] = j;
    }
    var present = p.current != null && !p.current!.deleted;
    // Not a record held here that the caller may not read (it reads as
    // not held): whether the caller may write it is the write's own
    // question, answered as for one not held ([_historiesHeld]).
    if (!present && p.writes.isNotEmpty && !heldUnread.contains(p.key)) {
      expectAbsent.add(at + p.writes.length - 1);
    }
    for (final (i, w) in p.writes.indexed) {
      if (w.json == null && !present) {
        overDeleted.add(at + p.writes.length - 1 - i);
      }
      present = w.json != null;
    }
    entries.addAll(
      SyncClient.historyEntries(
        p.key,
        [
          for (final (i, w) in p.writes.indexed)
            SyncVersion(
              '',
              now,
              w.json == null
                  ? null
                  : withLocalSave(
                      w.json!,
                      p.stamps[i].savedAt,
                      savedBy: p.stamps[i].savedBy,
                      sentCopy: p.copies[i],
                      clockAhead: p.stamps[i].clockAhead,
                    ),
            ),
        ],
        ifMatch: p.current != null && !p.current!.deleted
            ? p.current!.versionId
            : null,
      ),
    );
    for (final (i, w) in p.writes.indexed) {
      if (w.json != null) continue;
      // historyEntries lists them newest first.
      tombstones[at + p.writes.length - 1 - i] = {
        'extension': localSaveExtensions(
          p.stamps[i].savedAt,
          savedBy: p.stamps[i].savedBy,
          sentCopy: p.copies[i],
          clockAhead: p.stamps[i].clockAhead,
        ),
      };
    }
  }
  final List<({int status, String? versionId, String detail})> answers;
  try {
    answers = await client.bundle(
      'history',
      entries,
      context: {
        syncWrittenHookKey: keepTimes,
        syncTombstoneMetaKey: tombstones,
        if (overDeletes) syncTombstoneOverDeleteKey: overDeleted,
        syncExpectAbsentKey: expectAbsent,
        if (judges.isNotEmpty) syncNoteJudgeKey: judges,
      },
    );
  } on SyncFailure catch (e) {
    for (final p in plans) {
      p.newest = null;
      p.writtenIds.clear();
    }
    return (
      refusal: e.answer ?? e.message,
      status: e.status ?? 500,
      entry: _entryOf(e.answer),
    );
  }
  final failed = answers.where((a) => a.status < 200 || a.status >= 300);
  if (failed.isNotEmpty) {
    for (final p in plans) {
      p.newest = null;
      p.writtenIds.clear();
    }
    final first = failed.first;
    return (refusal: first.detail, status: first.status, entry: null);
  }
  for (final p in plans) {
    FhirantLogging().logInfo(
      '\$sync-up ${p.key}: wrote ${p.writes.length} version(s)'
      '${[for (final c in p.clashes) ', ${c.wire}'].join()}',
    );
  }
  return (refusal: null, status: 200, entry: null);
}

/// Whether [status], a refused history Bundle's, is about what a version
/// holds, not who sent it or what is held here. R4B http.html, update
/// (read 2026-12-19): "400 Bad Request - resource could not be parsed or
/// failed basic FHIR validation rules"; "422 Unprocessable Entity - the
/// proposed resource violated applicable FHIR profiles or server business
/// rules".
bool _cannotStore(int status) => status == 400 || status == 422;

/// The entry a refused transaction's answer names ([answer], an
/// OperationOutcome): its first issue's location, `Bundle.entry[N]`
/// (bundle_handler.dart); null when it names none.
int? _entryOf(String? answer) {
  if (answer == null) return null;
  try {
    final issues = (jsonDecode(answer) as Map<String, dynamic>)['issue'];
    if (issues is! List || issues.isEmpty) return null;
    final where = (issues.first as Map<String, dynamic>)['expression'];
    if (where is! List || where.isEmpty) return null;
    final m = RegExp(r'^Bundle\.entry\[(\d+)\]$').firstMatch('${where.first}');
    return m == null ? null : int.parse(m.group(1)!);
  } on Object {
    return null;
  }
}

/// `POST [base]/$sync-down`: the current record of each key asked for
/// ([readDownRequest], at most [syncWireMaxKeys]), as the caller may read
/// them, and to a server that asked, the versions of its history after the
/// one it names; a key never held here is its 404, one the caller may not
/// read its refusal.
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
  // A person's phone never carries the local-save extensions (Grey
  // 2026-12-19), nor this server's history: it takes the newest version.
  final claims = request.context['auth_user'];
  final toPhone = claims is Map && claims['person_id'] != null;
  if (toPhone && parsed.history.isNotEmpty) {
    return outcomeResponse(
      400,
      'invalid',
      "a phone takes each record's newest version, not its history",
    );
  }
  final client = _asCaller(request, router);
  final histories = await _histories(client, parsed.keys);
  final tombstones = await tombstoneMetas(db, parsed.keys);
  // A server below keeps the local-save extensions on its own history, so
  // a version saved here goes down with its save here.
  final savers = toPhone
      ? const <String, Map<String, String>>{}
      : await db.versionSavers(parsed.keys);
  Map<String, dynamic>? down(String key, Map<String, dynamic>? json) {
    if (json == null) return null;
    if (toPhone) return withoutLocalSave(json);
    // Saved below when it has a saved-at; else saved here, at its
    // lastUpdated, by whom its saved-by names.
    if (localSaveOf(json) != null) return json;
    final s = heldStamp(json, (v) => savers[key]?[v]);
    return withLocalSave(json, s.savedAt, savedBy: s.savedBy);
  }

  final records = <DownRecord>[];
  for (final key in parsed.keys) {
    final h = histories[key]!;
    final versions = h.versions;
    if (versions == null || versions.isEmpty) {
      records.add(
        (
          key: key,
          status: versions == null ? h.status : 404,
          versionId: null,
          json: null,
          deletedBy: null,
          deletedSavedAt: null,
          deletedClockAhead: false,
          history: null,
        ),
      );
      continue;
    }
    // A delete going down to a server: when and by whom it was first
    // deleted.
    final deleters = toPhone || !versions.any((v) => v.deleted)
        ? const <String, LocalStamp>{}
        : await deletersOf(db, key, savers[key]);
    List<DownVersion>? history;
    if (parsed.history.containsKey(key)) {
      // Every version after the one the server below names; all of them
      // when it names none, or one this server does not hold.
      final since = parsed.history[key];
      final at = since == null
          ? -1
          : versions.lastIndexWhere((v) => v.versionId == since);
      history = [
        for (final v in versions.skip(at + 1))
          (
            versionId: v.versionId,
            json: down(key, v.json),
            deletedBy: deleters[v.versionId]?.savedBy,
            deletedSavedAt: deleters[v.versionId]?.savedAt,
            deletedClockAhead: deleters[v.versionId]?.clockAhead ?? false,
            sentCopy:
                v.deleted && isSentCopyMeta(tombstones[key]?[v.versionId]),
          ),
      ];
    }
    final last = versions.last;
    records.add(
      (
        key: key,
        status: 200,
        versionId: last.versionId,
        json: down(key, last.json),
        deletedBy: deleters[last.versionId]?.savedBy,
        deletedSavedAt: deleters[last.versionId]?.savedAt,
        deletedClockAhead: deleters[last.versionId]?.clockAhead ?? false,
        history: history,
      ),
    );
  }
  return Response.ok(
    jsonEncode(downResponse(records)),
    headers: {'Content-Type': 'application/fhir+json'},
  );
}

/// The fields changed in [versions] (this server's history of a record,
/// oldest first) after [base], the version the lower side built on, and
/// `(deleted)` when it was deleted or made again since: what the lower side
/// did not have. A version kept as sent (fhirant_db `localSentCopyUrl`;
/// a delete's in [tombstones]) changed nothing: the record went on from
/// the one before it. So did one of the lower side's own versions sent in
/// this call ([own]: each one's content digest and save time,
/// [contentHash], [saveOf]): kept here by an earlier call whose answer
/// never reached it, it is what the lower side had (review 2026-12-20: a
/// lost answer left the lower side's next save at 0 losing to its own
/// earlier one). Null when not known: no [base] while a version is held,
/// or a [base] not held here.
///
/// Read from the values, not their times: a time of 0 (a save whose clock
/// was ahead) does not tell one save from another (Grey 2026-12-20).
@visibleForTesting
Set<String>? changedAboveSince(
  List<SyncVersion> versions,
  String? base, {
  Map<String, Map<String, dynamic>?> tombstones = const {},
  Set<(String, int)> own = const {},
}) {
  if (base == null) return versions.isEmpty ? <String>{} : null;
  final at = versions.lastIndexWhere((v) => v.versionId == base);
  if (at < 0) return null;
  final out = <String>{};
  var before = versions[at].json;
  for (final v in versions.skip(at + 1)) {
    final copy = v.json == null
        ? isSentCopyMeta(tombstones[v.versionId])
        : isSentCopy(v.json);
    if (copy) continue;
    final json = v.json;
    final meta = json == null ? tombstones[v.versionId] : json['meta'];
    if (own.contains((contentHash(json), saveOf(v, meta).at))) {
      before = json;
      continue;
    }
    if (json == null || before == null) {
      if (json == null && before == null) continue;
      out
        ..add('(deleted)')
        ..addAll(syncFields((json ?? before)!).keys);
      before = json;
      continue;
    }
    final was = syncFields(before);
    final now = syncFields(json);
    for (final name in {...was.keys, ...now.keys}) {
      if (!sameJson(was[name], now[name])) out.add(name);
    }
    before = json;
  }
  return out;
}
