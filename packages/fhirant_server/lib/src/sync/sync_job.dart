import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/services/storage_floor.dart';
import 'package:fhirant_server/src/sync/merge.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';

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

  /// Written to the peer (created, updated or brought back).
  int writtenToPeer = 0;

  /// Written here.
  int writtenHere = 0;

  /// Deleted on the peer.
  int deletedOnPeer = 0;

  /// Deleted here.
  int deletedHere = 0;

  /// Fields both sides changed, each decided by the later save.
  final List<String> conflicts = [];

  /// Resources one side changed while the sync was writing them (412);
  /// the next sync takes them up again.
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
    bool peerIsUpstream = false,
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
        peerIsUpstream: peerIsUpstream,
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

/// What a history scan showed of one resource on one side: its newest
/// version id (null when the entry carried none) and whether that version
/// is a delete.
typedef _Seen = ({String? versionId, bool deleted});

/// A resource on its way to the other side in a batch: its key, the JSON,
/// the version it was copied from, its size in bytes, and, to an upstream
/// peer, every version this side holds, oldest first (the last is [json]).
typedef _Copy = ({
  String key,
  Map<String, dynamic> json,
  String source,
  int bytes,
  List<SyncVersion>? versions,
});

/// Brings this server and a peer to the same content for every resource
/// either changed since the last sync between them.
///
/// Both sides' histories since the last sync are read page by page
/// (`_history?_since`, R4B http.html §3.1.0.12), this side's first. Three
/// kinds of resource come out of that read:
///
/// - Unchanged: the newest version each side shows is the one the last
///   sync left it at (`sync_pairs`), or the side shows none. A sync's own
///   writes are of this kind on the next run. Nothing more is read.
/// - A copy: both sides were read whole (no earlier sync, or a clock set
///   back) and only one side ever had the resource. Its newest version, in
///   the page already read, is written to the other side in batches
///   (R4B http.html §3.1.0.11), which is what a first sync mostly is: a
///   first sync of 10,000 that read each resource's history and wrote each
///   on its own took 1,227 s (tool/sync_cost_2026-11-20/RESULTS.md). The
///   Android FHIR SDK uploads the same way, in Bundles of up to 500
///   (android-fhir 28a5034, UploadStrategy.forBundleRequest).
/// - Everything else: both sides' histories of it are read, each split at
///   the version the last sync left it at, merged ([mergeResource]), the
///   result written to the peer, then here, and the versions both now hold
///   recorded. The peer is written first: when the peer takes the merge and
///   this side cannot (it changed in between, 412), the peer holds the
///   merge and the next sync's rule for "neither changed, different
///   values" (take the peer's) carries it here. When the peer cannot take
///   it, nothing is recorded and the next sync starts over.
///
/// The history cursors move only when every resource went through: a
/// refused write is tried again next time rather than skipped for good.
///
/// Versions go up, current records come down (Grey 2026-12-08). To a peer that
/// is this server's upstream ([peerIsUpstream]: a phone's main server, the main
/// server's cloud server), every version this side saved since the last sync
/// goes too, oldest first, before the merged result, in one history Bundle
/// applied whole ([SyncClient.replay]); a copy carries its whole history. So a
/// value that lost a clash, or an edit made and changed again between two
/// syncs, is in the upstream's history of the record, whichever phone synced
/// first: the main server is where the record is reviewed (HIPAA integrity,
/// fhir-fli/hipaa-program risk R18; Scarab SYNC-PLAN.md, "the other value stays
/// in the record's history"). Down, only the merged record is written, as
/// before: a phone holds the record, not the main server's history of it.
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
    this.peerIsUpstream = false,
    this.alsoSkipped = const {},
  });

  /// This server's store, for the sync bookkeeping.
  final FhirAntDb db;

  /// The peer's base URL, the key of the bookkeeping.
  final String peer;

  /// This server.
  final SyncClient local;

  /// The peer.
  final SyncClient remote;

  /// What the run did.
  final SyncReport report;

  /// This server's storage floor, checked before each write here.
  final StorageFloor? floor;

  /// Called before each write to either side; throws when this run must
  /// not write any more ([SyncLeaseLost]).
  final void Function()? stillHeld;

  /// Whether the peer is this server's upstream, which is sent every
  /// version this side saved, not only the merged record.
  final bool peerIsUpstream;

  /// Resource types this run leaves alone besides [syncSkippedTypes]
  /// ([deviceSkippedTypes] for a device's sync).
  final Set<String> alsoSkipped;

  /// The most bytes of resources one batch carries: under the 16 MiB body
  /// a fhirant peer takes by default (`maxRequestBody`), with room for the
  /// Bundle around them. A larger resource goes in a batch of its own.
  static const int batchBytes = 4 * 1024 * 1024;

  final List<_Copy> _toHere = [];
  final List<_Copy> _toPeer = [];
  int _toHereBytes = 0;
  int _toPeerBytes = 0;

  /// Keys whose newest version on that side is the specification's
  /// ([isSpecVersion]).
  final Set<String> _specHere = {};
  final Set<String> _specThere = {};

  /// Whether the sync leaves [key] alone: a type in [syncSkippedTypes] or
  /// [alsoSkipped], or
  /// a resource that, on every side that changed it, is still the
  /// specification's. An administrator's edit saves it without the tag
  /// (`FhirDao.serverOwnedTags`), and then it is this server's own and
  /// syncs as any resource.
  bool _skipped(String key) {
    final type = key.split('/').first;
    if (syncSkippedTypes.contains(type) || alsoSkipped.contains(type)) {
      return true;
    }
    final here = _seenHere.containsKey(key);
    final there = _seenThere.containsKey(key);
    return (here || there) &&
        (!here || _specHere.contains(key)) &&
        (!there || _specThere.contains(key));
  }

  final Map<String, _Seen> _seenHere = {};
  final Map<String, _Seen> _seenThere = {};

  /// Runs the sync.
  Future<void> run() async {
    final cursor = await db.syncCursor(peer);

    final seenHere = _seenHere;
    // A history lists each resource's newest version first (R4B
    // http.html §3.1.0.12), so the first entry of a key is the one kept.
    final here = await local.scan(cursor?.localSince, (key, version) {
      if (seenHere.containsKey(key)) return;
      seenHere[key] =
          (versionId: version?.versionId, deleted: version?.deleted ?? false);
      if (isSpecVersion(version?.json)) _specHere.add(key);
    });

    final seenThere = _seenThere;
    final copied = <String>{};
    final there = await remote.scan(cursor?.remoteSince, (key, version) async {
      if (seenThere.containsKey(key)) return;
      seenThere[key] =
          (versionId: version?.versionId, deleted: version?.deleted ?? false);
      if (isSpecVersion(version?.json)) _specThere.add(key);
      // Only the peer ever had it: its newest version, read just now.
      if (here.whole &&
          !_skipped(key) &&
          !seenHere.containsKey(key) &&
          version != null &&
          !version.deleted) {
        copied.add(key);
        await _queue(key, version, toPeer: false);
      }
    });
    await _flush(toPeer: false);

    if (here.whole && there.whole) {
      // Only this side ever had it. The whole history is read again rather
      // than held from the first read: holding every resource's JSON for a
      // store the size of MIMIC-IV (928,935 resources) is not needed when
      // the second read is in process.
      final pushed = <String>{};
      await local.scan(null, (key, version) async {
        if (!pushed.add(key) ||
            _skipped(key) ||
            seenThere.containsKey(key) ||
            !seenHere.containsKey(key) ||
            version == null ||
            version.deleted) {
          return;
        }
        copied.add(key);
        await _queue(
          key,
          version,
          toPeer: true,
          versions: peerIsUpstream
              ? _ownVersions(await local.history(key), firstCopy: true)
              : null,
        );
      });
      await _flush(toPeer: true);
    }

    final keys = {...seenHere.keys, ...seenThere.keys}
        .where((k) => !_skipped(k))
        .toList()
      ..sort();
    report.considered = keys.length;
    final rest = [
      for (final k in keys)
        if (!copied.contains(k)) k,
    ];
    for (var at = 0; at < rest.length; at += SyncClient.pageSize) {
      final chunk = rest.sublist(
        at,
        (at + SyncClient.pageSize).clamp(0, rest.length),
      );
      // The pairs of a page of keys in one query. A sync of 10,000 that
      // changed nothing took 10.2 s with one query a key, 5.3 s with this
      // (measured 2026-11-20).
      final pairs = await db.syncPairs(peer, chunk);
      // Both sides' histories of every key the pairs do not settle, a
      // page of keys in one request each side ([SyncClient.histories]).
      final read = [
        for (final key in chunk)
          if (!_settled(pairs[key], seenHere[key], seenThere[key])) key,
      ];
      // A key either side left out is read on its own in [_syncOne],
      // where its failure holds back only itself.
      final mine = await local.histories(read);
      final theirs = await remote.histories(read);
      for (final key in chunk) {
        try {
          await _syncOne(
            key,
            pairs[key],
            seenHere: seenHere[key],
            seenThere: seenThere[key],
            mine: mine[key],
            theirs: theirs[key],
          );
        } on SyncFailure catch (e) {
          report.failures.add('$key: $e');
        }
      }
    }
    // What [_syncOne] found only one side has, in batches like a first
    // sync's copies.
    await _flush(toPeer: true);
    await _flush(toPeer: false);
    if (report.failures.isEmpty) {
      await db.setSyncCursor(
        peer,
        remoteSince: there.latest ?? cursor?.remoteSince,
        localSince: here.latest ?? cursor?.localSince,
      );
    }
  }

  /// [versions] less the specification's copies ([isSpecVersion]): each
  /// server holds its own, so an upstream is sent only what was saved here.
  /// For a first copy ([firstCopy]: the peer has never had the resource),
  /// also less the deletes before the first save left: a peer refuses a
  /// delete of what it does not hold (404), and the whole Bundle with it.
  static List<SyncVersion> _ownVersions(
    List<SyncVersion> versions, {
    bool firstCopy = false,
  }) {
    final own = [
      for (final v in versions)
        if (!isSpecVersion(v.json)) v,
    ];
    if (!firstCopy) return own;
    final from = own.indexWhere((v) => !v.deleted);
    return from < 0 ? const [] : own.sublist(from);
  }

  Future<void> _queue(
    String key,
    SyncVersion version, {
    required bool toPeer,
    List<SyncVersion>? versions,
  }) async {
    final bytes = versions == null
        ? utf8.encode(jsonEncode(version.json)).length
        : versions.fold<int>(
            0,
            (n, v) =>
                n + (v.deleted ? 0 : utf8.encode(jsonEncode(v.json)).length),
          );
    final queued = toPeer ? _toPeerBytes : _toHereBytes;
    final list = toPeer ? _toPeer : _toHere;
    if (list.isNotEmpty &&
        (list.length >= SyncClient.pageSize || queued + bytes > batchBytes)) {
      await _flush(toPeer: toPeer);
    }
    list.add(
      (
        key: key,
        json: version.json!,
        source: version.versionId,
        bytes: bytes,
        versions: versions,
      ),
    );
    if (toPeer) {
      _toPeerBytes += bytes;
    } else {
      _toHereBytes += bytes;
    }
  }

  /// Writes the queued copies to one side in one Bundle and records each
  /// one written. A copy the side refuses is a failure, tried again next
  /// run; a Bundle the side refuses whole is a failure of each copy in it.
  Future<void> _flush({required bool toPeer}) async {
    final list = toPeer ? _toPeer : _toHere;
    if (list.isEmpty) return;
    stillHeld?.call();
    final copies = List<_Copy>.of(list);
    list.clear();
    if (toPeer) {
      _toPeerBytes = 0;
    } else {
      _toHereBytes = 0;
    }
    final where = toPeer ? 'peer' : 'here';
    // A batch here goes through this server's storage floor
    // (syncLocalHandler) and is refused whole when it would cut into it;
    // the peer was not written for a copy, so nothing is left half done.
    final client = toPeer ? remote : local;
    if (copies.any((c) => c.versions != null)) {
      await _flushHistories(copies, client, where, toPeer: toPeer);
      return;
    }
    final entries = [
      for (final c in copies)
        {
          'resource': c.json,
          'request': {'method': 'PUT', 'url': c.key},
        },
    ];
    // As a transaction first: one commit for all of them, where a batch
    // commits each entry on its own (500 MIMIC-IV Observations measured
    // 2026-11-20 on a fhirant file store: 1.5-1.8 s as a transaction,
    // 8.3-9.0 s as a batch; tool/sync_cost_2026-11-20/
    // batch_vs_transaction.py). A transaction refused is sent again as a
    // batch, so one copy the side will not take holds back only itself.
    List<({int status, String? versionId, String detail})> answers;
    try {
      answers = await client.bundle('transaction', entries);
    } on SyncFailure {
      try {
        answers = await client.bundle('batch', entries);
      } on SyncFailure catch (e) {
        for (final c in copies) {
          report.failures.add('${c.key}: write $where: $e');
        }
        return;
      }
    }
    // The pairs in one commit, not one each.
    await db.transaction<void>(() async {
      for (var i = 0; i < copies.length; i++) {
        final c = copies[i];
        final a = answers[i];
        if (a.status < 200 || a.status >= 300) {
          report.failures
              .add('${c.key}: write $where answered ${a.status}: ${a.detail}');
          continue;
        }
        toPeer ? report.writtenToPeer++ : report.writtenHere++;
        await db.setSyncPair(
          peer,
          c.key,
          local: toPeer ? c.source : a.versionId,
          remote: toPeer ? a.versionId : c.source,
        );
      }
    });
  }

  /// Writes [copies] with their whole histories to [client] in one history
  /// Bundle, each resource's versions newest first, and records each one
  /// written. A history Bundle is applied whole, and has no batch form: a
  /// refused one is sent again a resource at a time, so one the side will
  /// not take holds back only itself.
  Future<void> _flushHistories(
    List<_Copy> copies,
    SyncClient client,
    String where, {
    required bool toPeer,
  }) async {
    final blocks = [
      for (final c in copies)
        SyncClient.historyEntries(
          c.key,
          c.versions ?? [SyncVersion(c.source, DateTime.now(), c.json)],
        ),
    ];
    List<({int status, String? versionId, String detail})>? answers;
    try {
      answers = await client.bundle('history', [for (final b in blocks) ...b]);
    } on SyncFailure {
      answers = null;
    }
    // The newest version of each copy: the first entry of its block.
    final written = <({_Copy copy, String? versionId})>[];
    if (answers != null) {
      var at = 0;
      for (var i = 0; i < copies.length; i++) {
        final a = answers[at];
        at += blocks[i].length;
        if (a.status < 200 || a.status >= 300) {
          report.failures.add(
            '${copies[i].key}: write $where answered ${a.status}: ${a.detail}',
          );
          continue;
        }
        written.add((copy: copies[i], versionId: a.versionId));
      }
    } else {
      for (final c in copies) {
        final r = await client.replay(
          c.key,
          c.versions ?? [SyncVersion(c.source, DateTime.now(), c.json)],
        );
        if (r.status != 200) {
          report.failures.add(
            '${c.key}: write $where answered ${r.status}: ${_start(r.body)}',
          );
          continue;
        }
        written.add((copy: c, versionId: r.versionId));
      }
    }
    await db.transaction<void>(() async {
      for (final w in written) {
        toPeer ? report.writtenToPeer++ : report.writtenHere++;
        await db.setSyncPair(
          peer,
          w.copy.key,
          local: toPeer ? w.copy.source : w.versionId,
          remote: toPeer ? w.versionId : w.copy.source,
        );
      }
    });
  }

  /// Whether a side has nothing after [pairVersion], the version the last
  /// sync left it at: the newest version its scan showed is that one, or
  /// the scan showed none. A side read whole that shows none does not have
  /// the resource at all; when the other side has it, it was a copy and
  /// never reaches here, and when neither has it there is nothing to write.
  static bool _unchangedSince(_Seen? seen, String? pairVersion) =>
      seen == null || (seen.versionId != null && seen.versionId == pairVersion);

  /// Whether [pair] shows neither side changed the resource since the last
  /// sync, so nothing more is read.
  static bool _settled(
    ({String? local, String? remote})? pair,
    _Seen? seenHere,
    _Seen? seenThere,
  ) =>
      pair != null &&
      _unchangedSince(seenHere, pair.local) &&
      _unchangedSince(seenThere, pair.remote);

  Future<void> _syncOne(
    String key,
    ({String? local, String? remote})? pair, {
    required _Seen? seenHere,
    required _Seen? seenThere,
    List<SyncVersion>? mine,
    List<SyncVersion>? theirs,
  }) async {
    if (_settled(pair, seenHere, seenThere)) {
      report.unchanged++;
      return;
    }
    mine ??= await local.history(key);
    theirs ??= await remote.history(key);
    // Never synced, and only one side has ever had it: a copy, written
    // with the others in one Bundle ([_queue]), as a first sync writes
    // its copies. The merge of one side with nothing is that side.
    if (pair == null &&
        (mine.isEmpty != theirs.isEmpty) &&
        !(mine.isEmpty ? theirs : mine).last.deleted) {
      final toPeer = theirs.isEmpty;
      final versions = toPeer ? mine : theirs;
      await _queue(
        key,
        versions.last,
        toPeer: toPeer,
        versions: toPeer && peerIsUpstream
            ? _ownVersions(versions, firstCopy: true)
            : null,
      );
      return;
    }
    if (pair != null &&
        mine.isNotEmpty &&
        theirs.isNotEmpty &&
        mine.last.versionId == pair.local &&
        theirs.last.versionId == pair.remote) {
      report.unchanged++;
      return;
    }
    final here = _split(mine, pair?.local);
    final there = _split(theirs, pair?.remote);
    final merged = mergeResource(local: here, remote: there);
    var json = merged.json;
    // One side still holds the specification's copy and the other changed
    // it: the change is kept, whatever the times, and that is no clash.
    // The copy's time is when that server loaded the specification, so a
    // server set up after an administrator's edit would otherwise write the
    // copy over it.
    final specMine = mine.isNotEmpty && isSpecVersion(mine.last.json);
    final specTheirs = theirs.isNotEmpty && isSpecVersion(theirs.last.json);
    if (mine.isNotEmpty && theirs.isNotEmpty && specMine != specTheirs) {
      json = specMine ? theirs.last.json : mine.last.json;
    } else {
      for (final c in merged.conflicts) {
        report.conflicts.add(
          '$key ${c.field}: ${c.winner.name} kept '
          '(here ${c.localAt.toIso8601String()}, '
          'peer ${c.remoteAt.toIso8601String()})',
        );
      }
    }

    // The floor is checked before anything is written, so a refusal here
    // leaves both sides as they were.
    if (json != null &&
        floor != null &&
        !(here.present && sameContent(json, here.current!.json))) {
      final refused = await floor!.refusal(
        StorageNeed.record,
        utf8.encode(jsonEncode(json)).length,
      );
      if (refused != null) throw SyncFailure('not written here: $refused');
    }

    // The peer first.
    stillHeld?.call();
    final peerNow = await _apply(
      remote,
      key,
      there,
      json,
      toPeer: true,
      carry: peerIsUpstream ? _ownVersions(here.since) : const [],
    );
    if (peerNow == null) return;
    final hereNow = await _apply(local, key, here, json, toPeer: false);
    await db.setSyncPair(
      peer,
      key,
      // Not written here (412): this side's base stays the version the
      // merge was made from, and the peer holds the merge.
      local: hereNow == null ? here.current?.versionId : hereNow.versionId,
      remote: peerNow.versionId,
    );
  }

  /// What of [carry], then [json], [side] lacks, oldest first; empty when
  /// it lacks nothing or [carry] is empty.
  ///
  /// A version is left out when [side] held the same content at the last
  /// sync or saved it since: the value is in its history already. So when
  /// both sides deleted a resource, the delete is not sent again (deleting
  /// what is gone is refused, 404, and failed the sync every run).
  static List<SyncVersion> _toSend(
    List<SyncVersion> carry,
    SyncSide side,
    Map<String, dynamic>? json,
  ) {
    if (carry.isEmpty) return const [];
    final held = [if (side.base != null) side.base!, ...side.since];
    final lacking = [
      for (final v in carry)
        if (!held.any((t) => sameContent(t.json, v.json))) v,
    ];
    if (lacking.isEmpty) return const [];
    return [
      ...lacking,
      if (!sameContent(json, lacking.last.json))
        SyncVersion('merged', DateTime.now(), json),
    ];
  }

  /// Writes [json] (null: delete) to [side] through [client] when it holds
  /// something else. Returns the version the side is at afterwards
  /// (wrapped, so a side that never had the resource reads as a null
  /// version), or null when the side changed meanwhile (412) or refused.
  ///
  /// [carry] (to an upstream peer: the other side's versions since the
  /// last sync, oldest first) goes first, then [json] unless the last of
  /// them already is it, all in one history Bundle ([_toSend]); sent even
  /// when the side already holds [json], since what it lacks is the
  /// versions. When the side holds them all already, by content, this is
  /// the plain write below: so a run whose versions reached the peer but
  /// whose write here failed, or whose answer was lost, sends nothing
  /// twice.
  Future<({String? versionId})?> _apply(
    SyncClient client,
    String key,
    SyncSide side,
    Map<String, dynamic>? json, {
    required bool toPeer,
    List<SyncVersion> carry = const [],
  }) async {
    final current = side.current;
    final where = toPeer ? 'peer' : 'here';
    final versions = _toSend(carry, side, json);
    if (versions.isNotEmpty) {
      final reply = await client.replay(
        key,
        versions,
        ifMatch: side.present ? current!.versionId : null,
      );
      if (reply.status == 412) {
        report.retryLater.add('$key (changed $where during the sync)');
        return null;
      }
      if (reply.status >= 300) {
        throw SyncFailure('write $where answered ${reply.status}: '
            '${_start(reply.body)}');
      }
      if (json == null) {
        toPeer ? report.deletedOnPeer++ : report.deletedHere++;
        final after = await client.history(key);
        return (versionId: after.isEmpty ? null : after.last.versionId);
      }
      toPeer ? report.writtenToPeer++ : report.writtenHere++;
      return (versionId: reply.versionId);
    }
    if (json == null) {
      if (!side.present) return (versionId: current?.versionId);
      final reply = await client.delete(key, ifMatch: current!.versionId);
      if (reply.status == 412) {
        report.retryLater.add('$key (changed $where during the sync)');
        return null;
      }
      if (reply.status >= 300) {
        throw SyncFailure('delete $where answered ${reply.status}: '
            '${_start(reply.body)}');
      }
      toPeer ? report.deletedOnPeer++ : report.deletedHere++;
      final after = await client.history(key);
      return (versionId: after.isEmpty ? null : after.last.versionId);
    }
    if (side.present && sameContent(json, current!.json)) {
      return (versionId: current.versionId);
    }
    final written = await client.put(
      key,
      json,
      ifMatch: side.present ? current!.versionId : null,
    );
    if (written.status == 412) {
      report.retryLater.add('$key (changed $where during the sync)');
      return null;
    }
    if (written.status >= 300) {
      throw SyncFailure('write $where answered ${written.status}: '
          '${_start(written.body)}');
    }
    toPeer ? report.writtenToPeer++ : report.writtenHere++;
    return (versionId: written.versionId);
  }

  /// [versions] split at [baseVersion]: the base, and what came after it.
  /// A base not in the history (a pair from a restored store) is no base.
  static SyncSide _split(List<SyncVersion> versions, String? baseVersion) {
    if (baseVersion == null) return SyncSide(since: versions);
    final at = versions.indexWhere((v) => v.versionId == baseVersion);
    if (at < 0) return SyncSide(since: versions);
    return SyncSide(base: versions[at], since: versions.sublist(at + 1));
  }

  static String _start(String body) =>
      body.length > 300 ? '${body.substring(0, 300)}…' : body;
}
