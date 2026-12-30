import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show NoteJudge, syncDownZoneKey, syncNoteJudgeKey;
import 'package:fhirant_server/src/services/storage_floor.dart';
import 'package:fhirant_server/src/sync/clash_rows.dart';
import 'package:fhirant_server/src/sync/clock_check.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/person_sign_in_reason.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:meta/meta.dart' show visibleForTesting;

/// Resource types a sync leaves alone, each with why.
///
/// - `AuditEvent`: each server's record of what was done to it. No client
///   may write one, an administrator included (`authorizeRequest`), so the
///   peer refuses them; and each sync's writes add AuditEvents on the peer,
///   which a sync copying them would carry back, without end.
/// - `Subscription`: where this server sends its own notifications. The
///   server decides its `status` (R4 subscription.html: a client creates it
///   `requested`), so each side would rewrite the other's on every sync,
///   and both would notify the same endpoint.
const syncSkippedTypes = {'AuditEvent', 'Subscription'};

/// Resource types a device's sync also leaves alone ([MainServerSync]: a
/// phone with its ground server, the ground server with the cloud server).
///
/// - `SearchParameter`: it changes what a server indexes, so a device may
///   not write one on either side (`authorizeRequest`, 403). Sent anyway,
///   each would fail every run and keep the cursor from moving, so nothing
///   else would ever be settled. Each server's administrator adds their own.
const deviceSkippedTypes = {'SearchParameter'};

/// Whether [json], a version as a history gives it, carries the
/// specification tag (fhirant_db spec_tag.dart): one of the 4,212
/// conformance resources each server loads from its own copy of the
/// specification. A sync leaves those alone, as `$export` and `$backup` do
/// (backup_service.dart): each side already has them, the peer refuses a
/// device's write of a SearchParameter (`authorizeRequest`), and the copy
/// would overwrite the peer's own load. Measured on a phone 2026-12-10
/// (tool/device_checks/runs/2026-12-10-r3/NOTES.md): the first upload sent
/// the phone's specification and was refused 844 times.
bool isSpecVersion(Map<String, dynamic>? json) {
  final tags = (json?['meta'] as Map?)?['tag'];
  if (tags is! List) return false;
  return tags.any(
    (t) => t is Map && t['system'] == specTagSystem && t['code'] == specTagCode,
  );
}

/// Counts and findings of one sync.
class SyncReport {
  /// Resources either side changed since the last sync, minus those the
  /// sync leaves alone (`Synchronizer._skipped`).
  int considered = 0;

  /// Of those, already the same on both sides as the last sync left them.
  int unchanged = 0;

  /// Records the level above wrote from what was sent up (created,
  /// updated or brought back).
  int writtenToPeer = 0;

  /// Records written here from the level above.
  int writtenHere = 0;

  /// Records the level above deleted from what was sent up.
  int deletedOnPeer = 0;

  /// Records deleted here from the level above.
  int deletedHere = 0;

  /// Fields both sides changed, each settled by the level above
  /// (`Type/id field: kept here|kept from below`, "here" being the level
  /// above).
  final List<String> conflicts = [];

  /// Records changed here while the sync ran: left as they are here, and
  /// sent up next time.
  final List<String> retryLater = [];

  /// Resources a side refused to write, with its answer; the next sync
  /// tries them again.
  final List<String> failures = [];

  /// Records held back here because who saved them cannot send them up yet
  /// (`Type/id: why`): not approved at the level above, not recorded, or
  /// not allowed to write them there. Each is tried again at every sync;
  /// it stays here as it is meanwhile.
  final List<String> waiting = [];

  /// For each person a phone's sync was started for, by their id: their
  /// name, whether they signed in at the level above, and why not (the
  /// level above's answer: waiting for an administrator's approval,
  /// refused, the phone not registered). Empty for a server's sync.
  final Map<String, PersonOutcome> people = {};
}

/// One person's sign-in at a phone's sync ([SyncReport.people]).
/// [reason] is [why] in a word a phone can act on, when known.
typedef PersonOutcome = ({
  String name,
  bool signedIn,
  String? why,
  PersonSignInReason? reason,
});

/// Who sends up the versions one person saved below: the client signed in
/// as them, or why there is none ([why]); [who] names them for people.
typedef UpSender = ({SyncClient? client, String? why, String who});

/// The sender of the versions [saver] saved (null: not recorded).
typedef UpAs = Future<UpSender> Function(String? saver);

/// One `$sync` run against one peer.
class SyncJob {
  SyncJob._(this.peer);

  /// The peer's base URL.
  final String peer;

  /// When the sync began.
  final DateTime started = DateTime.now();

  /// When it ended, null while running.
  DateTime? finished;

  /// What it did so far.
  final SyncReport report = SyncReport();

  /// Why it stopped early, null when it ran through or is running.
  String? error;

  /// Whether it is still running.
  bool get running => finished == null;

  final Completer<void> _done = Completer<void>();

  /// Completes when the job has ended, either way.
  Future<void> get done => _done.future;
}

/// The `$sync` job of this process, and the store's lease that makes it
/// the only one on the device.
///
/// A flag in memory is not enough: the phone's Administration screen runs
/// the server's pipeline in its own process or isolate (`DeviceConsole`),
/// and the server, or its foreground service, runs another, so each would
/// see only its own sync. The lease is a row in the store
/// ([FhirAntDb.claimSyncLease]) renewed every [heartbeat]; one not renewed
/// within [staleAfter] belonged to a run that died (the app killed
/// mid-sync) and the next sync takes it over. A run that finds its lease
/// taken over stops before its next write ([SyncLeaseLost]).
class SyncJobs {
  SyncJobs({
    this.heartbeat = const Duration(seconds: 30),
    this.staleAfter = const Duration(minutes: 2),
  });

  /// How often a running sync renews its lease.
  final Duration heartbeat;

  /// How long a lease stands without renewal.
  final Duration staleAfter;

  static final Random _random = Random.secure();

  SyncJob? _current;

  /// The job running or last finished in this process, or null when none
  /// was run here.
  SyncJob? get current => _current;

  /// Starts a sync unless one is running in this process or holds the
  /// Runs [work] holding the store's sync lease for [peer], as a sync run
  /// does, so no sync of this store, in this process or another, writes
  /// meanwhile; false, with [work] not run, when one holds it.
  Future<bool> whileHolding(
    FhirAntDb db,
    String peer,
    Future<void> Function() work,
  ) async {
    if (_current?.running ?? false) return false;
    final holder = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    if (!await db.claimSyncLease(holder, peer, staleAfter: staleAfter)) {
      return false;
    }
    try {
      await work();
    } finally {
      await db.releaseSyncLease(holder);
    }
    return true;
  }

  /// store's lease; returns it, or null when one is already running.
  Future<SyncJob?> start({
    required FhirAntDb db,
    required String peer,
    required SyncClient local,
    required SyncClient remote,
    StorageFloor? floor,
    Set<String> alsoSkipped = const {},
    UpAs? upAs,
    bool Function()? shouldStop,
    void Function()? onDone,
    Future<void> Function()? onCursorsMoved,
    Future<void> Function()? onEnd,
  }) async {
    // Two starts at once in this process both reach the claim; the store
    // gives the lease to one.
    if (_current?.running ?? false) return null;
    final holder = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    if (!await db.claimSyncLease(holder, peer, staleAfter: staleAfter)) {
      return null;
    }
    final job = SyncJob._(peer);
    _current = job;
    var lost = false;
    final renew = Timer.periodic(heartbeat, (_) async {
      if (lost) return;
      try {
        if (!await db.renewSyncLease(holder)) lost = true;
      } on Object catch (e, st) {
        FhirantLogging().logWarning(r'$sync lease not renewed', e, st);
      }
    });
    unawaited(
      Synchronizer(
        db: db,
        peer: peer,
        local: local,
        remote: remote,
        floor: floor,
        alsoSkipped: alsoSkipped,
        upAs: upAs,
        report: job.report,
        onCursorsMoved: onCursorsMoved,
        stillHeld: () {
          if (lost) throw const SyncLeaseLost();
          if (shouldStop?.call() ?? false) throw const SyncStopped();
        },
      ).run().then(
        (_) {},
        onError: (Object e, StackTrace st) {
          job.error = '$e';
          FhirantLogging().logError('\$sync with $peer failed', e, st);
        },
      ).whenComplete(() async {
        // Still holding the lease, as the store says now (the renewal
        // timer may not have run since a freeze): whatever the run's end.
        if (onEnd != null && !lost) {
          try {
            if (await db.renewSyncLease(holder)) await onEnd();
          } on Object catch (e, st) {
            FhirantLogging().logError(r'$sync end step failed', e, st);
          }
        }
        renew.cancel();
        try {
          await db.releaseSyncLease(holder);
        } on Object catch (e, st) {
          // Left to go stale; the next sync takes it over.
          FhirantLogging().logWarning(r'$sync lease not released', e, st);
        }
        job.finished = DateTime.now();
        onDone?.call();
        job._done.complete();
      }),
    );
    return job;
  }
}

/// A sync's lease was taken over by another: it went unrenewed for longer
/// than [SyncJobs.staleAfter] (the process was frozen), and another sync
/// now runs. This one stops before writing anything more.
class SyncLeaseLost implements Exception {
  const SyncLeaseLost();

  @override
  String toString() => 'Another sync took over: this one went '
      'unrenewed for too long and stopped before its next write.';
}

/// The caller of a sync stopped it ([SyncJobs.start]'s `shouldStop`): it
/// wrote nothing more. What went through stays done; the rest goes at the
/// next sync.
class SyncStopped implements Exception {
  const SyncStopped();

  @override
  String toString() => 'The sync was stopped before its next write; what '
      'went through is kept, and the rest goes at the next sync.';
}

/// A change saved here that has not gone up to the level above yet
/// ([changesWaiting]): the record (`Type/id`), the version here, when it
/// was saved, and who saved it (a person's id; null when not recorded).
typedef WaitingChange = ({
  String key,
  String versionId,
  DateTime savedAt,
  String? savedBy,
});

/// The changes saved here that the next sync with [peer] would send up,
/// read from this side alone through [local]: every version saved since
/// the version the last sync left each record at, less those that changed
/// nothing and the specification's own, as [Synchronizer] picks them;
/// records in key order, versions oldest first. A change held back
/// because who saved it cannot send it yet is among them.
Future<List<WaitingChange>> changesWaiting({
  required FhirAntDb db,
  required String peer,
  required SyncClient local,
  Set<String> alsoSkipped = const {},
}) async {
  bool skipped(String key) {
    final type = key.split('/').first;
    return syncSkippedTypes.contains(type) || alsoSkipped.contains(type);
  }

  final cursor = await db.syncCursor(peer);
  final waitingBefore = await db.syncWaiting(peer);
  final seen = <String, _Seen>{};
  await local.scan(cursor?.localSince, (key, version) {
    seen.putIfAbsent(
      key,
      () => (versionId: version?.versionId, spec: isSpecVersion(version?.json)),
    );
  });
  final keys = Synchronizer._keysUp(seen, waitingBefore, skipped);
  final out = <WaitingChange>[];
  for (var at = 0; at < keys.length; at += SyncClient.pageSize) {
    final chunk =
        keys.sublist(at, (at + SyncClient.pageSize).clamp(0, keys.length));
    final pairs = await db.syncPairs(peer, chunk);
    final todo = Synchronizer._toRead(chunk, pairs, seen, waitingBefore);
    final histories = await local.histories(todo);
    final savers = await db.versionSavers(todo);
    for (final key in todo) {
      final versions = histories[key] ?? await local.history(key);
      final at = {for (final v in versions) v.versionId: v.lastUpdated};
      for (final (:versionId, version: _) in Synchronizer._versionsUp(
        versions,
        pairs[key],
      )) {
        out.add(
          (
            key: key,
            versionId: versionId,
            savedAt: at[versionId]!,
            savedBy: savers[key]?[versionId],
          ),
        );
      }
    }
  }
  return out;
}

/// What a history scan showed of one record on one side: its newest
/// version id (null when the entry carried none) and whether that version
/// is the specification's own copy ([isSpecVersion]).
typedef _Seen = ({String? versionId, bool spec});

/// One record's versions on their way up, and the version here the last
/// of them is.
/// [savers] is who saved each of [versions] here (null: not recorded).
typedef _Up = ({
  String key,
  List<UpVersion> versions,
  List<String?> savers,
  String last,
  int bytes,
});

/// A run of one record's versions saved by one person ([saver], null when
/// not recorded, or when every version goes up as one), the version here
/// it ends at, and its size.
typedef _Run = ({
  String? saver,
  List<UpVersion> versions,
  List<String?> savers,
  String last,
  int bytes,
});

/// What this side holds of a record now: its newest version, whether that
/// is a delete or the specification's own copy, and its content's digest
/// ([contentHash]).
typedef _Here = ({String versionId, bool deleted, bool spec, String hash});

_Here _hereOf(SyncVersion v) => (
      versionId: v.versionId,
      deleted: v.deleted,
      spec: isSpecVersion(v.json),
      hash: contentHash(v.json),
    );

/// Of [above], the versions above a server took down (oldest first), the
/// ones to write here: not the leading ones it holds already (its own,
/// sent up and kept as they were: the same content saved at the same
/// time, with the same clock-ahead mark, [timesThrough]; one the level
/// above marked comes down, so this server's times count it as 0 too),
/// and not one of the conformance resources each server loads at set-up
/// (spec_tag.dart). A delete of a record deleted
/// here by then is written as a second tombstone
/// (`FhirAntDb.addTombstoneOverDelete`). When that leaves none, and the
/// record here (the newest version in [here]) is not the newest above,
/// the newest is written again: the
/// record here moved on after the version it holds. [here]: this
/// server's history of the record; [tombstones]: its tombstone metas.
@visibleForTesting
List<DownVersion> notHeldHere(
  List<DownVersion> above,
  List<SyncVersion> here,
  Map<String, Map<String, dynamic>?> tombstones,
) {
  final current = here.isEmpty ? null : _hereOf(here.last);
  final presentHere = current != null && !current.deleted;
  final held = {
    for (final v in here)
      (
        contentHash(v.json),
        saveOf(
          v,
          v.json == null ? tombstones[v.versionId] : v.json!['meta'],
        ),
      ),
  };
  final out = <DownVersion>[];
  var leading = true;
  for (final v in above) {
    if (leading &&
        held.contains((contentHash(v.json), Synchronizer._saveAbove(v)))) {
      continue;
    }
    leading = false;
    if (v.json != null && isSpecVersion(v.json)) continue;
    out.add(v);
  }
  if (out.isEmpty && above.isNotEmpty) {
    final newest = above.last;
    final same = newest.json == null
        ? !presentHere
        : presentHere && current.hash == contentHash(newest.json);
    if (!same && !(newest.json != null && isSpecVersion(newest.json))) {
      out.add(newest);
    }
  }
  return out;
}

/// One record on its way down: the level above's record ([DownRecord]),
/// the version here it replaces (null when this side does not hold it),
/// and the versions to write here, oldest first: on a phone the newest
/// alone; on a server each version above it does not hold yet.
///
/// [madeFrom]: for a note, the version here its first version that is no
/// copy is a change to (request_authorization.dart [NoteJudge]): the one
/// that last stood above ([SyncPair.stood]), not a version of this side's
/// that lost there. Null when that is the version it replaces, or is not
/// known.
typedef _Down = ({
  DownRecord record,
  _Here? replaces,
  List<DownVersion> versions,
  NoteJudge? madeFrom,
});

/// One sync of this server, the lower side, with the level above it, the
/// peer (Grey 2026-12-15: the cloud server is the top of the chain, the
/// ground server the parent of the phones; the lower side starts every
/// sync, as an OpenMRS Sync 2.0 child does).
///
/// Up: every version saved here since the version the last sync left each
/// record at (`sync_pairs`), oldest first, goes to the level above with
/// `$sync-up` (upper_side.dart) with the version above it builds on; the
/// level above works out what each changed and when (record_times.dart),
/// settles any clash and keeps the result. Versions go up (Grey
/// 2026-12-08, HIPAA R18): the level above's history holds every version
/// saved below.
///
/// Down: the record of everything the level above changed since the last
/// sync (its `_history?_since`, R4B http.html §3.1.0.12), and of everything
/// just sent up, comes back with `$sync-down` and replaces the copy here;
/// no merge here. A server takes every version above it does not hold yet
/// (Grey 2026-12-19: both servers keep every version), so it works out the
/// same field times; a phone takes the current record only. A record saved
/// here after the up step is left as it is and goes up next time
/// (Simple.org: the phone never overwrites a record waiting to upload).
///
/// The cursors move only when every record went through: a refused one is
/// tried again next time rather than skipped for good.
class Synchronizer {
  /// Creates one run.
  Synchronizer({
    required this.db,
    required this.peer,
    required this.local,
    required this.remote,
    required this.report,
    this.floor,
    this.stillHeld,
    this.alsoSkipped = const {},
    this.upAs,
    this.onCursorsMoved,
  });

  /// This server's store, for the sync bookkeeping.
  final FhirAntDb db;

  /// The level above's base URL, the key of the bookkeeping.
  final String peer;

  /// This server.
  final SyncClient local;

  /// The level above, as whoever reads its changes and takes them down:
  /// one who may read every record there (its `_history` asks so).
  final SyncClient remote;

  /// Who sends up each version, by who saved it (a phone: each person on
  /// it, Grey 2026-12-16), or null when every version goes up as [remote]
  /// (a server, as itself).
  final UpAs? upAs;

  /// What the run did.
  final SyncReport report;

  /// This server's storage floor. Writes here go through it in
  /// `syncLocalHandler`; kept for callers that pass it.
  final StorageFloor? floor;

  /// Called before each write to either side; throws when this run must
  /// not write any more ([SyncLeaseLost]).
  final void Function()? stillHeld;

  /// Called, still holding the lease, once a run that went through moved
  /// the cursors: a phone keeps each person's place and takes off what its
  /// people may no longer read (main_server_sync.dart).
  final Future<void> Function()? onCursorsMoved;

  /// Resource types this run leaves alone besides [syncSkippedTypes]
  /// ([deviceSkippedTypes] for a device's sync).
  final Set<String> alsoSkipped;

  /// The most bytes of resources one call carries: under the 16 MiB body a
  /// fhirant server takes by default (`kMaxRequestBody`), with room for the
  /// parameters around them. A larger record goes in a call of its own.
  static const int batchBytes = 4 * 1024 * 1024;

  final Set<String> _touched = {};

  /// Records held back for the next sync ([_hold]).
  final Set<String> _waiting = {};

  /// The newest version here of each record the up step read
  /// ([_up]), so the down step does not read its history again. A save
  /// here after that read is caught by `If-Match` on the version kept here
  /// ([_writeTogether], 412), or, when nothing is written, by
  /// [_savedSince].
  final Map<String, _Here> _readHere = {};

  bool _typeSkipped(String key) {
    final type = key.split('/').first;
    return syncSkippedTypes.contains(type) || alsoSkipped.contains(type);
  }

  /// Runs the sync.
  Future<void> run() async {
    final cursor = await db.syncCursor(peer);
    final waitingBefore = await db.syncWaiting(peer);

    final seenHere = <String, _Seen>{};
    // A history lists each resource's newest version first (R4B http.html
    // §3.1.0.12), so the first entry of a key is the one kept.
    final here = await local.scan(cursor?.localSince, (key, version) {
      seenHere.putIfAbsent(
        key,
        () =>
            (versionId: version?.versionId, spec: isSpecVersion(version?.json)),
      );
    });
    final activeHere = await _up(seenHere, waitingBefore);

    final seenThere = <String, _Seen>{};
    final there = await remote.scan(cursor?.remoteSince, (key, version) {
      seenThere.putIfAbsent(
        key,
        () =>
            (versionId: version?.versionId, spec: isSpecVersion(version?.json)),
      );
    });
    await _down(seenThere, activeHere, here.whole ? seenHere : null);
    if (there.ahead case final ahead?) {
      // The level above's clock, for this device's clock check
      // (clock_check.dart).
      await db.recordClockReading(
        source: peer,
        kind: ClockKind.server,
        ahead: ahead,
        readAt: DateTime.now().toUtc(),
      );
    }

    final considered = {
      for (final k in seenHere.keys)
        if (!_typeSkipped(k) && !seenHere[k]!.spec) k,
      for (final k in seenThere.keys)
        if (!_typeSkipped(k) && !seenThere[k]!.spec) k,
    };
    report
      ..considered = considered.length
      ..unchanged = considered.difference(_touched).length;
    // A record held back for next time (retryLater: changed during the
    // sync, here or above) holds the cursors too: past them, a record
    // nobody saves again would never be looked at (review 2026-12-15).
    // Held back records are kept by name, so the cursors pass them. One
    // held back last time whose send failed this time for another reason
    // (the level above out of reach) is still behind the cursors: it stays
    // on the list until its newest version here has gone up (review
    // 2026-12-16: it was dropped, and never went up).
    final stillBehind = waitingBefore.difference(_waiting).toList();
    if (stillBehind.isNotEmpty) {
      final pairs = await db.syncPairs(peer, stillBehind);
      for (final k in stillBehind) {
        final slash = k.indexOf('/');
        final newest = await db.latestVersionId(
          k.substring(0, slash),
          k.substring(slash + 1),
        );
        if (newest != null && pairs[k]?.local != newest) _waiting.add(k);
      }
    }
    await db.setSyncWaiting(peer, _waiting);
    if (report.failures.isEmpty && report.retryLater.isEmpty) {
      await db.setSyncCursor(
        peer,
        remoteSince: there.latest ?? cursor?.remoteSince,
        localSince: here.latest ?? cursor?.localSince,
      );
      await onCursorsMoved?.call();
    }
  }

  /// Sends up what was saved here since each record's last sync; returns
  /// every record saved here since, sent or not. Each is taken down again
  /// after: a record kept here last time because it was saved during that
  /// sync ([_down]) may hold nothing new to send (saved again unchanged),
  /// and the level above's change to it, read last time, is behind the
  /// cursor now (measured: the phone never got it).
  ///
  /// With [upAs] (a phone), each version goes up as the person who saved
  /// it: a record's versions in runs of one saver each, oldest first, the
  /// next run only once the one before it went through. A run whose saver
  /// cannot send holds back its record ([_waiting]); the records held back
  /// last time ([waitingBefore]) are looked at again whatever the cursor.
  Future<Set<String>> _up(
    Map<String, _Seen> seen,
    Set<String> waitingBefore,
  ) async {
    final active = <String>{};
    final keys = _keysUp(seen, waitingBefore, _typeSkipped);
    for (var at = 0; at < keys.length; at += SyncClient.pageSize) {
      final chunk =
          keys.sublist(at, (at + SyncClient.pageSize).clamp(0, keys.length));
      final pairs = await db.syncPairs(peer, chunk);
      final todo = _toRead(chunk, pairs, seen, waitingBefore);
      final histories = await local.histories(todo);
      // Who saved each version: whom it goes up as, on a phone; on a
      // server, whom a clash the level above settles is told of.
      final savers = await db.versionSavers(todo);
      final runs = <String, List<_Run>>{};
      for (final key in todo) {
        final List<SyncVersion> versions;
        try {
          versions = histories[key] ?? await local.history(key);
        } on SyncFailure catch (e) {
          report.failures.add('$key: read here: $e');
          _touched.add(key);
          continue;
        }
        if (versions.isEmpty) continue;
        active.add(key);
        _readHere[key] = _hereOf(versions.last);
        final up = _versionsUp(
          versions,
          pairs[key],
          // A server sends each version with when, and by whom, it was
          // first saved (fhirant_db local_save.dart); a phone sends none.
          savers: upAs == null ? savers[key] ?? const {} : null,
          deleters: upAs == null && versions.any((v) => v.deleted)
              ? await deletersOf(db, key, savers[key])
              : null,
          tombstones: upAs == null && versions.any((v) => v.deleted)
              ? (await tombstoneMetas(db, [key]))[key]
              : null,
        );
        if (up.isEmpty) {
          // Saved again with nothing changed, or the specification's own.
          // (A refused change is never here: its pair stays before it, so
          // it is among the versions sent up until it goes through.)
          await db.setSyncPair(
            peer,
            key,
            local: versions.last.versionId,
            remote: pairs[key]?.remote,
          );
          continue;
        }
        runs[key] = _runsOf(up, savers[key], versions.last.versionId);
      }
      // Round r sends each record's r-th run, grouped by who sends it.
      final stopped = <String>{};
      for (var round = 0;; round++) {
        final due = <String?, List<_Up>>{};
        for (final MapEntry(:key, value: list) in runs.entries) {
          if (round >= list.length || stopped.contains(key)) continue;
          final run = list[round];
          (due[run.saver] ??= []).add(
            (
              key: key,
              versions: run.versions,
              savers: run.savers,
              last: run.last,
              bytes: run.bytes,
            ),
          );
        }
        if (due.isEmpty) break;
        for (final MapEntry(key: saver, value: items) in due.entries) {
          final SyncClient client;
          if (upAs == null) {
            client = remote;
          } else {
            final sender = await _senderFor(saver);
            if (sender.client == null) {
              for (final item in items) {
                _hold(item.key, sender.why!);
                stopped.add(item.key);
              }
              continue;
            }
            client = sender.client!;
          }
          final batch = <_Up>[];
          var bytes = 0;
          Future<void> send() async {
            final sent = await _sendUp(batch, pairs, client, saver);
            stopped.addAll(batch.map((b) => b.key).where((k) => !sent(k)));
            batch.clear();
            bytes = 0;
          }

          for (final item in items) {
            if (batch.isNotEmpty &&
                (batch.length >= syncWireMaxKeys ||
                    bytes + item.bytes > batchBytes)) {
              await send();
            }
            batch.add(item);
            bytes += item.bytes;
          }
          if (batch.isNotEmpty) await send();
        }
      }
    }
    return active;
  }

  /// The records whose versions may go up, in key order: those [seen]
  /// changed here since the cursor and those held back last time
  /// ([waitingBefore]), less the types left alone ([skipped]) and the
  /// specification's own.
  static List<String> _keysUp(
    Map<String, _Seen> seen,
    Set<String> waitingBefore,
    bool Function(String key) skipped,
  ) =>
      {
        for (final k in seen.keys)
          if (!skipped(k) && !seen[k]!.spec) k,
        for (final k in waitingBefore)
          if (!skipped(k)) k,
      }.toList()
        ..sort();

  /// Of [chunk], the records whose history is read. A record whose newest
  /// version here is the one the last sync left it at has nothing new: its
  /// history is not read. One held back last time is read whatever its
  /// pair says: past the cursors it is not in [seen], and a pair with no
  /// version here (a record deleted above before this side held it)
  /// matched that (review 2026-12-16).
  static List<String> _toRead(
    List<String> chunk,
    Map<String, SyncPair> pairs,
    Map<String, _Seen> seen,
    Set<String> waitingBefore,
  ) =>
      [
        for (final k in chunk)
          if (waitingBefore.contains(k) ||
              pairs[k] == null ||
              pairs[k]!.local != seen[k]?.versionId)
            k,
      ];

  /// [up], one record's versions to send, in runs of one saver each: the
  /// saver of each version by its id ([savers]; null when not recorded).
  /// Each run's `last` is the version here it ends at; the last run's is
  /// [newest], the record's newest version here, past which nothing is
  /// left to send. Without [upAs], one run.
  List<_Run> _runsOf(
    List<({String versionId, UpVersion version})> up,
    Map<String, String>? savers,
    String newest,
  ) {
    int size(UpVersion v) =>
        v.json == null ? 0 : utf8.encode(jsonEncode(v.json)).length;
    final out = <_Run>[];
    for (final (:versionId, :version) in up) {
      final savedBy = savers?[versionId];
      final saver = upAs == null ? null : savedBy;
      if (out.isNotEmpty && out.last.saver == saver) {
        final last = out.removeLast();
        out.add(
          (
            saver: saver,
            versions: [...last.versions, version],
            savers: [...last.savers, savedBy],
            last: versionId,
            bytes: last.bytes + size(version),
          ),
        );
      } else {
        out.add(
          (
            saver: saver,
            versions: [version],
            savers: [savedBy],
            last: versionId,
            bytes: size(version),
          ),
        );
      }
    }
    final end = out.removeLast();
    out.add(
      (
        saver: end.saver,
        versions: end.versions,
        savers: end.savers,
        last: newest,
        bytes: end.bytes,
      ),
    );
    return out;
  }

  final Map<String?, UpSender> _senders = {};

  Future<UpSender> _senderFor(String? saver) async =>
      _senders[saver] ??= await upAs!(saver);

  /// Holds back [key] for the next sync, saying [why].
  void _hold(String key, String why) {
    _touched.add(key);
    if (_waiting.add(key)) report.waiting.add('$key: $why');
  }

  /// The versions of one record to send up: those after the version the
  /// last sync left it at ([pair]'s `local`; all of them when there is
  /// none, or it is not in the history), less the specification's own and
  /// those that changed nothing over the version before them. The level
  /// above works out what each changed (Grey 2026-12-19); none is told it.
  ///
  /// With [savers] (a server sending up), each version goes with when, and
  /// by whom, it was first saved: its local-save extensions, else its save
  /// here by its saver here; a delete with [deleters]' person, and is a
  /// copy when its tombstone meta ([tombstones]) says so.
  static List<({String versionId, UpVersion version})> _versionsUp(
    List<SyncVersion> versions,
    SyncPair? pair, {
    Map<String, String>? savers,
    Map<String, LocalStamp>? deleters,
    Map<String, Map<String, dynamic>?>? tombstones,
  }) {
    final from = pair?.local == null
        ? 0
        : versions.indexWhere((v) => v.versionId == pair!.local) + 1;
    final out = <({String versionId, UpVersion version})>[];
    // The record before each version, as this side held it: a server's
    // copy of a version as sent to it is history, not the record
    // (fhirant_db `localSentCopyUrl`).
    Map<String, dynamic>? before;
    var held = false;
    for (var i = 0; i < versions.length; i++) {
      final v = versions[i];
      final copy = v.deleted
          ? isSentCopyMeta(tombstones?[v.versionId])
          : isSentCopy(v.json);
      if (i >= from && !isSpecVersion(v.json)) {
        if (v.deleted) {
          if (held || copy) {
            out.add(
              (
                versionId: v.versionId,
                version: UpVersion(
                  json: null,
                  changed: const {},
                  deletedAt: v.lastUpdated.millisecondsSinceEpoch,
                  deletedBy: deleters?[v.versionId]?.savedBy,
                  deletedSavedAt: deleters?[v.versionId]?.savedAt,
                  deletedClockAhead:
                      deleters?[v.versionId]?.clockAhead ?? false,
                  sentCopy: copy,
                ),
              ),
            );
          }
        } else if (copy || !held || !sameContent(before, v.json)) {
          // The version that made the record, or made it again after a
          // delete, goes up even when it changed no field (a record of
          // its id alone).
          out.add(
            (
              versionId: v.versionId,
              version: UpVersion(
                // Saved here when it has no saved-at of its own (a server
                // stamps only who saved it, fhirant_db local_save.dart).
                json: savers == null || localSaveOf(v.json) != null
                    ? v.json
                    : withLocalSave(
                        v.json!,
                        switch (v.json!['meta']) {
                          {'lastUpdated': final String at} => at,
                          _ => v.lastUpdated.toUtc().toIso8601String(),
                        },
                        savedBy: savers[v.versionId],
                      ),
                changed: const {},
              ),
            ),
          );
        }
      }
      if (copy) continue;
      before = v.json;
      held = v.json != null;
    }
    return out;
  }

  /// [v] building on [base] above ([UpVersion.base]).
  static UpVersion _withBase(UpVersion v, String? base) => UpVersion(
        json: v.json,
        changed: v.changed,
        deletedAt: v.deletedAt,
        createdAt: v.createdAt,
        replaced: v.replaced,
        deletedBy: v.deletedBy,
        deletedSavedAt: v.deletedSavedAt,
        deletedClockAhead: v.deletedClockAhead,
        base: base,
        sentCopy: v.sentCopy,
      );

  /// One `$sync-up` call through [client], as the person [saver] when a
  /// phone's; records each record the level above took. Returns whether a
  /// record went through.
  Future<bool Function(String key)> _sendUp(
    List<_Up> batch,
    Map<String, SyncPair> pairs,
    SyncClient client,
    String? saver,
  ) async {
    stillHeld?.call();
    _touched.addAll(batch.map((b) => b.key));
    final List<UpResult> results;
    try {
      results = await client.syncUp([
        for (final b in batch)
          for (final (i, v) in b.versions.indexed)
            (
              key: b.key,
              // What these versions build on above: the version this side
              // last took down, or what the level above kept the version
              // sent before them as.
              version: i == 0 ? _withBase(v, pairs[b.key]?.remote) : v,
            ),
      ]);
    } on SyncFailure catch (e) {
      // A whole call's answer says nothing about any one change (its body,
      // its sender, the level above busy or out of reach): nothing is kept
      // as refused, and the cursor stays for the next run.
      // A person the level above lets in but refuses the whole call
      // (403), or no longer lets in (their kept sign-in ended and a new
      // one was refused: MainServerSync): held back, not a failure every
      // run, and the others' sync goes on. A record they may not write is
      // that record's refusal, inside an answer of 200 (upper_side.dart).
      final status = upAs == null ? null : _statusOf(e);
      if (status == 403 || status == 401) {
        final who = (await _senderFor(saver)).who;
        for (final b in batch) {
          _hold(
            b.key,
            status == 403
                ? '$who may not send records up there: $e'
                : '$who could not sign in there: $e',
          );
        }
      } else {
        for (final b in batch) {
          report.failures.add('${b.key}: send up: $e');
        }
      }
      return (_) => false;
    }
    final byKey = {for (final r in results) r.key: r};
    final through = <String>{};
    await db.transaction<void>(() async {
      for (final b in batch) {
        final r = byKey[b.key];
        if (r == null) {
          report.failures.add('${b.key}: the level above did not answer it');
          continue;
        }
        for (final c in r.clashes) {
          report.conflicts.add('${b.key} ${c.wire}');
        }
        // A server's own sync (the ground server's, up to the cloud): the
        // values the level above settled are kept here for review too
        // (Grey 2026-12-18), each with the person here who saved the
        // version that gave it its time; the level above knows only this
        // server. A phone keeps none: the ground server lists its clashes.
        if (upAs == null && r.status == 200 && r.clashes.isNotEmpty) {
          final names = await PeopleNames.load(db);
          await names.addAccounts([...b.savers.nonNulls]);
          String? savedBelow(Clash c) {
            for (var i = 0; i < b.versions.length; i++) {
              // The level above dated each change by the version's save
              // (upper_side.dart upChain): the version saved then.
              final v = b.versions[i];
              final at = v.deleted
                  ? (v.deletedClockAhead ? 0 : msOf(v.deletedSavedAt)) ??
                      v.deletedAt
                  : switch (localSaveOf(v.json)) {
                      final s? => s.clockAhead ? 0 : msOf(s.savedAt),
                      null => null,
                    };
              if (at != null && at == c.belowAt) {
                return switch (b.savers[i]) {
                  final String person => names.of(person),
                  null => null,
                };
              }
            }
            return null;
          }

          await db.addSyncClashes(
            [
              for (final c in r.clashes)
                clashRow(
                  b.key,
                  c.savedBy(below: savedBelow(c)),
                  settledAt: peer,
                  sentBy: null,
                ),
            ],
            at: DateTime.now(),
          );
        }
        if (r.status == 412) {
          report.retryLater.add('${b.key} (changed above during the sync)');
          continue;
        }
        // Refused (a person whose role may not write it, or a change the
        // level above will not take as it is): kept with its answer
        // ([FhirAntDb.refuseSync]) and held back by name, so it is tried
        // every run and the cursor passes it. As a failure it held the
        // cursor, and "last synced" ([MainServerSync.lastCompleted]), for
        // as long as it was refused, which is until someone changes it
        // (review 2026-12-19, reproduced: a 400 froze it three runs).
        if (_isRefusal(r.status)) {
          await _refused(b, saver, r.status, r.detail ?? '');
          if (r.status == 403 && upAs != null) {
            final who = (await _senderFor(saver)).who;
            _hold(b.key, '$who may not write it there: ${r.detail}');
          } else {
            _hold(b.key, 'the level above refused it (${r.status})');
          }
          continue;
        }
        if (r.status != 200) {
          report.failures.add(
            '${b.key}: the level above answered ${r.status}: ${r.detail}',
          );
          continue;
        }
        if (r.wrote > 0) {
          r.deleted ? report.deletedOnPeer++ : report.writtenToPeer++;
        }
        // The level above's version of what this side sent ([UpResult]
        // `sentAs`): what the next version sent builds on. When the record
        // kept above is another version, it differs, so the take-down
        // ([_down]) still takes it, here or on the next run (measured: the
        // settled record never came).
        final remote = r.sentAs ?? pairs[b.key]?.remote;
        // What was sent stands above when the level above kept it as its
        // current version; when another save stands there, the version
        // that last stood stays ([SyncPair.stood]).
        final stood =
            r.versionId != null && r.versionId == r.sentAs ? b.last : null;
        await db.setSyncPair(
          peer,
          b.key,
          local: b.last,
          remote: remote,
          stood: stood,
        );
        pairs[b.key] = (
          local: b.last,
          remote: remote,
          took: pairs[b.key]?.took,
          stood: stood ?? pairs[b.key]?.stood,
        );
        through.add(b.key);
      }
      await db.clearSyncRefused(peer, through.toList());
    });
    return through.contains;
  }

  /// Whether [status], the level above's answer to one change sent up, is
  /// a refusal kept on this side ([FhirAntDb.refuseSync]): a 4xx about the
  /// change or the person's right to write it. Not 401 (a sign-in, or this
  /// phone's own refusal of a person signed out: RemoteEndpoint
  /// refuseBefore; held back for the person), 408 or 429 (the level above
  /// slow or busy), 412 (changed above during the sync, sent again next
  /// time), and not 5xx (the level above failing).
  static bool _isRefusal(int status) =>
      status >= 400 &&
      status < 500 &&
      !const {401, 408, 412, 429}.contains(status);

  /// Keeps [b]'s refusal: its record, the version it was sent through, who
  /// saved it, and the answer.
  Future<void> _refused(_Up b, String? saver, int status, String answer) =>
      db.refuseSync(
        peer,
        b.key,
        versionId: b.last,
        savedBy: saver,
        status: status,
        answer: answer,
        at: DateTime.now(),
      );

  /// Takes down the level above's current record of everything it changed
  /// since the last sync ([seen]) and of everything saved here since
  /// ([activeHere], [_up]). When this side was read whole ([wholeHere]), a
  /// record whose newest version here is not the one the last sync left it
  /// at is taken down too: this store lost it (restored from before the
  /// sync), and the pair alone would say it is here.
  Future<void> _down(
    Map<String, _Seen> seen,
    Set<String> activeHere,
    Map<String, _Seen>? wholeHere,
  ) async {
    // A record held back stays here as it is until it goes up.
    final keys = {
      for (final k in seen.keys)
        if (!_typeSkipped(k) && !seen[k]!.spec) k,
      ...activeHere,
    }.difference(_waiting).toList()
      ..sort();
    for (var at = 0; at < keys.length; at += syncWireMaxKeys) {
      final chunk =
          keys.sublist(at, (at + syncWireMaxKeys).clamp(0, keys.length));
      final pairs = await db.syncPairs(peer, chunk);
      // The version above this side holds through: on a server, the newest
      // whose history it took ([SyncPair.took]); on a phone, which takes
      // only the newest, the one it builds on.
      String? held(String k) =>
          upAs == null ? pairs[k]?.took : pairs[k]?.remote;
      // A record whose newest version above is the one this side last took,
      // and that was not saved here since, is not asked for.
      final todo = [
        for (final k in chunk)
          if (activeHere.contains(k) ||
              pairs[k] == null ||
              held(k) != seen[k]?.versionId ||
              (wholeHere != null && pairs[k]!.local != wholeHere[k]?.versionId))
            k,
      ];
      if (todo.isEmpty) continue;
      final List<DownRecord> records;
      try {
        // A server takes every version above it does not hold (Grey
        // 2026-12-19: both servers keep every version), so it works out
        // the same field times (record_times.dart); a phone the newest.
        // A record this store lost (restored from before the last sync)
        // takes its whole history again.
        bool lost(String k) =>
            wholeHere != null &&
            !activeHere.contains(k) &&
            pairs[k]?.local != wholeHere[k]?.versionId;
        records = upAs == null
            ? await remote.syncDown(
                const [],
                history: {for (final k in todo) k: lost(k) ? null : held(k)},
              )
            : await remote.syncDown(todo);
      } on SyncFailure catch (e) {
        for (final k in todo) {
          report.failures.add('$k: take down: $e');
        }
        _touched.addAll(todo);
        continue;
      }
      await _takeDown(records, pairs);
    }
  }

  /// Writes here what [records] carry, each a record as the level above
  /// holds it, as the down step takes it: a record saved here since it
  /// last went up stays, and goes up next time ([SyncReport.retryLater]);
  /// one already as above has its pair set; the rest are written with
  /// their pairs in the same commit ([_writeTogether]). [pairs] are their
  /// pairs as they stand.
  Future<void> _takeDown(
    List<DownRecord> records,
    Map<String, SyncPair> pairs,
  ) async {
    // A server compares what came down with its own history.
    final mine = await local.histories([
      for (final r in records)
        if (upAs == null || !_readHere.containsKey(r.key)) r.key,
    ]);
    final tombstonesHere = upAs == null
        ? await tombstoneMetas(db, [for (final r in records) r.key])
        : const <String, Map<String, Map<String, dynamic>?>>{};
    final writes = <_Down>[];
    final already = <({String key, _Here? current, DownRecord rec})>[];
    for (final rec in records) {
      final key = rec.key;
      if (rec.status == 404) continue;
      // A phone takes down only what the people syncing may read (Grey
      // 2026-12-26): a record one of its other people saved here, who is
      // not syncing now, is not theirs to take down. It stays as it is,
      // and goes up when its person syncs.
      if (rec.status == 403 && upAs != null) continue;
      if (rec.status != 200) {
        report.failures.add('$key: the level above answered ${rec.status}');
        _touched.add(key);
        continue;
      }
      if (rec.json != null && isSpecVersion(rec.json)) continue;
      var current = _readHere[key];
      var versionsHere = const <SyncVersion>[];
      if (current == null || upAs == null) {
        try {
          versionsHere = mine[key] ?? await local.history(key);
        } on SyncFailure catch (e) {
          report.failures.add('$key: read here: $e');
          _touched.add(key);
          continue;
        }
        current ??= versionsHere.isEmpty ? null : _hereOf(versionsHere.last);
      }
      final pair = pairs[key];
      // Saved here after this record last went up: it stays, and goes up
      // next time. The specification's own copy never goes up, so it is
      // replaced.
      if (current != null &&
          !current.spec &&
          pair?.local != current.versionId) {
        report.retryLater.add('$key (changed here during the sync)');
        _touched.add(key);
        continue;
      }
      final heldHere = current != null && !current.deleted;
      final toWrite = rec.history == null
          ? <DownVersion>[
              if (rec.json == null
                  ? heldHere
                  : !heldHere || current.hash != contentHash(rec.json))
                (
                  versionId: rec.versionId ?? '',
                  json: rec.json,
                  deletedBy: rec.deletedBy,
                  deletedSavedAt: rec.deletedSavedAt,
                  deletedClockAhead: rec.deletedClockAhead,
                  sentCopy: false,
                ),
            ]
          : notHeldHere(
              rec.history!,
              versionsHere,
              tombstonesHere[key] ?? const {},
            );
      if (toWrite.isEmpty) {
        // Already as above: its times and the pair only. A version read
        // by the up step may have been saved over since; then that save
        // stays, and goes up next time.
        if (current != null &&
            _readHere.containsKey(key) &&
            await _savedSince(key, current.versionId)) {
          report.retryLater.add('$key (changed here during the sync)');
          _touched.add(key);
          continue;
        }
        already.add((key: key, current: current, rec: rec));
        continue;
      }
      // A note whose version here lost above is changed from the version
      // that last stood there.
      NoteJudge? madeFrom;
      final stood = pair?.stood;
      if (key.startsWith('DocumentReference/') &&
          stood != null &&
          current != null &&
          stood != current.versionId) {
        try {
          final here =
              versionsHere.isEmpty ? await local.history(key) : versionsHere;
          final at = here.indexWhere((v) => v.versionId == stood);
          if (at >= 0) madeFrom = NoteJudge.madeFrom(here[at].json);
        } on SyncFailure catch (e) {
          report.failures.add('$key: read here: $e');
          _touched.add(key);
          continue;
        }
      }
      // A server takes a note's history, and a version kept above as
      // history only may come before the first that is not: that one is a
      // change to the version held here now, not to the copy before it.
      if (madeFrom == null &&
          upAs == null &&
          key.startsWith('DocumentReference/') &&
          versionsHere.isNotEmpty) {
        madeFrom = NoteJudge.madeFrom(versionsHere.last.json);
      }
      writes.add(
        (
          record: rec,
          replaces: current,
          versions: toWrite,
          madeFrom: madeFrom,
        ),
      );
    }
    // One commit for them all (measured 2026-12-15: two writes each,
    // outside a transaction, for 501 records).
    await db.transaction<void>(() async {
      for (final a in already) {
        await db.setSyncPair(
          peer,
          a.key,
          local: a.current?.versionId,
          remote: a.rec.versionId,
          took: upAs == null ? a.rec.versionId : null,
          stood: a.current?.versionId,
        );
      }
    });
    await _writeHere(writes);
  }

  /// Takes down [records], each the newest version above of its record as
  /// a live update brought it (live_client.dart), as the down step takes
  /// the records a sync brings ([_takeDown]). A record whose version above
  /// (a delete's own, too) is not newer than the one this side last took
  /// is left alone: a live update that arrives after a sync took the same
  /// or a later version never sets the record back, nor deletes one made
  /// again since. A record with no version is left alone too.
  ///
  /// The caller holds the store's sync lease.
  Future<void> takeLive(List<DownRecord> records) async {
    if (records.isEmpty) return;
    final pairs = await db.syncPairs(peer, [for (final r in records) r.key]);
    final taken = <DownRecord>[];
    for (final r in records) {
      // What a sync leaves alone, a live update does too, whatever sent it.
      if (_typeSkipped(r.key)) continue;
      final v = r.versionId;
      if (v == null) continue;
      final above = pairs[r.key]?.remote;
      if (above != null && !versionAfter(v, above)) continue;
      taken.add(r);
    }
    await _takeDown(taken, pairs);
  }

  /// The status the reply carried ([SyncFailure.status]).
  static int? _statusOf(SyncFailure e) => e.status;

  /// Whether [key] has a version here newer than [versionId].
  Future<bool> _savedSince(String key, String versionId) async {
    final slash = key.indexOf('/');
    final newest = await db.latestVersionId(
      key.substring(0, slash),
      key.substring(slash + 1),
    );
    return newest != versionId;
  }

  /// When [v], a version above, was first saved, and whether that time is
  /// marked ahead of a server's clock, as [saveOf] reads it: what tells it
  /// from another version.
  static SaveTime _saveAbove(DownVersion v) {
    if (v.json == null) {
      return (at: msOf(v.deletedSavedAt) ?? 0, ahead: v.deletedClockAhead);
    }
    final stamp = localSaveOf(v.json);
    final meta = v.json!['meta'];
    return (
      at: msOf(stamp?.savedAt) ??
          msOf(meta is Map ? meta['lastUpdated'] : null) ??
          0,
      ahead: stamp?.clockAhead ?? false,
    );
  }

  /// Writes [writes] here in one history Bundle (R4B http.html
  /// §3.1.0.11.4, applied as a transaction): each record's versions in the
  /// order they were saved above, the oldest over the version here it
  /// replaces. When the Bundle is refused (a record changed here
  /// meanwhile, 412, or one refused), one Bundle each, so a refusal holds
  /// back only its own record.
  Future<void> _writeHere(List<_Down> writes) async {
    if (writes.isEmpty) return;
    stillHeld?.call();
    if (writes.length > 1 && await _writeTogether(writes)) return;
    for (final w in writes) {
      await _writeTogether([w]);
    }
  }

  /// One history Bundle of [writes]; whether it was written. A lone
  /// write's refusal is recorded.
  Future<bool> _writeTogether(List<_Down> writes) async {
    final entries = <Map<String, dynamic>>[];
    // A server keeps when, and by whom, a delete was first saved in its
    // tombstone, and whether it is a copy as sent above (fhirant_db
    // local_save.dart); a phone carries none.
    final tombstones = <int, Map<String, dynamic>>{};
    // The deletes written over a record read as deleted
    // (syncTombstoneOverDeleteKey).
    final overDeleted = <int>{};
    // How each note's entry is asked about (syncNoteJudgeKey), by entry
    // index: a version kept above as history only, not at all; the first
    // of the others as a change to the version that last stood above,
    // each later one as a change to the one before it.
    final judges = <int, NoteJudge>{};
    for (final w in writes) {
      final at = entries.length;
      final vs = w.versions;
      if (w.record.key.startsWith('DocumentReference/')) {
        var from = w.madeFrom;
        for (final (i, v) in vs.indexed) {
          // historyEntries lists them newest first.
          final entry = at + vs.length - 1 - i;
          if (v.json == null ? v.sentCopy : isSentCopy(v.json)) {
            judges[entry] = const NoteJudge.unjudged();
            continue;
          }
          if (from != null) judges[entry] = from;
          from = NoteJudge.madeFrom(v.json);
        }
      }
      var present = w.replaces != null && !w.replaces!.deleted;
      for (final (i, v) in vs.indexed) {
        if (v.json == null && !present) overDeleted.add(at + vs.length - 1 - i);
        present = v.json != null;
      }
      entries.addAll(
        SyncClient.historyEntries(
          w.record.key,
          [for (final v in vs) SyncVersion(v.versionId, DateTime(0), v.json)],
          ifMatch: w.replaces != null && !w.replaces!.deleted
              ? w.replaces!.versionId
              : null,
        ),
      );
      if (upAs != null) continue;
      for (final (i, v) in vs.indexed) {
        if (v.json != null || v.deletedSavedAt == null) continue;
        // historyEntries lists them newest first.
        tombstones[at + vs.length - 1 - i] = {
          'extension': localSaveExtensions(
            v.deletedSavedAt!,
            savedBy: v.deletedBy,
            sentCopy: v.sentCopy,
            clockAhead: v.deletedClockAhead,
          ),
        };
      }
    }
    final versionIds = <String, String>{};
    Future<void> keepPairs(List<WrittenVersion> written) async {
      final byKey = {for (final w in writes) w.record.key: w};
      final count = <String, int>{};
      for (final v in written) {
        if (!byKey.containsKey(v.key)) throw StateError('${v.key}: not sent');
        count[v.key] = (count[v.key] ?? 0) + 1;
        final slash = v.key.indexOf('/');
        final versionId = v.versionId ??
            await db.latestVersionId(
              v.key.substring(0, slash),
              v.key.substring(slash + 1),
            );
        if (versionId == null) throw StateError('${v.key}: no version');
        versionIds[v.key] = versionId;
      }
      for (final w in writes) {
        final key = w.record.key;
        if (count[key] != w.versions.length) {
          throw StateError(
            '$key: the Bundle wrote ${count[key] ?? 0} versions, '
            'not ${w.versions.length}',
          );
        }
        // The pair in the same commit as the record: written after it, a
        // stop between the two left a version here past the pair, saved by
        // nobody, held back for good (review 2026-12-16).
        await db.setSyncPair(
          peer,
          key,
          local: versionIds[key],
          remote: w.record.versionId,
          took: upAs == null ? w.record.versionId : null,
          stood: versionIds[key],
        );
      }
    }

    String? refusal;
    int? refusedStatus;
    try {
      // What the level above took, under the same note rule
      // (request_authorization.dart [syncDownZoneKey]).
      final answers = await runZoned(
        () => local.bundle(
          'history',
          entries,
          context: {
            syncWrittenHookKey: keepPairs,
            syncTombstoneMetaKey: tombstones,
            if (upAs == null) syncTombstoneOverDeleteKey: overDeleted,
            if (judges.isNotEmpty) syncNoteJudgeKey: judges,
          },
        ),
        zoneValues: {syncDownZoneKey: true},
      );
      final failed = answers.where((a) => a.status < 200 || a.status >= 300);
      if (failed.isNotEmpty) {
        refusedStatus = failed.first.status;
        refusal = '${failed.first.status}: ${failed.first.detail}';
      }
    } on SyncFailure catch (e) {
      refusal = e.message;
      refusedStatus = _statusOf(e);
    }
    if (refusal != null) {
      if (writes.length == 1) {
        final key = writes.single.record.key;
        _touched.add(key);
        if (refusedStatus == 412) {
          report.retryLater.add('$key (changed here during the sync)');
        } else {
          report.failures.add('$key: write here: $refusal');
        }
      }
      return false;
    }
    for (final w in writes) {
      final key = w.record.key;
      if (!versionIds.containsKey(key)) {
        throw StateError('$key: written with no pair');
      }
      _touched.add(key);
      w.record.json == null ? report.deletedHere++ : report.writtenHere++;
    }
    return true;
  }
}
