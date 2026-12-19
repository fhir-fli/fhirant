/// A clash as the row kept for review (`FhirAntDb.addSyncClashes`; Grey
/// 2026-12-18: each value that lost to a later save is listed for an
/// administrator to review).
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/sync/decide.dart';

/// [clash] on [key] as a row: each value as JSON, [settledAt] the level
/// above's address when it settled it (null: settled here), [sentBy] the
/// phone or server that sent it up.
NewSyncClash clashRow(
  String key,
  Clash clash, {
  required String? settledAt,
  required String? sentBy,
}) =>
    (
      key: key,
      field: clash.field,
      keptFromBelow: clash.keptFromBelow,
      below: clash.below == null ? null : jsonEncode(clash.below),
      above: clash.above == null ? null : jsonEncode(clash.above),
      belowAt: clash.belowAt,
      aboveAt: clash.aboveAt,
      belowBy: clash.belowBy,
      aboveBy: clash.aboveBy,
      settledAt: settledAt,
      sentBy: sentBy,
    );

/// People's names by their id, for who saved what: the name a phone gave
/// when it asked to sync as them, else their account's username.
class PeopleNames {
  PeopleNames(this._db, this._asked);

  static Future<PeopleNames> load(FhirAntDb db) async => PeopleNames(db, {
        for (final p in await db.personPhones()) p.personId: p.name,
      });

  final FhirAntDb _db;
  final Map<String, String> _asked;
  final Map<String, String> _accounts = {};

  /// [person]'s name, or [person] itself when no name is known.
  String of(String person) => _asked[person] ?? _accounts[person] ?? person;

  /// Reads the usernames of [people] with no name asked for.
  Future<void> addAccounts(Iterable<String> people) async {
    for (final p in people) {
      if (_asked.containsKey(p) || _accounts.containsKey(p)) continue;
      final u = await _db.getUserByPersonId(p);
      if (u != null) _accounts[p] = u.username;
    }
  }
}
