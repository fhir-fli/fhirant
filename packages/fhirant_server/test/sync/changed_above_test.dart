import 'package:fhirant_db/fhirant_db.dart'
    show localSaveExtensions, withLocalSave;
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/upper_side.dart';
import 'package:test/test.dart';

/// What changed above since the version the lower side built on (Grey
/// 2026-12-20): a change to anything else is no clash (decide.dart).
void main() {
  final t0 = DateTime.utc(2026, 12, 20, 10);
  DateTime at(int m) => t0.add(Duration(minutes: m));
  Map<String, dynamic> patient(Map<String, dynamic> fields) =>
      {'resourceType': 'Patient', 'id': 'p1', ...fields};
  SyncVersion v(String id, Map<String, dynamic>? json) =>
      SyncVersion(id, at(int.parse(id)), json);

  test('nothing after the base: nothing changed', () {
    expect(
      changedAboveSince([
        v('1', patient({'gender': 'male'}))
      ], '1'),
      isEmpty,
    );
  });

  test('each field changed by a later version, a re-save of a value not', () {
    expect(
      changedAboveSince(
        [
          v('1', patient({'gender': 'male'})),
          v('2', patient({'gender': 'male', 'birthDate': '1990'})),
          v('3', patient({'gender': 'male', 'birthDate': '1990'})),
        ],
        '1',
      ),
      {'birthDate'},
    );
  });

  test('a copy kept as sent changes nothing; the record after it does', () {
    expect(
      changedAboveSince(
        [
          v('1', patient({'gender': 'male'})),
          v(
            '2',
            withLocalSave(
              patient({'gender': 'female'}),
              at(2).toIso8601String(),
              sentCopy: true,
            ),
          ),
          v('3', patient({'gender': 'male', 'birthDate': '1990'})),
        ],
        '1',
      ),
      {'birthDate'},
    );
  });

  test('a delete, or a record made again, changes every field', () {
    final made = patient({'gender': 'male'});
    expect(
      changedAboveSince([v('1', made), v('2', null)], '1'),
      {'(deleted)', 'gender'},
    );
    expect(
      changedAboveSince([v('1', made), v('2', null), v('3', made)], '2'),
      {'(deleted)', 'gender'},
    );
    // A copy of a delete as sent is no change.
    expect(
      changedAboveSince(
        [v('1', made), v('2', null), v('3', made)],
        '1',
        tombstones: {
          '2': {
            'extension': localSaveExtensions(
              at(2).toIso8601String(),
              sentCopy: true,
            ),
          },
        },
      ),
      isEmpty,
    );
  });

  test('not known without a base held here, unless nothing is held', () {
    final h = [
      v('1', patient({'gender': 'male'}))
    ];
    expect(changedAboveSince(h, null), isNull);
    expect(changedAboveSince(h, '9'), isNull);
    expect(changedAboveSince(const [], null), isEmpty);
  });
}
