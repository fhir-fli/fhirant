import 'package:fhirant_db/fhirant_db.dart'
    show FieldStamp, readStamps, syncFields, withStamps;

/// One version of a resource on one side of a sync: its version id, when
/// that side saved it (that side's own clock: the history entry's
/// `lastModified`), and its JSON, or null for a delete.
class SyncVersion {
  /// Creates a version.
  const SyncVersion(this.versionId, this.lastUpdated, this.json);

  /// The version id, as that side's history names it.
  final String versionId;

  /// When that side saved this version.
  final DateTime lastUpdated;

  /// The resource at this version, or null when this version is a delete.
  final Map<String, dynamic>? json;

  /// Whether this version is a delete.
  bool get deleted => json == null;
}

/// What one side holds of a resource, for a merge: the version the last
/// sync left it at ([base], null when the two sides were never synced or
/// that version is not in the history read), and every version after it,
/// oldest first ([since]). With no base, [since] is the side's whole
/// history of the resource; empty with no base, the side never had it.
class SyncSide {
  /// Creates a side.
  const SyncSide({required this.since, this.base});

  /// The version the last sync left this side at.
  final SyncVersion? base;

  /// The versions after [base], oldest first.
  final List<SyncVersion> since;

  /// The side's current version, or null when it never had the resource.
  SyncVersion? get current => since.isNotEmpty ? since.last : base;

  /// Whether the side has the resource now (it exists and is not deleted).
  bool get present => !(current?.deleted ?? true);

  /// Whether anything was saved on this side after the base.
  bool get changed => since.isNotEmpty;
}

/// Whether two JSON values are the same, by content.
bool sameJson(Object? a, Object? b) {
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final key in a.keys) {
      if (!b.containsKey(key) || !sameJson(a[key], b[key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!sameJson(a[i], b[i])) return false;
    }
    return true;
  }
  return a == b;
}

/// Whether two resources carry the same content, field by field
/// ([syncFields]); null is a deleted or absent resource.
bool sameContent(Map<String, dynamic>? a, Map<String, dynamic>? b) {
  if (a == null || b == null) return a == b;
  final fa = syncFields(a);
  final fb = syncFields(b);
  if (fa.length != fb.length) return false;
  for (final key in fa.keys) {
    if (!fb.containsKey(key) || !sameJson(fa[key], fb[key])) return false;
  }
  return true;
}

/// When [side] gave [field] the value it holds now, or null when the field
/// is as it was at the base (or the side has nothing after the base).
///
/// The field's stamp, when the side's current version carries one for the
/// value it holds (field_stamps.dart in fhirant_db): the time of the save
/// that gave it that value, on whichever store that was, which a relay
/// through another server does not change.
///
/// With no such stamp (a value saved before stamps), the time of the
/// oldest version, among those after the base, from which the field has
/// held its current value without a break, on this side's own clock, as a
/// stamp of no store ([_unstamped]). A version that deleted the resource
/// holds no value for any field.
FieldStamp? fieldChangedAt(SyncSide side, String field) {
  final current = side.current;
  if (current == null || side.since.isEmpty) return null;
  Object? valueAt(SyncVersion v) =>
      v.json == null ? null : syncFields(v.json!)[field];
  final now = valueAt(current);
  final base = side.base;
  if (base != null && sameJson(valueAt(base), now)) return null;
  final stamp = readStamps(current.json)[field];
  if (current.json != null && stamp != null && stamp.stamps(now)) {
    return stamp;
  }
  var start = side.since.length - 1;
  while (start > 0 && sameJson(valueAt(side.since[start - 1]), now)) {
    start--;
  }
  return _unstamped(side.since[start].lastUpdated);
}

/// A version's own time as a stamp of no store: it orders by time with the
/// stamps, and before any stamp of the same millisecond.
FieldStamp _unstamped(DateTime at) =>
    FieldStamp(at.millisecondsSinceEpoch, 0, '', '');

/// The latest time [side] changed anything after the base: the delete's
/// time when its current version is a delete, otherwise the latest
/// [fieldChangedAt] of any field; null when nothing differs from the base.
FieldStamp? latestChange(SyncSide side) {
  final current = side.current;
  if (current == null || !side.changed) return null;
  if (current.deleted) return _unstamped(current.lastUpdated);
  final names = <String>{
    ...syncFields(current.json!).keys,
    if (side.base?.json != null) ...syncFields(side.base!.json!).keys,
  };
  FieldStamp? latest;
  for (final name in names) {
    final at = fieldChangedAt(side, name);
    if (at != null && (latest == null || at.compareTo(latest) > 0)) {
      latest = at;
    }
  }
  if (latest == null && side.base != null && side.base!.deleted) {
    // Brought back after a delete with the same content: the first save
    // after the delete is the change.
    return _unstamped(side.since.first.lastUpdated);
  }
  return latest;
}

/// Which side a value came from.
enum SyncSource {
  /// The server running the sync.
  local,

  /// The peer server.
  remote,
}

/// One field both sides changed to different values: the one saved later
/// is kept (Grey, 2026-11-19: the newest save decides; a person does not
/// settle it), by the field stamps' hybrid clock order.
class FieldConflict {
  /// Creates a record of one decided conflict.
  const FieldConflict(this.field, this.localAt, this.remoteAt, this.winner);

  /// The field, as [syncFields] names it.
  final String field;

  /// When the local side changed it.
  final DateTime localAt;

  /// When the peer changed it.
  final DateTime remoteAt;

  /// The side whose value was kept.
  final SyncSource winner;
}

/// The result of merging one resource.
class SyncMerge {
  /// Creates a result.
  const SyncMerge(this.json, {this.conflicts = const []});

  /// The resource both sides should hold, or null when both should hold it
  /// deleted (or, when neither ever had it, nothing).
  final Map<String, dynamic>? json;

  /// The fields both sides changed, and which change was kept.
  final List<FieldConflict> conflicts;
}

/// The resource types a sync merges field by field: records whose fields
/// stand alone (who a person is, where a place is). Every other type is
/// decided whole: when both sides changed it, the side saved later keeps
/// its whole record. Grey 2026-12-07, on OpenEvidence's ruling (Scarab
/// SYNC-PLAN.md): field-by-field later-save-wins is acceptable for
/// single-valued demographic and administrative fields, and unsafe for
/// fields that only make sense together (a drug and its dose); FHIR's own
/// update replaces the whole resource (R4B http.html, "Managing Resource
/// Contention", read 2026-12-07), as the Android FHIR SDK's resolvers keep
/// one whole copy, local or remote.
const fieldByFieldTypes = {
  'Patient',
  'Practitioner',
  'Organization',
  'Location',
};

/// Merges what [local] and [remote] hold of one resource.
///
/// A type not in [fieldByFieldTypes] is decided whole ([_wholeRecord]).
///
/// Per field ([syncFields]): a field one side changed after the base takes
/// that side's value; a field both changed to different values takes the
/// value saved later ([fieldChangedAt], the field stamps); an exact tie
/// takes the remote value. The merge carries each field's stamp with the
/// value it keeps, so the stores it is written to keep the stamp too. A
/// field neither changed but whose values differ takes the remote value:
/// that happens
/// when an earlier sync wrote its merge to the peer and could not write it
/// here (the local copy changed in between), so the peer holds the merge;
/// the sync writes the peer first for that reason.
///
/// A delete is decided for the whole resource: when one side deleted it
/// and the other changed it after the base, the later of the delete and the
/// latest change wins; a delete with no change on the other side stands.
SyncMerge mergeResource({
  required SyncSide local,
  required SyncSide remote,
}) {
  if (!local.present && !remote.present) return const SyncMerge(null);
  if (!remote.present) return _oneSidePresent(local, remote);
  if (!local.present) return _oneSidePresent(remote, local);

  final l = local.current!.json!;
  final r = remote.current!.json!;
  if (!fieldByFieldTypes.contains(l['resourceType']) && !sameContent(l, r)) {
    return _wholeRecord(local, remote);
  }
  final lFields = syncFields(l);
  final rFields = syncFields(r);
  final lStamps = readStamps(l);
  final rStamps = readStamps(r);
  final merged = <String, Object?>{};
  final stamps = <String, FieldStamp>{};
  final conflicts = <FieldConflict>[];
  final names = {
    ...lFields.keys,
    ...rFields.keys,
    ...lStamps.keys,
    ...rStamps.keys,
  };
  for (final name in names) {
    final lv = lFields[name];
    final rv = rFields[name];
    // A side's stamp of the value it holds, or null.
    final ls = lStamps[name]?.stamps(lv) ?? false ? lStamps[name] : null;
    final rs = rStamps[name]?.stamps(rv) ?? false ? rStamps[name] : null;
    if (sameJson(lv, rv)) {
      if (lv != null) merged[name] = lv;
      final later = ls == null
          ? rs
          : rs == null
              ? ls
              : (ls.compareTo(rs) > 0 ? ls : rs);
      if (later != null) stamps[name] = later;
      continue;
    }
    final lAt = fieldChangedAt(local, name);
    final rAt = fieldChangedAt(remote, name);
    final Object? value;
    final bool localWins;
    if (lAt != null && rAt == null) {
      localWins = true;
    } else if (lAt == null) {
      localWins = false;
    } else {
      localWins = lAt.compareTo(rAt!) > 0;
      conflicts.add(
        FieldConflict(
          name,
          lAt.time,
          rAt.time,
          localWins ? SyncSource.local : SyncSource.remote,
        ),
      );
    }
    value = localWins ? lv : rv;
    final stamp = localWins ? ls : rs;
    if (value != null) merged[name] = value;
    if (stamp != null) stamps[name] = stamp;
  }
  return SyncMerge(
    withStamps(_assemble(l, merged), stamps),
    conflicts: conflicts,
  );
}

/// Both sides hold the resource with different content, and its type is
/// decided whole: a side that changed it after the base, when the other
/// did not, keeps its record; when both did, the side whose latest change
/// ([latestChange], the field stamps) is later keeps its whole record, and
/// each field that differs is reported as a conflict that side won. When
/// neither changed it, the remote record is kept, as a field neither
/// changed takes the remote value in [mergeResource].
SyncMerge _wholeRecord(SyncSide local, SyncSide remote) {
  final l = local.current!.json!;
  final r = remote.current!.json!;
  final lAt = latestChange(local);
  final rAt = latestChange(remote);
  if (lAt != null && rAt == null) return SyncMerge(l);
  if (lAt == null) return SyncMerge(r);
  final localWins = lAt.compareTo(rAt!) > 0;
  final lFields = syncFields(l);
  final rFields = syncFields(r);
  final differing = {...lFields.keys, ...rFields.keys}
      .where((name) => !sameJson(lFields[name], rFields[name]))
      .toList()
    ..sort();
  return SyncMerge(
    localWins ? l : r,
    conflicts: [
      for (final name in differing)
        FieldConflict(
          name,
          lAt.time,
          rAt.time,
          localWins ? SyncSource.local : SyncSource.remote,
        ),
    ],
  );
}

/// One side holds the resource, the other never had it or deleted it.
SyncMerge _oneSidePresent(SyncSide present, SyncSide absent) {
  final gone = absent.current;
  // The other side never had it: a copy.
  if (gone == null) return SyncMerge(present.current!.json);
  final changedAt = latestChange(present);
  // Deleted there, untouched here since the base: the delete stands.
  if (changedAt == null) return const SyncMerge(null);
  // Changed here, and the delete there is at or before the base: the
  // change is the newer.
  if (!absent.changed) return SyncMerge(present.current!.json);
  return changedAt.compareTo(_unstamped(gone.lastUpdated)) > 0
      ? SyncMerge(present.current!.json)
      : const SyncMerge(null);
}

Map<String, dynamic> _assemble(
  Map<String, dynamic> shape,
  Map<String, Object?> fields,
) {
  final out = <String, dynamic>{
    'resourceType': shape['resourceType'],
    if (shape['id'] != null) 'id': shape['id'],
  };
  final meta = <String, dynamic>{};
  for (final entry in fields.entries) {
    if (entry.key.startsWith('meta.')) {
      meta[entry.key.substring('meta.'.length)] = entry.value;
    }
  }
  if (meta.isNotEmpty) out['meta'] = meta;
  for (final entry in fields.entries) {
    if (!entry.key.startsWith('meta.')) out[entry.key] = entry.value;
  }
  return out;
}
