import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart' show msOf;
import 'package:fhirant_server/src/sync/upper_side.dart';
import 'package:test/test.dart';

/// A server works out what each version changed from its own history
/// (Grey 2026-12-19): each field a version changed over the version before
/// it got its value when that version was first saved. A phone sends only
/// its versions and the version above it built on.
void main() {
  final t0 = DateTime.utc(2026, 12, 20, 8);
  DateTime at(int minutes) => t0.add(Duration(minutes: minutes));
  int ms(int minutes) => at(minutes).millisecondsSinceEpoch;
  String instant(int minutes) => at(minutes).toIso8601String();

  Map<String, dynamic> patient(
    Map<String, dynamic> fields, {
    int? savedAt,
    bool copy = false,
  }) {
    final json = <String, dynamic>{
      'resourceType': 'Patient',
      'id': 'p1',
      ...fields,
    };
    return savedAt == null
        ? json
        : withLocalSave(json, instant(savedAt), sentCopy: copy);
  }

  group('times through a history', () {
    test("a version's local save dates its change, not this server's", () {
      final times = timesThrough(
        [
          SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
          SyncVersion(
            '2',
            at(20),
            patient({'gender': 'male', 'birthDate': '1990'}, savedAt: 5),
          ),
        ],
        const {},
      );
      expect(times.last.fields, {'gender': ms(1), 'birthDate': ms(5)});
    });

    test('a copy as sent is never the version before', () {
      // The record held (gender saved at 1, birth date at 9), a phone's
      // version that lost (kept as sent), and the record held written
      // again after it, with the held record's save: the record's times
      // stand.
      final times = timesThrough(
        [
          SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
          SyncVersion(
            '2',
            at(10),
            patient({'gender': 'male', 'birthDate': '1990'}, savedAt: 9),
          ),
          SyncVersion(
            '3',
            at(11),
            patient(
              {'gender': 'female', 'birthDate': '1990'},
              savedAt: 3,
              copy: true,
            ),
          ),
          SyncVersion(
            '4',
            at(11),
            patient({'gender': 'male', 'birthDate': '1990'}, savedAt: 9),
          ),
        ],
        const {},
      );
      expect(times[2].fields, {'gender': ms(3), 'birthDate': ms(9)});
      expect(times.last.fields, {'gender': ms(1), 'birthDate': ms(9)});
    });

    test('a delete is dated by its tombstone', () {
      final times = timesThrough(
        [
          SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
          SyncVersion('2', at(20), null),
        ],
        const {},
        tombstones: {
          '2': {'extension': localSaveExtensions(instant(4))},
        },
      );
      expect(times.last.deletedAt, ms(4));
    });

    test('a local save more than five minutes past its save here is 0', () {
      final times = timesThrough(
        [
          SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 16))
        ],
        const {},
      );
      expect(times.last.fields, {'gender': 0});
    });
  });

  group('what each version sent changed', () {
    final history = [
      SyncVersion(
        '1',
        at(10),
        patient({'gender': 'male', 'birthDate': '1990'}, savedAt: 2),
      ),
    ];
    final times = timesThrough(history, const {});
    Map<String, dynamic> sent(Map<String, dynamic> fields, int minutes) =>
        patient({
          ...fields,
          'meta': {'lastUpdated': instant(minutes)},
        });

    test(
        'the first is compared with the version it built on, at its save '
        'on the phone', () {
      final chain = upChain(
        history,
        times,
        [
          UpVersion(
            json: sent({'gender': 'female', 'birthDate': '1990'}, 30),
            changed: const {},
          ),
        ],
        base: '1',
        trusted: false,
      );
      final up = chain.single.up;
      expect(up.changed, {'gender': ms(30)});
      expect(up.replaced, {'gender': ms(2)});
      expect(up.createdAt, isNull);
    });

    test('each next one with the one before it', () {
      final chain = upChain(
        history,
        times,
        [
          UpVersion(
            json: sent({'gender': 'female', 'birthDate': '1990'}, 30),
            changed: const {},
          ),
          UpVersion(
            json: sent({'gender': 'female', 'birthDate': '1991'}, 31),
            changed: const {},
          ),
        ],
        base: '1',
        trusted: false,
      );
      expect(chain.last.up.changed, {'birthDate': ms(31)});
      expect(chain.last.up.replaced, {'birthDate': ms(2)});
    });

    test('one that changed nothing is left out', () {
      final chain = upChain(
        history,
        times,
        [
          UpVersion(
            json: sent({'gender': 'male', 'birthDate': '1990'}, 30),
            changed: const {},
          ),
        ],
        base: '1',
        trusted: false,
      );
      expect(chain, isEmpty);
    });

    test('with no base, the first made the record', () {
      final chain = upChain(
        const [],
        const [],
        [
          UpVersion(json: sent({'gender': 'male'}, 30), changed: const {}),
        ],
        base: null,
        trusted: false,
      );
      expect(chain.single.up.createdAt, ms(30));
      expect(chain.single.up.changed, {'gender': ms(30)});
    });

    test(
        'a base not held here leaves every field changed over a value of '
        'unknown time', () {
      final chain = upChain(
        history,
        times,
        [
          UpVersion(
            json: sent({'gender': 'male', 'birthDate': '1990'}, 30),
            changed: const {},
          ),
        ],
        base: '99',
        trusted: false,
      );
      final up = chain.single.up;
      expect(up.createdAt, isNull);
      expect(up.changed, {'gender': ms(30), 'birthDate': ms(30)});
      expect(up.replaced, isEmpty);
      // Each such field clashes with the value held.
      expect(up.clashesWith('gender', ms(2)), isTrue);
    });

    test("only a trusted server's copy is a copy, and not the one before", () {
      final copy = UpVersion(
        json: patient(
          {'gender': 'female', 'birthDate': '1990'},
          savedAt: 20,
          copy: true,
        ),
        changed: const {},
      );
      final next = UpVersion(
        json: patient({'gender': 'male', 'birthDate': '1991'}, savedAt: 21),
        changed: const {},
      );
      final fromServer = upChain(
        history,
        times,
        [copy, next],
        base: '1',
        trusted: true,
      );
      expect([for (final c in fromServer) c.copy], [true, false]);
      expect(fromServer.last.up.changed, {'birthDate': ms(21)});
      final fromPhone = upChain(
        history,
        times,
        [copy, next],
        base: '1',
        trusted: false,
      );
      expect([for (final c in fromPhone) c.copy], [false, false]);
    });

    test("a server's delete is dated where it was first made", () {
      final chain = upChain(
        history,
        times,
        [
          UpVersion(
            json: null,
            changed: const {},
            deletedAt: ms(40),
            deletedSavedAt: instant(12),
          ),
        ],
        base: '1',
        trusted: true,
      );
      expect(chain.single.up.deletedAt, ms(12));
      expect(chain.single.up.replaced, times.last.fields);
    });
  });

  test('a time one server took as 0 stays 0 above it (review 2026-12-20)', () {
    // A phone whose clock ran 50 minutes ahead: saved at 10 by the ground
    // server's clock, stamped 60. The ground keeps it as 0; the cloud, at
    // 120, must too, or the phone's value beats the cloud's real save at
    // 30.
    final stamps = planStamps(
      'Patient/p1',
      [
        UpVersion(
          json: patient({
            'gender': 'male',
            'meta': {'lastUpdated': instant(60)},
          }),
          changed: {'gender': ms(60)},
        ),
      ],
      const [],
      at(10),
      callerId: 'urn:uuid:00000000-0000-4000-8000-000000000001',
    );
    expect(msOf(stamps.single.savedAt), 0);
    final atGround = patient(
      {'gender': 'male'},
    );
    final groundVersion = withLocalSave(atGround, stamps.single.savedAt);
    final cloud = [
      SyncVersion('1', at(30), patient({'gender': 'female'}, savedAt: 30)),
    ];
    final chain = upChain(
      cloud,
      timesThrough(cloud, const {}),
      [UpVersion(json: groundVersion, changed: const {})],
      base: '1',
      trusted: true,
    );
    final up = chain.single.up.distrustingAfter(at(120));
    expect(up.changed, {'gender': 0});
    final d = decide(
      Held(cloud.last.json, timesThrough(cloud, const {}).last, exists: true),
      up,
    );
    expect(d.after.json?['gender'], 'female');
  });
}
