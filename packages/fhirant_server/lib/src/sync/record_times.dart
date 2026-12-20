/// When each field of a record got its value: what the level above reads
/// to settle a clash (Grey 2026-12-15: the cloud server is the top of the
/// sync chain, the ground server the parent of the phones, and the level
/// above decides; newest save wins).
///
/// A server works the times out from its own history (Grey 2026-12-19):
/// each version's fields that differ from the version before it got their
/// value when that version was first saved, which its local-save
/// extensions record (fhirant_db local_save.dart), or else when this store
/// saved it. Nothing is kept per field. A phone sends its versions as they
/// are; the level above compares them (upper_side.dart `upChain`).
///
/// Until servers copy each other's whole history (fhirant PR 2b), a ground
/// server keeps, in its `sync_times` table, the times the cloud server
/// sends down with a record: the cloud sends only its newest version, so
/// comparing would date every change since to the newest save.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:fhirant_db/fhirant_db.dart'
    show isLocalSaveExtension, isSentCopyMeta, localSaveOf;
import 'package:fhirant_server/src/sync/sync_version.dart';

/// The parts of `meta` each server writes for itself. R4B http.html
/// §3.1.0.4 update (hl7.org/fhir/R4B/http.html, read 2026-12-06): "If the
/// request body includes a meta, the server SHALL ignore the provided
/// versionId and lastUpdated values."
const serverMetaFields = {'versionId', 'lastUpdated'};

/// The elements a sync decides one by one: every top-level element of the
/// resource except `resourceType`, `id` and `meta`, and every part of
/// `meta` but [serverMetaFields], named `meta.source` and so on. A list or
/// a nested element is one field: `Patient.name` is decided whole.
Map<String, Object?> syncFields(Map<String, dynamic> json) {
  final fields = <String, Object?>{};
  for (final entry in json.entries) {
    if (entry.key == 'resourceType' ||
        entry.key == 'id' ||
        entry.key == 'meta') {
      continue;
    }
    fields[entry.key] = entry.value;
  }
  final meta = json['meta'];
  if (meta is Map) {
    for (final part in meta.keys) {
      if (part is! String || serverMetaFields.contains(part)) continue;
      // The local-save extensions are each server's own record of where a
      // version was first saved (fhirant_db local_save.dart), never
      // content.
      if (part == 'extension' && meta[part] is List) {
        final own = [
          for (final e in meta[part] as List)
            if (!isLocalSaveExtension(e)) e,
        ];
        if (own.isNotEmpty) fields['meta.extension'] = own;
        continue;
      }
      fields['meta.$part'] = meta[part];
    }
  }
  return fields;
}

/// [shape]'s type and id with [fields] ([syncFields] names) as its content.
Map<String, dynamic> assemble(
  Map<String, dynamic> shape,
  Map<String, Object?> fields,
) {
  final out = <String, dynamic>{
    'resourceType': shape['resourceType'],
    if (shape['id'] != null) 'id': shape['id'],
  };
  final meta = <String, dynamic>{};
  for (final entry in fields.entries) {
    if (entry.value == null) continue;
    if (entry.key.startsWith('meta.')) {
      meta[entry.key.substring('meta.'.length)] = entry.value;
    }
  }
  if (meta.isNotEmpty) out['meta'] = meta;
  for (final entry in fields.entries) {
    if (entry.value == null || entry.key.startsWith('meta.')) continue;
    out[entry.key] = entry.value;
  }
  return out;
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

/// A digest of a version's content ([syncFields], every object's keys in
/// order), or of a delete: what ties a `sync_times` row to the version it
/// describes.
String contentHash(Map<String, dynamic>? json) => json == null
    ? 'deleted'
    : sha256
        .convert(utf8.encode(jsonEncode(_ordered(syncFields(json)))))
        .toString();

Object? _ordered(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final k in keys) k: _ordered(value[k])};
  }
  if (value is List) return value.map(_ordered).toList();
  return value;
}

/// When each field of one version of a record got its value, in
/// milliseconds since 1970 ([fields], a field removed included: its
/// removal has a time too), and, for a delete, when it was deleted
/// ([deletedAt]). A time of 0 is a save whose time is not trusted
/// ([distrusted]): it wins no clash.
class RecordTimes {
  /// Creates the times.
  const RecordTimes(this.fields, {this.deletedAt});

  /// Reads [toJson]'s form; null when [json] is not that.
  static RecordTimes? tryParse(String json) {
    try {
      final map = jsonDecode(json);
      if (map is! Map) return null;
      final f = map['f'];
      final d = map['d'];
      if (f is! Map || (d != null && d is! int)) return null;
      final fields = <String, int>{};
      for (final e in f.entries) {
        if (e.key is! String || e.value is! int) return null;
        fields[e.key as String] = e.value as int;
      }
      return RecordTimes(fields, deletedAt: d as int?);
    } on FormatException {
      return null;
    }
  }

  /// No field has a time: a record no one saved.
  static const none = RecordTimes({});

  /// By field name ([syncFields]).
  final Map<String, int> fields;

  /// When the version deleted the record, or null when it is not a delete.
  final int? deletedAt;

  /// The latest change: the delete's time, or the latest field's; -1 when
  /// there is none.
  int get latest {
    var at = deletedAt ?? -1;
    for (final t in fields.values) {
      if (t > at) at = t;
    }
    return at;
  }

  /// The form `sync_times` and the operations carry.
  String toJson() => jsonEncode({
        'f': {
          for (final k in fields.keys.toList()..sort()) k: fields[k],
        },
        if (deletedAt != null) 'd': deletedAt,
      });

  @override
  String toString() => toJson();
}

/// How far ahead of the deciding server's clock a save time may be.
/// Actual Budget's limit (`maxDrift`, 5 minutes, packages/crdt
/// timestamp.ts).
///
/// A time further ahead is not refused: the value is kept with a time of 0
/// ([distrusted]), so it reaches every store but wins no clash. Refusing
/// would leave the record on the one phone with the wrong clock.
/// OpenEvidence 2026-12-07 (Scarab SYNC-PLAN.md, its ruling): accept the
/// data with a mark of its time's quality and deny that device clash wins;
/// Clarke et al. 2015 (PMID 25095271) carry a timestamp's quality with the
/// data. Grey agreed 2026-12-07, and kept the rule 2026-12-15.
const maxClockDrift = Duration(minutes: 5);

/// [at] (milliseconds since 1970) as the deciding server takes it at [now]:
/// itself, or 0 when it is more than [maxClockDrift] ahead.
int distrusted(int at, DateTime now) =>
    at > now.millisecondsSinceEpoch + maxClockDrift.inMilliseconds ? 0 : at;

/// The times of each of [versions] (one record's history, oldest first),
/// in the same order: a version's row in [rows] (`sync_times`, by version
/// id) when its digest matches the version's content, otherwise the times
/// of the version before it, with each field it changed, and its delete,
/// at its save time ([savedAtOf]).
///
/// A version kept as the level below sent it (fhirant_db
/// `localSentCopyUrl`) has its own times, but is never "the version
/// before": the record as it stood went on from the version before the
/// copy, and the record kept after the copy changed only what it changed
/// over that one. [tombstones] holds each delete's tombstone meta, by
/// version id (`tombstoneMetas`).
List<RecordTimes> timesThrough(
  List<SyncVersion> versions,
  Map<String, ({String hash, String times})> rows, {
  Map<String, Map<String, dynamic>?> tombstones = const {},
}) {
  final out = <RecordTimes>[];
  RecordTimes? before;
  Map<String, dynamic>? beforeJson;
  for (final v in versions) {
    final row = rows[v.versionId];
    RecordTimes? times;
    if (row != null && row.hash == contentHash(v.json)) {
      times = RecordTimes.tryParse(row.times);
    }
    final meta = v.json == null ? tombstones[v.versionId] : v.json!['meta'];
    times ??= _changedAt(before, beforeJson, v, savedAtOf(v, meta));
    out.add(times);
    if (isSentCopyMeta(meta)) continue;
    before = times;
    beforeJson = v.json;
  }
  return out;
}

/// When [v] was first saved, in milliseconds since 1970: its local-save
/// time ([meta], the version's or its tombstone's, fhirant_db
/// local_save.dart), else when this server saved it. A local-save time
/// more than [maxClockDrift] past this server's own save of it is kept as
/// 0 ([distrusted]): the clock that wrote it was ahead.
int savedAtOf(SyncVersion v, Object? meta) {
  final here = v.lastUpdated.millisecondsSinceEpoch;
  final stamp = meta is Map ? localSaveOf({'meta': meta}) : null;
  final at = stamp == null
      ? null
      : DateTime.tryParse(stamp.savedAt)?.millisecondsSinceEpoch;
  if (at == null) return here;
  return distrusted(at, v.lastUpdated);
}

RecordTimes _changedAt(
  RecordTimes? before,
  Map<String, dynamic>? beforeJson,
  SyncVersion v,
  int at,
) {
  final kept = Map<String, int>.of(before?.fields ?? const {});
  if (v.json == null) return RecordTimes(kept, deletedAt: at);
  final now = syncFields(v.json!);
  if (beforeJson == null) {
    // New, or back after a delete: every field is this save's.
    return RecordTimes({...kept, for (final k in now.keys) k: at});
  }
  final was = syncFields(beforeJson);
  for (final name in {...was.keys, ...now.keys}) {
    if (!sameJson(was[name], now[name])) kept[name] = at;
  }
  return RecordTimes(kept);
}

/// The fields [after] gave a new time over [before]: what a version
/// changed, as the level above is told it.
Map<String, int> changedTimes(RecordTimes? before, RecordTimes after) => {
      for (final e in after.fields.entries)
        if (before == null || before.fields[e.key] != e.value) e.key: e.value,
    };
