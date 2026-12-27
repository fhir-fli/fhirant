import 'dart:async';

import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';

/// One person a phone takes records down as: their sign-in at the main
/// server, where their own last take-down stopped there
/// (FhirAntDb.personReach), the scopes that place was chosen for, and what
/// their sign-in grants now (a sign-in made again during the run, after a
/// role change ended the last, grants the new role's).
typedef DownAs = ({
  String personId,
  SyncClient client,
  String? since,
  List<String> scopes,
  List<String> Function() scopesNow,
});

/// The main server as the phone's people see it, for the take-down: each
/// person may read their own share of it (Grey 2026-12-26; FHIR Bulk Data
/// STU2 export.html, read 2026-12-26: "The FHIR server SHALL limit the
/// data returned to only those FHIR resources for which the client is
/// authorized"), and the phone takes what any of them may.
///
/// [scan] reads each person's history from their own place ([DownAs.since],
/// not the cursor the job passes: the job's cursor is the phone's, and
/// people taking turns each go on from theirs) and gives every entry; where
/// each stopped is [latest], kept by the phone once the run went through.
/// One whose sign-in was made again during the read with other scopes (a
/// role changed) is read again from the beginning, so what they may newly
/// read comes down whatever its age.
/// [syncDown] asks for each record as the first of [people] the main server
/// lets read it; a record none of them may read is answered with the last
/// one's refusal (403, or 404 as for a record not held).
class PeopleRemote extends SyncClient {
  /// The main server as [people] see it; at least one. When a person is
  /// refused there during the run ([isRefused]: deactivated, or refused on
  /// this phone, found when their kept sign-in ends) they are passed over,
  /// and if none of [people] is left, [fallback] are taken down as instead:
  /// the others who signed in, each with what they may read.
  PeopleRemote(
    this.people, {
    this.fallback = const [],
    this.isRefused,
  }) : super(people.first.client.endpoint);

  /// The people taken down as, in the order asked.
  final List<DownAs> people;

  /// Who is taken down as when none of [people] is left.
  final List<DownAs> fallback;

  /// Whether the main server refused this person during the run.
  final bool Function(String personId)? isRefused;

  /// Where each person's history read stopped in this run, by person id:
  /// the latest `lastModified` seen, or their place before when nothing
  /// new was seen.
  final Map<String, String?> latest = {};

  /// The scopes each person's history was read with in this run, by
  /// person id: a place is kept only with the scopes it was read under.
  final Map<String, List<String>> readWith = {};

  // Those whose history was read in this run: who records are asked as.
  final List<DownAs> _read = [];

  bool _refusal(Object e, DownAs p) =>
      e is SyncFailure &&
      (e.status == 401 || e.status == 403) &&
      (isRefused?.call(p.personId) ?? false);

  @override
  Future<({String? latest, DateTime now, bool whole, Duration? ahead})> scan(
    String? since,
    FutureOr<void> Function(String key, SyncVersion? version) onEntry,
  ) async {
    ({String? latest, DateTime now, bool whole, Duration? ahead})? first;
    var whole = true;
    final queue = [...people];
    var fellBack = false;
    while (queue.isNotEmpty) {
      final p = queue.removeAt(0);
      try {
        var since = p.since;
        var scopes = p.scopes;
        var read = await p.client.scan(since, onEntry);
        // Signed in again during the read with other scopes (a role
        // changed): some pages were read under the old ones, so the whole
        // history is read again under the new, from the beginning, a few
        // times at most. Still changing, the place read is not kept
        // ([readWith] is left empty).
        for (var again = 0;
            again < 3 && !sameScopes(p.scopesNow(), scopes);
            again++) {
          scopes = List.of(p.scopesNow());
          since = null;
          read = await p.client.scan(null, onEntry);
        }
        latest[p.personId] = read.latest ?? since;
        readWith[p.personId] =
            sameScopes(p.scopesNow(), scopes) ? scopes : const <String>[];
        _read.add(p);
        first ??= read;
        whole = whole && read.whole;
      } on Object catch (e) {
        if (!_refusal(e, p)) rethrow;
        if (queue.isEmpty && _read.isEmpty && !fellBack) {
          fellBack = true;
          queue.addAll([
            for (final f in fallback)
              if (!(isRefused?.call(f.personId) ?? false) &&
                  !people.any((q) => q.personId == f.personId))
                f,
          ]);
        }
      }
    }
    if (first == null) {
      throw SyncFailure(
        'Nobody on this phone may read records at the main server now.',
        status: 401,
      );
    }
    return (
      latest: first.latest,
      now: first.now,
      whole: whole,
      ahead: first.ahead,
    );
  }

  @override
  Future<List<DownRecord>> syncDown(
    List<String> keys, {
    Map<String, String?> history = const {},
  }) async {
    final answers = <String, DownRecord>{};
    var asking = keys;
    for (final p in [..._read]) {
      if (asking.isEmpty) break;
      try {
        for (final r in await p.client.syncDown(asking, history: history)) {
          answers[r.key] = r;
        }
      } on Object catch (e) {
        if (!_refusal(e, p)) rethrow;
        _read.remove(p);
        continue;
      }
      // Refused to this person, or answered as not held (how the main
      // server refuses someone else's staff record: own_staff_read.dart):
      // asked as the next.
      asking = [
        for (final k in asking)
          if (answers[k]?.status case 403 || 404) k,
      ];
    }
    if (_read.isEmpty) {
      throw SyncFailure(
        'Nobody on this phone may read records at the main server now.',
        status: 401,
      );
    }
    return [
      for (final k in keys)
        if (answers[k] case final r?) r,
    ];
  }
}

/// Whether [a] and [b] hold the same scopes, in any order.
bool sameScopes(List<String> a, List<String> b) {
  final x = a.toSet();
  final y = b.toSet();
  return x.length == y.length && x.containsAll(y);
}
