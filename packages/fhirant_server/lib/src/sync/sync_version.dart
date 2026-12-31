import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant_db/fhirant_db.dart';

/// One version of a resource as a server's history gives it: its version
/// id, when that server saved it (its own clock: the history entry's
/// `lastModified`), and its JSON, or null for a delete.
class SyncVersion {
  /// Creates a version.
  const SyncVersion(this.versionId, this.lastUpdated, this.json);

  /// The version id, as that server's history names it.
  final String versionId;

  /// When that server saved this version.
  final DateTime lastUpdated;

  /// The resource at this version, or null when this version is a delete.
  final Map<String, dynamic>? json;

  /// Whether this version is a delete.
  bool get deleted => json == null;
}

/// One version a transaction or history Bundle wrote: its key (`Type/id`),
/// its new version id (null when the reply named none), and the resource as
/// stored (null for a delete).
typedef WrittenVersion = ({
  String key,
  String? versionId,
  Map<String, dynamic>? json,
});

/// Work a sync runs inside the store's transaction of a transaction or
/// history Bundle it sends to this server in process, with what the Bundle
/// wrote, oldest first: it records what the sync keeps of each version
/// (the version ids written, the sync's pair) in the same commit, so a
/// version and that record are kept together or not at all. A throw rolls
/// the whole Bundle back. Put on the request's context under
/// [syncWrittenHookKey]; a request from the
/// network cannot carry it.
typedef SyncWrittenHook = Future<void> Function(List<WrittenVersion> written);

/// The request context key of a [SyncWrittenHook].
const syncWrittenHookKey = 'fhirant.sync.written';

/// The request context key of the meta a sync's DELETE entries leave in
/// their tombstones (`Map<int, Map<String, dynamic>>`, by entry index): the
/// local-save extensions (fhirant_db local_save.dart). Like
/// [syncWrittenHookKey], only a request made in process carries it.
const syncTombstoneMetaKey = 'fhirant.sync.tombstones';

/// The request context key of the DELETE entries (`Set<int>`, by entry
/// index) a sync between our servers writes over a record it read as
/// deleted: each is kept as a second tombstone
/// (`FhirAntDb.addTombstoneOverDelete`), and refused (412) when the record
/// was made again since the sync read it. Set by the cloud server writing
/// what a ground server it trusts sent, and by a ground server writing
/// what it took down. Only a request made in process carries it; a
/// phone's sync never sets it.
const syncTombstoneOverDeleteKey = 'fhirant.sync.tombstoneOverDelete';

/// The request context key of the entries (`Set<int>`, by entry index) a
/// sync writes for a record it read as not held, or as deleted: the
/// oldest of each such record's entries. An entry's `If-Match` names the
/// version the sync read (bundle_handler.dart `_historyAsTransaction`),
/// and a record not held has none to name; this is the same guard for
/// it. The entry is refused (412) when the record is held by the time it
/// is written, so the sync reads and settles again, and a record made
/// here in between is never replaced unseen (review 2026-12-30: a note
/// made there in between was written over, asked about as a new note).
/// Only a request made in process carries it.
const syncExpectAbsentKey = 'fhirant.sync.expectAbsent';

/// The request context key of the DELETE entries (`Set<int>`, by entry
/// index) with which a sync writes again a delete this server holds,
/// after a version sent to it that lost to that delete: the losing
/// version is kept as history, and the record ends deleted as it was. It
/// is this server's delete, made by whoever made it, not the caller's:
/// the entry is held to what the caller may write (`u`), not to what
/// they may delete. Held to `d`, a person who may change a record and
/// not delete it had their losing save refused at every sync, and their
/// phone never took the delete (review 2026-12-31: a clerk's and a
/// clinician's own staff record, deleted on the main server after they
/// saved it). Set only for a record the sync read as deleted, whose
/// oldest entry carries [syncExpectAbsentKey]. Only a request made in
/// process carries it.
const syncRestatedDeleteKey = 'fhirant.sync.restatedDelete';

/// When, and by whom, a version was first saved, and whether that time was
/// ahead of the storing server's clock (fhirant_db local_save.dart,
/// `localClockAheadUrl`).
typedef LocalStamp = ({String savedAt, String? savedBy, bool clockAhead});

/// Each delete's tombstone meta in this server's history of each of
/// [keys], by key and version id: what a delete was first saved as
/// (fhirant_db local_save.dart), which a history Bundle does not carry.
Future<Map<String, Map<String, Map<String, dynamic>?>>> tombstoneMetas(
  FhirAntDb db,
  Iterable<String> keys,
) async {
  final out = <String, Map<String, Map<String, dynamic>?>>{};
  for (final key in keys) {
    final slash = key.indexOf('/');
    if (slash < 1) continue;
    final type = R4ResourceType.fromString(key.substring(0, slash));
    if (type == null) continue;
    for (final e in await db.getHistory(type, key.substring(slash + 1))) {
      if (!e.deleted) continue;
      (out[key] ??= {})[e.versionId] = e.meta;
    }
  }
  return out;
}

/// For each delete in this server's history of [key], by version id, when
/// and by whom it was first deleted: its tombstone's local-save extensions
/// (fhirant_db local_save.dart), else its delete here (the tombstone's
/// lastUpdated, by its person here, [savers]: `FhirAntDb.versionSavers`).
/// Only a server reads this, to send its deletes on as they were made.
Future<Map<String, LocalStamp>> deletersOf(
  FhirAntDb db,
  String key,
  Map<String, String>? savers,
) async {
  final slash = key.indexOf('/');
  final type = R4ResourceType.fromString(key.substring(0, slash));
  if (type == null) return const {};
  final out = <String, LocalStamp>{};
  for (final e in await db.getHistory(type, key.substring(slash + 1))) {
    if (!e.deleted) continue;
    out[e.versionId] = localSaveOf({'meta': e.meta}) ??
        (
          savedAt: e.lastUpdated.toUtc().toIso8601String(),
          savedBy: (savers ?? const {})[e.versionId],
          clockAhead: false,
        );
  }
  return out;
}

/// Whether version id [a] is later than [b] on the same server: fhirant
/// numbers each record's versions 1, 2, 3 (fhir_db). Ids that are not
/// numbers are compared as text, and an equal id is not later.
bool versionAfter(String a, String b) {
  final x = int.tryParse(a);
  final y = int.tryParse(b);
  if (x != null && y != null) return x > y;
  return a != b && a.compareTo(b) > 0;
}

/// Of [keys], the records the store holds now (not deleted), whoever may
/// read them, each with the version held. A sync reads what is held as
/// its caller, and a record the caller may not read reads as not held.
Future<Map<String, String>> storeHolds(
  FhirAntDb db,
  Iterable<String> keys,
) async {
  final held = <String, String>{};
  for (final key in keys) {
    final slash = key.indexOf('/');
    if (slash < 1) continue;
    final type = R4ResourceType.fromString(key.substring(0, slash));
    if (type == null) continue;
    final version = (await db.getResource(type, key.substring(slash + 1)))
        ?.meta
        ?.versionId
        ?.valueString;
    if (version != null) held[key] = version;
  }
  return held;
}
