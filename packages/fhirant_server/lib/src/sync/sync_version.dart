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
/// wrote, oldest first: it records each version's field times
/// (record_times.dart) in the same commit, so a version and its times are
/// kept together or not at all. A throw rolls the whole Bundle back. Put on
/// the request's context under [syncWrittenHookKey]; a request from the
/// network cannot carry it.
typedef SyncWrittenHook = Future<void> Function(List<WrittenVersion> written);

/// The request context key of a [SyncWrittenHook].
const syncWrittenHookKey = 'fhirant.sync.written';

/// The request context key of the meta a sync's DELETE entries leave in
/// their tombstones (`Map<int, Map<String, dynamic>>`, by entry index): the
/// local-save extensions (fhirant_db local_save.dart). Like
/// [syncWrittenHookKey], only a request made in process carries it.
const syncTombstoneMetaKey = 'fhirant.sync.tombstones';

/// For each delete in this server's history of [key], by version id, who
/// deleted it where it was first deleted: its tombstone's local-save
/// extensions (fhirant_db local_save.dart), else the person who deleted it
/// here ([savers], `FhirAntDb.versionSavers`). Only a server reads this, to
/// send its deletes on with their deleter.
Future<Map<String, String?>> deletersOf(
  FhirAntDb db,
  String key,
  Map<String, String>? savers,
) async {
  final slash = key.indexOf('/');
  final type = R4ResourceType.fromString(key.substring(0, slash));
  if (type == null) return const {};
  final out = <String, String?>{};
  for (final e in await db.getHistory(type, key.substring(slash + 1))) {
    if (!e.deleted) continue;
    final own = localSaveOf({'meta': e.meta});
    out[e.versionId] =
        own == null ? (savers ?? const {})[e.versionId] : own.savedBy;
  }
  return out;
}
