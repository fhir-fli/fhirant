import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/services/storage_floor.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';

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
}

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
  /// store's lease; returns it, or null when one is already running.
  Future<SyncJob?> start({
    required FhirAntDb db,
    required String peer,
    required SyncClient local,
    required SyncClient remote,
    StorageFloor? floor,
    Set<String> alsoSkipped = const {},
    void Function()? onDone,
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
        report: job.report,
        stillHeld: () {
          if (lost) throw const SyncLeaseLost();
        },
      ).run().then(
        (_) {},
        onError: (Object e, StackTrace st) {
          job.error = '$e';
          FhirantLogging().logError('\$sync with $peer failed', e, st);
        },
      ).whenComplete(() async {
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

/// What a history scan showed of one record on one side: its newest
/// version id (null when the entry carried none) and whether that version
/// is the specification's own copy ([isSpecVersion]).
typedef _Seen = ({String? versionId, bool spec});

/// One record's versions on their way up, and the version here the last
/// of them is.
typedef _Up = ({String key, List<UpVersion> versions, String last, int bytes});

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

/// One record on its way down: the level above's record ([DownRecord]) and
/// the version here it replaces (null when this side does not hold it).
typedef _Down = ({DownRecord record, _Here? replaces});

/// One sync of this server, the lower side, with the level above it, the
/// peer (Grey 2026-12-15: the cloud server is the top of the chain, the
/// ground server the parent of the phones; the lower side starts every
/// sync, as an OpenMRS Sync 2.0 child does).
///
/// Up: every version saved here since the version the last sync left each
/// record at (`sync_pairs`), oldest first, goes to the level above with
/// `$sync-up` (upper_side.dart), each with the fields it changed and when
/// (record_times.dart). The level above settles any clash and keeps the
/// result. Versions go up (Grey 2026-12-08, HIPAA R18): the level above's
/// history holds every version saved below.
///
/// Down: the current record of everything the level above changed since
/// the last sync (its `_history?_since`, R4B http.html §3.1.0.12), and of
/// everything just sent up, comes back with `$sync-down` and replaces the
/// copy here, with its field times; no merge here. A record saved here
/// after the up step is left as it is and goes up next time (Simple.org:
/// the phone never overwrites a record waiting to upload). Current records
/// come down: this side does not get the level above's history.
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
  });

  /// This server's store, for the sync bookkeeping and the field times.
  final FhirAntDb db;

  /// The level above's base URL, the key of the bookkeeping.
  final String peer;

  /// This server.
  final SyncClient local;

  /// The level above.
  final SyncClient remote;

  /// What the run did.
  final SyncReport report;

  /// This server's storage floor. Writes here go through it in
  /// `syncLocalHandler`; kept for callers that pass it.
  final StorageFloor? floor;

  /// Called before each write to either side; throws when this run must
  /// not write any more ([SyncLeaseLost]).
  final void Function()? stillHeld;

  /// Resource types this run leaves alone besides [syncSkippedTypes]
  /// ([deviceSkippedTypes] for a device's sync).
  final Set<String> alsoSkipped;

  /// The most bytes of resources one call carries: under the 16 MiB body a
  /// fhirant server takes by default (`kMaxRequestBody`), with room for the
  /// parameters around them. A larger record goes in a call of its own.
  static const int batchBytes = 4 * 1024 * 1024;

  final Set<String> _touched = {};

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
    final activeHere = await _up(seenHere);

    final seenThere = <String, _Seen>{};
    final there = await remote.scan(cursor?.remoteSince, (key, version) {
      seenThere.putIfAbsent(
        key,
        () =>
            (versionId: version?.versionId, spec: isSpecVersion(version?.json)),
      );
    });
    await _down(seenThere, activeHere, here.whole ? seenHere : null);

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
    if (report.failures.isEmpty && report.retryLater.isEmpty) {
      await db.setSyncCursor(
        peer,
        remoteSince: there.latest ?? cursor?.remoteSince,
        localSince: here.latest ?? cursor?.localSince,
      );
    }
  }

  /// Sends up what was saved here since each record's last sync; returns
  /// every record saved here since, sent or not. Each is taken down again
  /// after: a record kept here last time because it was saved during that
  /// sync ([_down]) may hold nothing new to send (saved again unchanged),
  /// and the level above's change to it, read last time, is behind the
  /// cursor now (measured: the phone never got it).
  Future<Set<String>> _up(Map<String, _Seen> seen) async {
    final active = <String>{};
    final keys = [
      for (final k in seen.keys)
        if (!_typeSkipped(k) && !seen[k]!.spec) k,
    ]..sort();
    final batch = <_Up>[];
    var bytes = 0;
    for (var at = 0; at < keys.length; at += SyncClient.pageSize) {
      final chunk =
          keys.sublist(at, (at + SyncClient.pageSize).clamp(0, keys.length));
      final pairs = await db.syncPairs(peer, chunk);
      // A record whose newest version here is the one the last sync left
      // it at has nothing new: its history is not read.
      final todo = [
        for (final k in chunk)
          if (pairs[k] == null || pairs[k]!.local != seen[k]!.versionId) k,
      ];
      final histories = await local.histories(todo);
      final rows = await db.syncTimes(todo);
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
        final up = _versionsUp(versions, rows[key] ?? const {}, pairs[key]);
        if (up.isEmpty) {
          // Saved again with nothing changed, or the specification's own.
          await db.setSyncPair(
            peer,
            key,
            local: versions.last.versionId,
            remote: pairs[key]?.remote,
          );
          continue;
        }
        final size = up.fold<int>(
          0,
          (n, v) =>
              n + (v.json == null ? 0 : utf8.encode(jsonEncode(v.json)).length),
        );
        if (batch.isNotEmpty &&
            (batch.length >= syncWireMaxKeys || bytes + size > batchBytes)) {
          await _sendUp(batch, pairs);
          batch.clear();
          bytes = 0;
        }
        batch.add(
          (key: key, versions: up, last: versions.last.versionId, bytes: size),
        );
        bytes += size;
      }
      if (batch.isNotEmpty) {
        await _sendUp(batch, pairs);
        batch.clear();
        bytes = 0;
      }
    }
    return active;
  }

  /// The versions of one record to send up: those after the version the
  /// last sync left it at ([pair]'s `local`; all of them when there is
  /// none, or it is not in the history), less the specification's own,
  /// each with the fields it changed over the version before it.
  static List<UpVersion> _versionsUp(
    List<SyncVersion> versions,
    Map<String, ({String hash, String times})> rows,
    ({String? local, String? remote})? pair,
  ) {
    final times = timesThrough(versions, rows);
    final from = pair?.local == null
        ? 0
        : versions.indexWhere((v) => v.versionId == pair!.local) + 1;
    final out = <UpVersion>[];
    for (var i = from; i < versions.length; i++) {
      final v = versions[i];
      if (isSpecVersion(v.json)) continue;
      final before = i > 0 ? times[i - 1] : null;
      if (v.deleted) {
        if (before == null || before.deletedAt != null) continue;
        out.add(
          UpVersion(
            json: null,
            changed: const {},
            deletedAt: times[i].deletedAt,
          ),
        );
        continue;
      }
      final changed = changedTimes(before, times[i]);
      // The version that made the record, or made it again after a delete,
      // goes up even when it changed no field (a record of its id alone).
      final made = before == null || before.deletedAt != null;
      if (changed.isEmpty && !made) continue;
      out.add(
        UpVersion(
          json: v.json,
          changed: changed,
          createdAt: made ? v.lastUpdated.millisecondsSinceEpoch : null,
          replaced: {
            for (final name in changed.keys)
              if (before?.fields[name] case final at?) name: at,
          },
        ),
      );
    }
    return out;
  }

  /// One `$sync-up` call; records each record the level above took.
  Future<void> _sendUp(
    List<_Up> batch,
    Map<String, ({String? local, String? remote})> pairs,
  ) async {
    stillHeld?.call();
    _touched.addAll(batch.map((b) => b.key));
    final List<UpResult> results;
    try {
      results = await remote.syncUp([
        for (final b in batch)
          for (final v in b.versions) (key: b.key, version: v),
      ]);
    } on SyncFailure catch (e) {
      for (final b in batch) {
        report.failures.add('${b.key}: send up: $e');
      }
      return;
    }
    final byKey = {for (final r in results) r.key: r};
    await db.transaction<void>(() async {
      for (final b in batch) {
        final r = byKey[b.key];
        if (r == null) {
          report.failures.add('${b.key}: the level above did not answer it');
          continue;
        }
        for (final c in r.clashes) {
          report.conflicts.add('${b.key} $c');
        }
        if (r.status == 412) {
          report.retryLater.add('${b.key} (changed above during the sync)');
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
        // The level above's version is not this side's until it comes
        // down ([_down]): left as it was, so a run that fails here takes
        // it down next time (measured: the settled record never came).
        await db.setSyncPair(
          peer,
          b.key,
          local: b.last,
          remote: pairs[b.key]?.remote,
        );
      }
    });
  }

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
    final keys = {
      for (final k in seen.keys)
        if (!_typeSkipped(k) && !seen[k]!.spec) k,
      ...activeHere,
    }.toList()
      ..sort();
    for (var at = 0; at < keys.length; at += syncWireMaxKeys) {
      final chunk =
          keys.sublist(at, (at + syncWireMaxKeys).clamp(0, keys.length));
      final pairs = await db.syncPairs(peer, chunk);
      // A record whose newest version above is the one this side last took,
      // and that was not saved here since, is not asked for.
      final todo = [
        for (final k in chunk)
          if (activeHere.contains(k) ||
              pairs[k] == null ||
              pairs[k]!.remote != seen[k]?.versionId ||
              (wholeHere != null && pairs[k]!.local != wholeHere[k]?.versionId))
            k,
      ];
      if (todo.isEmpty) continue;
      final List<DownRecord> records;
      try {
        records = await remote.syncDown(todo);
      } on SyncFailure catch (e) {
        for (final k in todo) {
          report.failures.add('$k: take down: $e');
        }
        _touched.addAll(todo);
        continue;
      }
      final mine = await local.histories([
        for (final r in records)
          if (!_readHere.containsKey(r.key)) r.key,
      ]);
      final writes = <_Down>[];
      final already = <({String key, _Here? current, DownRecord rec})>[];
      for (final rec in records) {
        final key = rec.key;
        if (rec.status == 404) continue;
        if (rec.status != 200) {
          report.failures.add('$key: the level above answered ${rec.status}');
          _touched.add(key);
          continue;
        }
        if (rec.json != null && isSpecVersion(rec.json)) continue;
        var current = _readHere[key];
        if (current == null) {
          final List<SyncVersion> versions;
          try {
            versions = mine[key] ?? await local.history(key);
          } on SyncFailure catch (e) {
            report.failures.add('$key: read here: $e');
            _touched.add(key);
            continue;
          }
          current = versions.isEmpty ? null : _hereOf(versions.last);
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
        if (rec.json == null
            ? !heldHere
            : heldHere && current.hash == contentHash(rec.json)) {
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
        writes.add((record: rec, replaces: current));
      }
      // One commit for them all (measured 2026-12-15: two writes each,
      // outside a transaction, for 501 records).
      await db.transaction<void>(() async {
        for (final a in already) {
          if (a.current != null) {
            await db.setSyncTimes(
              a.key,
              a.current!.versionId,
              contentHash: a.current!.hash,
              times: a.rec.times.toJson(),
            );
          }
          await db.setSyncPair(
            peer,
            a.key,
            local: a.current?.versionId,
            remote: a.rec.versionId,
          );
        }
      });
      await _writeHere(writes);
    }
  }

  /// Whether [key] has a version here newer than [versionId].
  Future<bool> _savedSince(String key, String versionId) async {
    final slash = key.indexOf('/');
    final newest = await db.latestVersionId(
      key.substring(0, slash),
      key.substring(slash + 1),
    );
    return newest != versionId;
  }

  /// Writes [writes] here in one transaction, each with its field times in
  /// the same commit; when the transaction is refused (a record changed
  /// here meanwhile, 412, or one refused), one transaction each, so a
  /// refusal holds back only its own record.
  Future<void> _writeHere(List<_Down> writes) async {
    if (writes.isEmpty) return;
    stillHeld?.call();
    if (writes.length > 1 && await _writeTogether(writes)) return;
    for (final w in writes) {
      await _writeTogether([w]);
    }
  }

  /// One transaction of [writes]; whether it was written. A lone write's
  /// refusal is recorded.
  Future<bool> _writeTogether(List<_Down> writes) async {
    final entries = [
      for (final w in writes)
        {
          if (w.record.json != null) 'resource': w.record.json,
          'request': {
            'method': w.record.json == null ? 'DELETE' : 'PUT',
            'url': w.record.key,
            if (w.replaces != null && !w.replaces!.deleted)
              'ifMatch': 'W/"${w.replaces!.versionId}"',
          },
        },
    ];
    final versionIds = <String, String>{};
    Future<void> keepTimes(List<WrittenVersion> written) async {
      final byKey = {for (final w in writes) w.record.key: w.record};
      for (final v in written) {
        final rec = byKey[v.key];
        if (rec == null) throw StateError('${v.key}: not one sent');
        final slash = v.key.indexOf('/');
        final versionId = v.versionId ??
            await db.latestVersionId(
              v.key.substring(0, slash),
              v.key.substring(slash + 1),
            );
        if (versionId == null) throw StateError('${v.key}: no version');
        await db.setSyncTimes(
          v.key,
          versionId,
          contentHash: contentHash(v.json),
          times: rec.times.toJson(),
        );
        versionIds[v.key] = versionId;
      }
    }

    String? refusal;
    int? refusedStatus;
    try {
      final answers = await local.bundle(
        'transaction',
        entries,
        context: {syncWrittenHookKey: keepTimes},
      );
      final failed = answers.where((a) => a.status < 200 || a.status >= 300);
      if (failed.isNotEmpty) {
        refusedStatus = failed.first.status;
        refusal = '${failed.first.status}: ${failed.first.detail}';
      }
    } on SyncFailure catch (e) {
      refusal = e.message;
      // The status the reply carried (`... answered 412: ...`); the text
      // after it may hold any number (a free-space count, an id).
      refusedStatus = int.tryParse(
        RegExp(r'answered (\d{3})').firstMatch(e.message)?.group(1) ?? '',
      );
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
    await db.transaction<void>(() async {
      for (final w in writes) {
        final key = w.record.key;
        _touched.add(key);
        w.record.json == null ? report.deletedHere++ : report.writtenHere++;
        await db.setSyncPair(
          peer,
          key,
          local: versionIds[key],
          remote: w.record.versionId,
        );
      }
    });
    return true;
  }
}
