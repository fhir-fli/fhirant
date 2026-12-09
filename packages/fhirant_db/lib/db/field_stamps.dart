import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:hlc_dart/hlc_dart.dart';

/// When each field of a record was last given its value, and by which
/// store: the stamps a sync compares to keep the later save of a field.
///
/// A server stamps its own `meta.lastUpdated` on every save (R4B http.html
/// §3.1.0.4, hl7.org/fhir/R4B/http.html, read 2026-12-06), so a change relayed
/// through the main server took the main server's time, and whichever phone
/// synced first won a clash, not the later save (measured 2026-12-06: phone A
/// saved at .471, phone B at .484, the main server stamped A's value .577, B's
/// lost). The stamp of each field travels with the record instead, as
/// last-writer-wins stores do (Actual Budget: a hybrid clock stamp per row and
/// column, which the server passes on unchanged), and a store never restamps a
/// value it received.
///
/// The clock is a hybrid logical clock (Kulkarni et al., "Logical Physical
/// Clocks and Consistent Snapshots in Globally Distributed Databases", 2014,
/// cse.buffalo.edu/tech-reports/2014-04.pdf, Algorithm 2): the device's
/// time, a counter and the store's id, so a save made after a received
/// change orders after it even when this device's clock is behind.
///
/// Carried in `meta.extension` under [fieldStampsUrl], one sub-extension
/// per field, its `url` the field's name as [syncFields] gives it and its
/// `valueString` the stamp ([FieldStamp.toString]). A field removed keeps a
/// stamp, of the value null, so its removal travels too.
const fieldStampsUrl =
    'http://fhirant.fhir-fli.dev/StructureDefinition/field-stamps';

/// The parts of `meta` each server writes for itself. R4B http.html
/// §3.1.0.4 update (hl7.org/fhir/R4B/http.html, read 2026-12-06): "If the
/// request body includes a meta, the server SHALL ignore the provided
/// versionId and lastUpdated values."
const serverMetaFields = {'versionId', 'lastUpdated'};

/// How far ahead of this device's clock a received stamp may be. Actual
/// Budget's limit (`maxDrift`, 5 minutes, packages/crdt timestamp.ts).
///
/// A stamp further ahead is not refused: the value is kept, with a stamp
/// whose time is not trusted ([FieldStamp.timeDistrusted]), so it reaches
/// every store but wins no clash, and this store's clock does not jump to
/// it. Refusing would leave the record on the one phone with the wrong
/// clock. OpenEvidence 2026-12-07 (Scarab SYNC-PLAN.md, its ruling):
/// accept the data with a mark of its time's quality and deny that device
/// clash wins; Clarke et al. 2015 (PMID 25095271) carry a timestamp's
/// quality with the data so a receiver can "understand the quality of the
/// timestamp". Grey agreed 2026-12-07.
const maxClockDrift = Duration(minutes: 5);

/// The elements a sync decides one by one: every top-level element of the
/// resource except `resourceType`, `id` and `meta`, and every part of
/// `meta` but [serverMetaFields], named `meta.source` and so on, with the
/// stamps themselves left out of `meta.extension`. A list or a nested
/// element is one field: `Patient.name` is decided whole.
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
      final value = meta[part];
      if (part == 'extension' && value is List) {
        final rest = value.where((e) => !_isStamps(e)).toList();
        if (rest.isNotEmpty) fields['meta.extension'] = rest;
        continue;
      }
      fields['meta.$part'] = value;
    }
  }
  return fields;
}

bool _isStamps(Object? extension) =>
    extension is Map && extension['url'] == fieldStampsUrl;

/// One field's stamp: the hybrid clock's time [l] (milliseconds since
/// 1970) and counter [c], the store that made it ([node]), and a digest of
/// the value it stamps ([hash], [valueHash]). The digest ties the stamp to
/// its value: a record saved from an older copy carries a stamp whose
/// digest no longer matches, and the stamp is not believed.
class FieldStamp implements Comparable<FieldStamp> {
  /// Creates a stamp.
  const FieldStamp(this.l, this.c, this.node, this.hash);

  /// The clock's time, milliseconds since 1970.
  final int l;

  /// The clock's counter.
  final int c;

  /// The id of the store whose clock made the stamp.
  final String node;

  /// The digest of the value stamped.
  final String hash;

  /// Reads a stamp written by [toString], or null when [text] is not one.
  static FieldStamp? tryParse(String text) {
    final parts = text.split('.');
    if (parts.length != 4) return null;
    final l = int.tryParse(parts[0]);
    final c = int.tryParse(parts[1]);
    if (l == null || c == null || l < 0 || c < 0) return null;
    if (parts[2].isEmpty || parts[3].isEmpty) return null;
    return FieldStamp(l, c, parts[2], parts[3]);
  }

  /// The time of the stamp.
  DateTime get time => DateTime.fromMillisecondsSinceEpoch(l, isUtc: true);

  /// Whether the time of the save is not trusted: the stamp came from a
  /// store whose clock was more than [maxClockDrift] ahead ([stampSave]).
  /// Its time is 0, so it orders before every other stamp.
  bool get timeDistrusted => l == 0;

  /// Whether this stamps [value].
  bool stamps(Object? value) => hash == valueHash(value);

  /// Hybrid clock order: time, then counter, then store id, so two stamps
  /// from different stores are never equal.
  @override
  int compareTo(FieldStamp other) {
    if (l != other.l) return l.compareTo(other.l);
    if (c != other.c) return c.compareTo(other.c);
    return node.compareTo(other.node);
  }

  /// Whether [other] is the same stamp.
  bool same(FieldStamp? other) => other?.toString() == toString();

  @override
  String toString() => '$l.$c.$node.$hash';
}

/// A digest of a field's value: the first 16 hex digits of the SHA-256 of
/// its JSON with every object's keys in order, so two stores holding the
/// same value give the same digest whatever order its keys came in.
String valueHash(Object? value) => sha256
    .convert(utf8.encode(jsonEncode(_ordered(value))))
    .toString()
    .substring(0, 16);

Object? _ordered(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final k in keys) k: _ordered(value[k])};
  }
  if (value is List) return value.map(_ordered).toList();
  return value;
}

/// The stamps [json] carries, by field name; a stamp that does not parse
/// is left out.
Map<String, FieldStamp> readStamps(Map<String, dynamic>? json) {
  final meta = json?['meta'];
  if (meta is! Map) return {};
  final extensions = meta['extension'];
  if (extensions is! List) return {};
  final out = <String, FieldStamp>{};
  for (final e in extensions.where(_isStamps)) {
    final parts = (e as Map)['extension'];
    if (parts is! List) continue;
    for (final part in parts) {
      if (part is! Map) continue;
      final name = part['url'];
      final text = part['valueString'];
      if (name is! String || text is! String) continue;
      final stamp = FieldStamp.tryParse(text);
      if (stamp != null) out[name] = stamp;
    }
  }
  return out;
}

/// [json] with [stamps] as its stamps, in place of any it carried. Other
/// `meta.extension` entries keep their place; the stamps go last.
Map<String, dynamic> withStamps(
  Map<String, dynamic> json,
  Map<String, FieldStamp> stamps,
) {
  final out = Map<String, dynamic>.of(json);
  final meta = Map<String, dynamic>.of(
    (json['meta'] as Map?)?.cast<String, dynamic>() ?? const {},
  );
  final others = [
    for (final e in (meta['extension'] as List?) ?? const <Object?>[])
      if (!_isStamps(e)) e,
  ];
  final names = stamps.keys.toList()..sort();
  final extensions = [
    ...others,
    if (stamps.isNotEmpty)
      {
        'url': fieldStampsUrl,
        'extension': [
          for (final name in names)
            {'url': name, 'valueString': stamps[name].toString()},
        ],
      },
  ];
  if (extensions.isEmpty) {
    meta.remove('extension');
  } else {
    meta['extension'] = extensions;
  }
  if (meta.isEmpty) {
    out.remove('meta');
  } else {
    out['meta'] = meta;
  }
  return out;
}

/// A store's hybrid logical clock, and its id.
class StoreClock {
  /// A clock for the store [node], last at [l] and [c].
  StoreClock(this.node, {int l = 0, int c = 0})
      : _hlc = HybridLogicalClock(l: l, c: c);

  /// The store's id, in every stamp it makes.
  final String node;

  final HybridLogicalClock _hlc;

  /// The clock's time now.
  int get l => _hlc.l;

  /// The clock's counter now.
  int get c => _hlc.c;

  /// Moves the clock past [stamp], received from another store (Algorithm
  /// 2, receive event). Throws [StampTooFarAhead] when [stamp] is more
  /// than [maxClockDrift] ahead of this device's clock.
  void receive(FieldStamp stamp, {DateTime? now}) {
    final physical = (now ?? DateTime.now()).millisecondsSinceEpoch;
    try {
      _hlc.receiveEvent(
        physical,
        HybridLogicalClock(l: stamp.l, c: stamp.c),
        maxDrift: maxClockDrift,
      );
    } on ClockDriftException {
      throw StampTooFarAhead(stamp, physical);
    }
  }

  /// Ticks the clock for a save made here (Algorithm 2, send or local
  /// event) and returns its time and counter.
  (int, int) tick({DateTime? now}) {
    _hlc.localEvent((now ?? DateTime.now()).millisecondsSinceEpoch);
    return (_hlc.l, _hlc.c);
  }
}

/// A received stamp further ahead of this device's clock than
/// [maxClockDrift]: one of the two devices has its clock set wrong.
class StampTooFarAhead implements Exception {
  /// Creates the failure.
  const StampTooFarAhead(this.stamp, this.physicalTime);

  /// The stamp refused.
  final FieldStamp stamp;

  /// This device's clock when it was refused, milliseconds since 1970.
  final int physicalTime;

  /// How far ahead the stamp was.
  Duration get ahead => Duration(milliseconds: stamp.l - physicalTime);

  @override
  String toString() =>
      "A change is stamped ${ahead.inSeconds} s ahead of this device's "
      'clock (more than ${maxClockDrift.inMinutes} min): one of the two '
      'devices has its clock set wrong.';
}

/// The stamps a save of [incoming] carries, over [previous] (the stored
/// version, or null when there is none).
///
/// Each field, present now or before, or stamped in either:
/// - a stamp [incoming] carries that stamps the field's new value and is
///   not the one stored was received from another store: it is kept, and
///   the clock moves past it; more than [maxClockDrift] ahead, it is kept
///   with its time not trusted ([FieldStamp.timeDistrusted]), and the
///   clock stays;
/// - a field whose value is as stored keeps the stored stamp (none, for a
///   record stored before stamps);
/// - any other field changed here, and takes a stamp of this save.
Map<String, FieldStamp> stampSave({
  required Map<String, dynamic>? previous,
  required Map<String, dynamic> incoming,
  required StoreClock clock,
  DateTime? now,
}) {
  final before =
      previous == null ? const <String, Object?>{} : syncFields(previous);
  final after = syncFields(incoming);
  final stored = readStamps(previous);
  final carried = readStamps(incoming);
  final names = {
    ...before.keys,
    ...after.keys,
    ...stored.keys,
    ...carried.keys,
  };
  final out = <String, FieldStamp>{};
  final changedHere = <String, String>{};
  for (final name in names) {
    final value = after[name];
    final hash = valueHash(value);
    final given = carried[name];
    final kept = stored[name];
    if (given != null && given.hash == hash && !given.same(kept)) {
      try {
        clock.receive(given, now: now);
        out[name] = given;
      } on StampTooFarAhead {
        // Kept, its time not trusted: it wins no clash, and the clock does
        // not move to it ([maxClockDrift]).
        out[name] = FieldStamp(0, 0, given.node, given.hash);
      }
    } else if (valueHash(before[name]) == hash &&
        (previous != null || !after.containsKey(name))) {
      // As stored, or never held: the stored stamp, if any.
      if (kept != null) out[name] = kept;
    } else {
      changedHere[name] = hash;
    }
  }
  if (changedHere.isNotEmpty) {
    final (l, c) = clock.tick(now: now);
    for (final entry in changedHere.entries) {
      out[entry.key] = FieldStamp(l, c, clock.node, entry.value);
    }
  }
  return out;
}
