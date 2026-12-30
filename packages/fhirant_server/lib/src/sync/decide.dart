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

import 'package:fhirant_server/src/auth/request_authorization.dart'
    show noteAmends, noteSameSigner, noteStanding, noteWithdrawnAs;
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
    this.deletedBy,
    this.deletedSavedAt,
    this.deletedClockAhead = false,
    this.base,
    this.sentCopy = false,
  });

  /// The record, or null for a delete.
  final Map<String, dynamic>? json;

  /// On the wire: the level above's version id the versions sent of this
  /// record build on (the version the lower side last took down, or what
  /// the level above answered as `sentAs` for its versions sent before);
  /// null for a record the lower side made. The level above works out
  /// [changed], [replaced] and [createdAt] from it (upper_side.dart
  /// `upChain`); the lower side sends none of them.
  final String? base;

  /// On the wire, for a delete from a server: whether its tombstone is that
  /// server's copy of a delete as sent to it (fhirant_db
  /// `localSentCopyUrl`), which a version's own meta says for any other.
  final bool sentCopy;

  /// The fields this version changed, and when each was saved.
  final Map<String, int> changed;

  /// When it was deleted; set only for a delete.
  final int? deletedAt;

  /// Who deleted it where it was first deleted (a person id), as a server
  /// sending up its own tombstone knows it (fhirant_db local_save.dart);
  /// set only for a delete, and only from a server.
  final String? deletedBy;

  /// When it was deleted where it was first deleted, as that server's
  /// tombstone records it: [deletedAt] as sent, not as times here may
  /// hold it (a time past the clock drift counts as 0, [distrusted]).
  /// Set only for a delete, and only from a server.
  final String? deletedSavedAt;

  /// Whether [deletedSavedAt] is marked ahead of the clock of the server
  /// that stored it (fhirant_db `localClockAheadUrl`): it counts as 0 in a
  /// clash. Set only for a delete, and only from a server.
  final bool deletedClockAhead;

  /// When this version made the record, on the lower side: set for its
  /// first version and for one that makes it again after a delete. A
  /// record with no field but its id changes no field, and its making is
  /// still a save (measured 2026-12-15: such a record never went up).
  final int? createdAt;

  /// For each field in [changed], the time of the value it replaced on the
  /// lower side, when that side had one: a field whose time above is still
  /// that one was not changed above meanwhile, so taking [changed]'s value
  /// is no clash. For a delete, the time of each value the record had on
  /// the lower side when it was deleted.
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
        deletedBy: deletedBy,
        deletedSavedAt: deletedSavedAt,
        deletedClockAhead: deletedClockAhead,
        base: base,
        sentCopy: sentCopy,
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

/// A value one side saved that lost to the other's later save, as a
/// person reviews it (Grey 2026-12-18: the main server lists each lost
/// value for review, as ODK Central flags a parallel update "Conflict"
/// for a project manager to review and mark resolved, central-entities.rst
/// read 2026-12-18). [field] is the field, or `(deleted)` for a delete
/// against an edit; [below] and [above] are each side's value (for
/// `(deleted)`, `deleted` or `edited`; null for a field one side does not
/// have); [belowAt] and [aboveAt] when each was saved, milliseconds since
/// 1970 (null: no time known); [belowBy] and [aboveBy] who saved each, set
/// where it is known (upper_side.dart), null when not recorded.
class Clash {
  /// Creates one.
  const Clash(
    this.field, {
    required this.keptFromBelow,
    required this.below,
    required this.above,
    required this.belowAt,
    required this.aboveAt,
    this.belowBy,
    this.aboveBy,
  });

  /// The field, or `(deleted)`.
  final String field;

  /// Whether the value from below was kept (the value above lost).
  final bool keptFromBelow;

  /// The value below sent.
  final Object? below;

  /// The value above held.
  final Object? above;

  /// When the value below was saved.
  final int? belowAt;

  /// When the value above was saved.
  final int? aboveAt;

  /// Who saved the value below, when known.
  final String? belowBy;

  /// Who saved the value above, when known.
  final String? aboveBy;

  /// The value kept.
  Object? get kept => keptFromBelow ? below : above;

  /// The value that lost.
  Object? get lost => keptFromBelow ? above : below;

  /// `field: kept here|kept from below`, as the sync report says it.
  String get wire =>
      '$field: ${keptFromBelow ? 'kept from below' : 'kept here'}';

  /// This clash with who saved each side.
  Clash savedBy({String? below, String? above}) => Clash(
        field,
        keptFromBelow: keptFromBelow,
        below: this.below,
        above: this.above,
        belowAt: belowAt,
        aboveAt: aboveAt,
        belowBy: below ?? belowBy,
        aboveBy: above ?? aboveBy,
      );
}

/// One version the level above writes: the record ([json], null for a
/// delete) and its times as the decision left them.
typedef Write = ({Map<String, dynamic>? json, RecordTimes times});

/// What the level above does with one version sent up: the versions it
/// writes, in order ([writes]; empty when it already holds the result),
/// what it holds afterwards ([after]), and each field whose value the
/// lower side changed and lost to a later save there, or won over one
/// ([clashes]).
class Decision {
  /// Creates one.
  const Decision(
    this.writes,
    this.after, {
    this.clashes = const [],
    this.unfiled = false,
  });

  /// The versions to write, oldest first.
  final List<Write> writes;

  /// What the level above holds once they are written.
  final Held after;

  /// The values that lost, each with the value that won.
  final List<Clash> clashes;

  /// Whether the version sent is kept nowhere in the history: a delete
  /// that lost to a note standing signed or withdrawn ([decide]). Its
  /// clash says it was sent.
  final bool unfiled;
}

/// Settles [up] against what the level above holds ([held]). What follows
/// is for a real clash; a change to what nothing above changed since the
/// lower side had it is taken whatever its time ([changedAbove]).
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
/// A note (DocumentReference) in a real clash is settled by how it stands
/// before its save time (Grey 2026-12-30: "a signed note beats any save
/// that is not its signer's own amendment, whichever was saved later";
/// measured 2026-12-30, 18 of 23 two-phone runs ended with a phone
/// refused at every sync):
/// - held withdrawn (entered in error): it stands. R4B DocumentReference
///   docStatus entered-in-error: "marks that the entire series should not
///   be considered as valid", an amendment saved elsewhere included;
/// - held signed: a withdrawal naming the same signer is taken; its
///   signer's amendment ([noteAmends]) is settled by time as any record;
///   anything else (a draft, another signing, a delete) loses;
/// - held a draft, deleted, or not held: a signed or withdrawn note is
///   taken; anything else is settled by time.
/// A delete that loses to a signed or withdrawn note is not written into
/// its history ([Decision.unfiled]): a signed note is never deleted, not
/// for the length of a transaction either (request_authorization.dart
/// `deleteRefusal`). Who may make each save is asked where it is written
/// (`NoteJudge`), of the version it was made from.
///
/// Versions go up (Grey 2026-12-08, HIPAA integrity, fhir-fli/hipaa-program
/// risk R18): when [up] loses any of what it changed, [up] itself is
/// written first, then the result, so the level above's history holds the
/// value that lost.
///
/// [changedAbove]: the fields (`(deleted)` for a delete) changed above
/// since the version the lower side built on (upper_side.dart
/// [changedAboveSince]); null when that is not known. A change to a field
/// not in it is no clash: the lower side had the value held, so its change
/// is taken whatever its time, and a delete or a whole record is taken
/// when nothing changed above (Grey 2026-12-20). The time decides only a
/// real clash. Measured 2026-12-20: with the clocks more than 5 minutes
/// apart every later save counted 0, tied with the earlier one at 0, and
/// lost. Actual Budget's clock gives a device's new change a time later
/// than every one it has seen (packages/crdt timestamp.ts `send`), so its
/// own change never loses to what it built on.
Decision decide(Held held, UpVersion up, {Set<String>? changedAbove}) {
  // Whether [name] was left as the lower side had it, above.
  bool unchangedAbove(String name) =>
      changedAbove != null && !changedAbove.contains(name);
  final nothingAbove = changedAbove != null && changedAbove.isEmpty;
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
    if (held.exists &&
        !unchangedAbove('(deleted)') &&
        noteStanding(up.json) == 0 &&
        up.latest <= (held.times.deletedAt ?? -1)) {
      // Deleted here after the change below: the delete stands, and the
      // change goes into the history first.
      final deleted = RecordTimes(
        held.times.fields,
        deletedAt: held.times.deletedAt,
      );
      return Decision(
        [(json: up.json, times: upTimes), (json: null, times: deleted)],
        Held(null, deleted, exists: true),
        clashes: [
          Clash(
            '(deleted)',
            keptFromBelow: false,
            below: 'edited',
            above: 'deleted',
            belowAt: up.latest,
            aboveAt: held.times.deletedAt,
          ),
        ],
      );
    }
    return Decision(
      [(json: up.json, times: upTimes)],
      Held(up.json, upTimes, exists: true),
      clashes: [
        if (held.exists && !unchangedAbove('(deleted)'))
          Clash(
            '(deleted)',
            keptFromBelow: true,
            below: 'edited',
            above: 'deleted',
            belowAt: up.latest,
            aboveAt: held.times.deletedAt,
          ),
      ],
    );
  }

  final current = held.json!;
  if (up.deleted) {
    final deletedAt = up.deletedAt ?? -1;
    if (!nothingAbove && noteStanding(current) > 0) {
      return Decision(
        const [],
        held,
        clashes: [
          Clash(
            '(deleted)',
            keptFromBelow: false,
            below: 'deleted',
            above: 'edited',
            belowAt: up.deletedAt,
            aboveAt: held.times.latest,
          ),
        ],
        unfiled: true,
      );
    }
    if (deletedAt > held.times.latest || nothingAbove) {
      final times = RecordTimes(held.times.fields, deletedAt: deletedAt);
      // The values it removes that were changed above since the lower side
      // had the record: whoever deleted it never saw them (measured
      // 2026-12-18: a correction made above was removed by a delete made
      // below without it, and no row was kept).
      final fields = syncFields(current);
      final unseen = {
        for (final MapEntry(key: name, :value) in fields.entries)
          if (!unchangedAbove(name) &&
              up.clashesWith(name, held.times.fields[name]))
            name: value,
      };
      final newest = [
        for (final name in unseen.keys) held.times.fields[name] ?? 0,
      ].fold<int?>(null, (a, b) => a == null || b > a ? b : a);
      return Decision(
        [(json: null, times: times)],
        Held(null, times, exists: true),
        clashes: [
          if (unseen.isNotEmpty)
            Clash(
              '(deleted)',
              keptFromBelow: true,
              below: 'deleted',
              above: unseen,
              belowAt: deletedAt,
              aboveAt: newest,
            ),
        ],
      );
    }
    // Changed here after the delete below: the record stands, and the
    // delete goes into the history first.
    return Decision(
      [
        (
          json: null,
          times: RecordTimes(held.times.fields, deletedAt: deletedAt),
        ),
        (json: current, times: held.times),
      ],
      held,
      clashes: [
        Clash(
          '(deleted)',
          keptFromBelow: false,
          below: 'deleted',
          above: 'edited',
          belowAt: up.deletedAt,
          aboveAt: held.times.latest,
        ),
      ],
    );
  }

  final upJson = up.json!;
  final type = upJson['resourceType'];
  if (!fieldByFieldTypes.contains(type)) {
    final wins = nothingAbove ||
        (_noteWins(current, upJson) ?? up.latest > held.times.latest);
    // A withdrawal taken over a signed note it was not made from
    // withdraws the note as it stands: its words, authors and patient
    // stay, and the status, docStatus and reason come from below (the
    // rule where it is written: "its words stay as signed"; review
    // 2026-12-30: sent with no base, a withdrawal put other words and
    // another patient on a signed note).
    if (wins &&
        !nothingAbove &&
        noteStanding(current) == 1 &&
        noteStanding(upJson) == 2) {
      final merged = noteWithdrawnAs(current, upJson);
      if (!sameContent(merged, upJson)) {
        final times = _overlay(held.times, up, upJson);
        return Decision(
          [(json: merged, times: times)],
          Held(merged, times, exists: true),
          clashes: [
            ..._differing(current, merged, true, up, held.times),
            ..._differing(merged, upJson, false, up, held.times),
          ],
        );
      }
    }
    if (wins) {
      final times = _overlay(held.times, up, upJson);
      if (sameContent(upJson, current)) {
        return Decision(const [], Held(current, times, exists: true));
      }
      return Decision(
        [(json: upJson, times: times)],
        Held(upJson, times, exists: true),
        clashes: nothingAbove
            ? const []
            : _differing(current, upJson, true, up, held.times),
      );
    }
    return _lost(
      held,
      up,
      upJson,
      _differing(current, upJson, false, up, held.times),
    );
  }

  // Field by field.
  final heldFields = syncFields(current);
  final upFields = syncFields(upJson);
  final result = Map<String, Object?>.of(heldFields);
  final times = Map<String, int>.of(held.times.fields);
  final clashes = <Clash>[];
  var lostAny = false;
  Clash clash(String name, {required bool keptFromBelow}) => Clash(
        name,
        keptFromBelow: keptFromBelow,
        below: upFields[name],
        above: heldFields[name],
        belowAt: up.changed[name],
        aboveAt: held.times.fields[name],
      );
  for (final entry in up.changed.entries) {
    final name = entry.key;
    final at = entry.value;
    final heldAt = held.times.fields[name];
    final differs = !sameJson(heldFields[name], upFields[name]);
    if (heldAt == null || at > heldAt || unchangedAbove(name)) {
      result[name] = upFields[name];
      times[name] = at;
      if (differs && !unchangedAbove(name) && up.clashesWith(name, heldAt)) {
        clashes.add(clash(name, keptFromBelow: true));
      }
    } else if (differs) {
      lostAny = true;
      clashes.add(clash(name, keptFromBelow: false));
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

/// Whether [up] stands over [held], both notes, by how each stands;
/// null when the save times decide ([decide]): neither is a note, or they
/// differ in nothing but `meta` (tags and security labels are changed on
/// a withdrawn note too).
bool? _noteWins(Map<String, dynamic> held, Map<String, dynamic> up) {
  if (held['resourceType'] != 'DocumentReference' ||
      up['resourceType'] != 'DocumentReference') {
    return null;
  }
  if (sameJson({...held}..remove('meta'), {...up}..remove('meta'))) {
    return null;
  }
  final above = noteStanding(held);
  final below = noteStanding(up);
  if (above == 2) return false;
  if (above == 1) {
    if (below == 2) return noteSameSigner(held, up);
    return below == 1 && noteAmends(held, up) ? null : false;
  }
  return below > 0 ? true : null;
}

/// [up] lost whole: it goes into the history, then the held record again.
Decision _lost(
  Held held,
  UpVersion up,
  Map<String, dynamic> upJson,
  List<Clash> clashes,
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

/// The values one side of a whole-record decision loses, each with both
/// values ([above] the held record, [below] [up]'s).
///
/// When [up] lost ([keptFromBelow] false): each field it changed whose
/// value differs. When [up] won: each field whose held value it replaces
/// and that was changed above since below had it: a field [up] changed
/// that clashes ([UpVersion.clashesWith]), and every field [up] did not
/// change that differs, since its value below is an older one than the
/// held value it replaces (measured 2026-12-18: a note changed on one
/// phone was replaced by another phone's later status change, with no
/// row).
List<Clash> _differing(
  Map<String, dynamic> above,
  Map<String, dynamic> below,
  bool keptFromBelow,
  UpVersion up,
  RecordTimes heldTimes,
) {
  final fa = syncFields(above);
  final fb = syncFields(below);
  final names = [
    if (!keptFromBelow)
      for (final name in up.changed.keys)
        if (!sameJson(fa[name], fb[name])) name,
    if (keptFromBelow)
      for (final name in {...fa.keys, ...fb.keys})
        if (!sameJson(fa[name], fb[name]) &&
            (!up.changed.containsKey(name) ||
                up.clashesWith(name, heldTimes.fields[name])))
          name,
  ]..sort();
  return [
    for (final n in names)
      Clash(
        n,
        keptFromBelow: keptFromBelow,
        below: fb[n],
        above: fa[n],
        belowAt: up.changed[n],
        aboveAt: heldTimes.fields[n],
      ),
  ];
}
