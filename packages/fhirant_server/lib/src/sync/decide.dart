/// How the level above settles one version sent up to it (Grey
/// 2026-12-15: the cloud server is the top of the sync chain, the ground
/// server the parent of the phones; at every level the lower side sends its
/// changes, the level above settles any clash, the result goes back down).
///
/// Grey's rules, kept from the two-server sync: the newest save wins
/// (2026-11-19); field by field only for [fieldByFieldTypes], every other
/// type whole (2026-12-07, on OpenEvidence's ruling); no person settles a
/// clash; versions go up, current records come down (2026-12-08). Precedent
/// for the level above deciding: OpenMRS Sync 2.0 (parent and child
/// servers, the child starts every sync), CommCare (the server applies case
/// property updates in the order they arrive), PowerSync ("Your write
/// endpoint resolves these conflicts"), Simple.org (the server keeps the
/// newer device save).
library;

import 'package:fhirant_server/src/sync/record_times.dart';

/// The resource types decided field by field: records whose fields stand
/// alone (who a person is, where a place is). Every other type is decided
/// whole: the later save keeps its whole record. Grey 2026-12-07, on
/// OpenEvidence's ruling (Scarab SYNC-PLAN.md): field-by-field later-save-
/// wins is acceptable for single-valued demographic and administrative
/// fields, and unsafe for fields that only make sense together (a drug and
/// its dose); FHIR's own update replaces the whole resource (R4B http.html,
/// "Managing Resource Contention", read 2026-12-07).
const fieldByFieldTypes = {
  'Patient',
  'Practitioner',
  'Organization',
  'Location',
};

/// One version the lower side sends up: the record at that version
/// ([json], null for a delete), when the delete was saved ([deletedAt]),
/// and the fields that version changed over the one before it on the lower
/// side, each with when it was saved ([changed], milliseconds since 1970;
/// a field removed has a time and no value), and, for the version that
/// made the record or made it again after a delete, when ([createdAt]).
class UpVersion {
  /// Creates one.
  const UpVersion({
    required this.json,
    required this.changed,
    this.deletedAt,
    this.createdAt,
    this.replaced = const {},
  });

  /// The record, or null for a delete.
  final Map<String, dynamic>? json;

  /// The fields this version changed, and when each was saved.
  final Map<String, int> changed;

  /// When it was deleted; set only for a delete.
  final int? deletedAt;

  /// When this version made the record, on the lower side: set for its
  /// first version and for one that makes it again after a delete. A
  /// record with no field but its id changes no field, and its making is
  /// still a save (measured 2026-12-15: such a record never went up).
  final int? createdAt;

  /// For each field in [changed], the time of the value it replaced on the
  /// lower side, when that side had one: a field whose time above is still
  /// that one was not changed above meanwhile, so taking [changed]'s value
  /// is no clash.
  final Map<String, int> replaced;

  /// Whether [name] was changed above since the lower side last had it:
  /// its time above, [heldAt], is not the one this version replaced.
  bool clashesWith(String name, int? heldAt) =>
      heldAt != null && heldAt != replaced[name];

  /// Whether this version is a delete.
  bool get deleted => json == null;

  /// The latest save time this version carries.
  int get latest {
    var at = deletedAt ?? createdAt ?? -1;
    for (final t in changed.values) {
      if (t > at) at = t;
    }
    return at;
  }

  /// This version with every time more than [maxClockDrift] past [now] set
  /// to 0 ([distrusted]).
  UpVersion distrustingAfter(DateTime now) => UpVersion(
        json: json,
        changed: {
          for (final e in changed.entries) e.key: distrusted(e.value, now),
        },
        deletedAt: deletedAt == null ? null : distrusted(deletedAt!, now),
        createdAt: createdAt == null ? null : distrusted(createdAt!, now),
        replaced: replaced,
      );
}

/// What the level above holds of a record: its current version ([json],
/// null when it is deleted or was never held) and that version's times.
class Held {
  /// Creates one.
  const Held(this.json, this.times, {required this.exists});

  /// Nothing held, ever.
  static const nothing = Held(null, RecordTimes.none, exists: false);

  /// The current record, or null when deleted or never held.
  final Map<String, dynamic>? json;

  /// Its times.
  final RecordTimes times;

  /// Whether the record has any version here (a delete included).
  final bool exists;

  /// Whether the record is here now, not deleted.
  bool get present => json != null;
}

/// One version the level above writes: the record ([json], null for a
/// delete) and its times, the row `sync_times` gets.
typedef Write = ({Map<String, dynamic>? json, RecordTimes times});

/// What the level above does with one version sent up: the versions it
/// writes, in order ([writes]; empty when it already holds the result),
/// what it holds afterwards ([after]), and each field whose value the
/// lower side changed and lost to a later save there, or won over one
/// ([clashes]).
class Decision {
  /// Creates one.
  const Decision(this.writes, this.after, {this.clashes = const []});

  /// The versions to write, oldest first.
  final List<Write> writes;

  /// What the level above holds once they are written.
  final Held after;

  /// The clashes, each `field: kept here|kept from below`.
  final List<String> clashes;
}

/// Settles [up] against what the level above holds ([held]).
///
/// - Field-by-field types, both present: each field [up] changed takes
///   [up]'s value when its save time is later than the held field's, and
///   keeps the held value otherwise (an equal time keeps the held value:
///   the level above's copy stands unless a later save beats it). Fields
///   [up] did not change keep the held value.
/// - Other types, both present: [up]'s whole record when its latest change
///   is later than the held record's latest, else the held record whole.
/// - Delete against a record: the later of the delete and the latest
///   change wins, either way round.
///
/// Versions go up (Grey 2026-12-08, HIPAA integrity, fhir-fli/hipaa-program
/// risk R18): when [up] loses any of what it changed, [up] itself is
/// written first, then the result, so the level above's history holds the
/// value that lost.
Decision decide(Held held, UpVersion up) {
  // A version that made the record is news only where it is not held now:
  // above, a record held already keeps its own fields.
  final hasNews = up.deleted ||
      up.changed.isNotEmpty ||
      (up.createdAt != null && !held.present);
  if (!hasNews) return Decision(const [], held);

  // Nothing here, or deleted here.
  if (!held.present) {
    if (up.deleted) {
      // Gone on both sides: nothing to write.
      return Decision(const [], held);
    }
    final upTimes = _overlay(held.times, up, up.json!);
    if (held.exists && up.latest <= (held.times.deletedAt ?? -1)) {
      // Deleted here after the change below: the delete stands, and the
      // change goes into the history first.
      final deleted =
          RecordTimes(held.times.fields, deletedAt: held.times.deletedAt);
      return Decision(
        [
          (json: up.json, times: upTimes),
          (json: null, times: deleted),
        ],
        Held(null, deleted, exists: true),
        clashes: const ['(deleted): kept here'],
      );
    }
    return Decision(
      [(json: up.json, times: upTimes)],
      Held(up.json, upTimes, exists: true),
      clashes: held.exists ? const ['(deleted): kept from below'] : const [],
    );
  }

  final current = held.json!;
  if (up.deleted) {
    final deletedAt = up.deletedAt ?? -1;
    if (deletedAt > held.times.latest) {
      final times = RecordTimes(held.times.fields, deletedAt: deletedAt);
      return Decision(
        [(json: null, times: times)],
        Held(null, times, exists: true),
      );
    }
    // Changed here after the delete below: the record stands, and the
    // delete goes into the history first.
    return Decision(
      [
        (
          json: null,
          times: RecordTimes(held.times.fields, deletedAt: deletedAt)
        ),
        (json: current, times: held.times),
      ],
      held,
      clashes: const ['(deleted): kept here'],
    );
  }

  final upJson = up.json!;
  final type = upJson['resourceType'];
  if (!fieldByFieldTypes.contains(type)) {
    if (up.latest > held.times.latest) {
      final times = _overlay(held.times, up, upJson);
      if (sameContent(upJson, current)) {
        return Decision(const [], Held(current, times, exists: true));
      }
      return Decision(
        [(json: upJson, times: times)],
        Held(upJson, times, exists: true),
        clashes: _differing(current, upJson, 'kept from below', up, held.times),
      );
    }
    return _lost(
      held,
      up,
      upJson,
      _differing(current, upJson, 'kept here', up, held.times),
    );
  }

  // Field by field.
  final heldFields = syncFields(current);
  final upFields = syncFields(upJson);
  final result = Map<String, Object?>.of(heldFields);
  final times = Map<String, int>.of(held.times.fields);
  final clashes = <String>[];
  var lostAny = false;
  for (final entry in up.changed.entries) {
    final name = entry.key;
    final at = entry.value;
    final heldAt = held.times.fields[name];
    final differs = !sameJson(heldFields[name], upFields[name]);
    if (heldAt == null || at > heldAt) {
      result[name] = upFields[name];
      times[name] = at;
      if (differs && up.clashesWith(name, heldAt)) {
        clashes.add('$name: kept from below');
      }
    } else if (differs) {
      lostAny = true;
      clashes.add('$name: kept here');
    }
  }
  final merged = assemble(current, result);
  final mergedTimes = RecordTimes(times);
  if (lostAny) {
    return Decision(
      [
        (json: upJson, times: _overlay(held.times, up, upJson)),
        if (!sameContent(merged, upJson)) (json: merged, times: mergedTimes),
      ],
      Held(merged, mergedTimes, exists: true),
      clashes: clashes,
    );
  }
  if (sameContent(merged, current)) {
    return Decision(
      const [],
      Held(current, mergedTimes, exists: true),
      clashes: clashes,
    );
  }
  return Decision(
    [(json: merged, times: mergedTimes)],
    Held(merged, mergedTimes, exists: true),
    clashes: clashes,
  );
}

/// [up] lost whole: it goes into the history, then the held record again.
Decision _lost(
  Held held,
  UpVersion up,
  Map<String, dynamic> upJson,
  List<String> clashes,
) {
  if (sameContent(upJson, held.json)) return Decision(const [], held);
  return Decision(
    [
      (json: upJson, times: _overlay(held.times, up, upJson)),
      (json: held.json, times: held.times),
    ],
    held,
    clashes: clashes,
  );
}

/// [base]'s field times with [up]'s changes over them; a field [json] holds
/// that neither has a time for is at 0 (its save is older than anything
/// either side knows of).
RecordTimes _overlay(
  RecordTimes base,
  UpVersion up,
  Map<String, dynamic> json,
) {
  final out = <String, int>{
    for (final name in syncFields(json).keys) name: 0,
    ...base.fields,
    ...up.changed,
  };
  return RecordTimes(out);
}

/// The fields [up] changed whose value differs between [a] and [b] and
/// that clash ([UpVersion.clashesWith]; every one, when [up] lost), each
/// `field: [how]`.
List<String> _differing(
  Map<String, dynamic> a,
  Map<String, dynamic> b,
  String how,
  UpVersion up,
  RecordTimes heldTimes,
) {
  final fa = syncFields(a);
  final fb = syncFields(b);
  final names = [
    for (final name in up.changed.keys)
      if (!sameJson(fa[name], fb[name]) &&
          (how == 'kept here' || up.clashesWith(name, heldTimes.fields[name])))
        name,
  ]..sort();
  return [for (final n in names) '$n: $how'];
}
