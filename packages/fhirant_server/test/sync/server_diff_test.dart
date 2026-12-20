import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart'
    show DownVersion, downRequest;
import 'package:fhirant_server/src/sync/upper_side.dart';
import 'package:shelf/shelf.dart';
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
        tombstones: {
          '2': {'extension': localSaveExtensions(instant(4))},
        },
      );
      expect(times.last.deletedAt, ms(4));
    });

    test(
        'a save time ahead of this server is kept as the server that settled '
        'it kept it: this clock may run behind (PR 2b)', () {
      // The server that settled a version marks a time past its own clock
      // (_trusting); judged again here, a ground server whose clock runs
      // behind the cloud's would take the cloud's times as 0.
      final times = timesThrough(
        [
          SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 16)),
        ],
      );
      expect(times.last.fields, {'gender': ms(16)});
    });

    test(
        "a ground server's version the cloud kept after its own, and as a "
        'copy, gives the times the cloud has (PR 2b)', () {
      // Both set gender female: the ground at 5, the cloud at 3, before the
      // ground's arrived. The cloud kept the ground's as a copy and its own
      // again after it (gender at 3). The ground holds its own version,
      // then the cloud's history since: the times are the cloud's.
      final v0 = patient({'gender': 'male'}, savedAt: 1);
      final mine = patient({'gender': 'female'}, savedAt: 5);
      final theirs = patient(
        {
          'gender': 'female',
          'telecom': [
            {'system': 'phone', 'value': '1'},
          ],
        },
        savedAt: 3,
      );
      final cloud = [
        SyncVersion('1', at(10), v0),
        SyncVersion('2', at(11), theirs),
        SyncVersion(
          '3',
          at(12),
          withLocalSave(mine, instant(5), sentCopy: true),
        ),
        SyncVersion('4', at(12), theirs),
      ];
      final ground = [
        SyncVersion('1', at(10), v0),
        SyncVersion('2', at(12), mine),
        for (final v in cloud.skip(1))
          SyncVersion('${int.parse(v.versionId) + 1}', at(13), v.json),
      ];
      final above = timesThrough(cloud).last.fields;
      expect(above, {'gender': ms(3), 'telecom': ms(3)});
      expect(timesThrough(ground).last.fields, above);
    });

    test(
        'a held record written again after each of two copies stays the '
        'version before: the copies keep their times (review 2026-12-20)', () {
      final held = patient({'gender': 'male', 'birthDate': '1990'}, savedAt: 2);
      Map<String, dynamic> lost(int savedAt) => patient(
            {'gender': 'female', 'birthDate': '1990'},
            savedAt: savedAt,
            copy: true,
          );
      final one = timesThrough([
        SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
        SyncVersion('2', at(10), held),
        SyncVersion('3', at(11), lost(3)),
        SyncVersion('4', at(11), held),
      ]);
      final two = timesThrough([
        SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
        SyncVersion('2', at(10), held),
        SyncVersion('3', at(11), lost(3)),
        SyncVersion('4', at(11), held),
        SyncVersion('5', at(12), lost(4)),
        SyncVersion('6', at(12), held),
      ]);
      expect(two[2].fields, one[2].fields);
      expect(two.last.fields, {'gender': ms(1), 'birthDate': ms(2)});
    });

    group(
        "a ground server's own versions the cloud kept marked ahead of its "
        'clock count as 0 on the ground too (Grey 2026-12-20)', () {
      Map<String, dynamic> marked(Map<String, dynamic> json, int savedAt) =>
          withLocalSave(json, instant(savedAt), clockAhead: true);

      test('one new version', () {
        final v0 = patient({'gender': 'male'}, savedAt: 1);
        final female = patient({'gender': 'female'});
        final cloud = timesThrough([
          SyncVersion('1', at(10), v0),
          SyncVersion('2', at(11), marked(female, 30)),
        ]);
        final ground = timesThrough([
          SyncVersion('1', at(10), v0),
          SyncVersion('2', at(30), female),
          SyncVersion('3', at(31), marked(female, 30)),
        ]);
        expect(cloud.last.fields, {'gender': 0});
        expect(ground.last.fields, cloud.last.fields);
      });

      test('two saves before one sync', () {
        final a = patient({'gender': 'male'});
        final b = patient({'gender': 'male', 'birthDate': '1990'});
        final cloud = timesThrough([
          SyncVersion('1', at(40), marked(a, 30)),
          SyncVersion('2', at(41), marked(b, 31)),
        ]);
        final ground = timesThrough([
          SyncVersion('1', at(30), a),
          SyncVersion('2', at(31), b),
          SyncVersion('3', at(42), marked(a, 30)),
          SyncVersion('4', at(43), marked(b, 31)),
        ]);
        expect(cloud.last.fields, {'gender': 0, 'birthDate': 0});
        expect(ground.last.fields, cloud.last.fields);
      });

      test('the same content saved twice', () {
        final a = patient({'gender': 'male'});
        final cloud = timesThrough([
          SyncVersion('1', at(40), marked(a, 30)),
          SyncVersion('2', at(41), marked(a, 31)),
        ]);
        final ground = timesThrough([
          SyncVersion('1', at(30), a),
          SyncVersion('2', at(31), a),
          SyncVersion('3', at(42), marked(a, 30)),
          SyncVersion('4', at(43), marked(a, 31)),
        ]);
        expect(ground.last.fields, cloud.last.fields);
        expect(ground.last.fields, {'gender': 0});
      });

      test('a delete', () {
        final x = patient({'gender': 'male'}, savedAt: 1);
        final tombstones = {
          '2': {'extension': localSaveExtensions(instant(5))},
          '3': {'extension': localSaveExtensions(instant(5), clockAhead: true)},
        };
        final ground = timesThrough(
          [
            SyncVersion('1', at(10), x),
            SyncVersion('2', at(11), null),
            SyncVersion('3', at(12), null),
          ],
          tombstones: tombstones,
        );
        expect(ground.last.deletedAt, 0);
      });
    });

    test(
        'a marked version of other content, or saved at another time, does '
        'not re-date an earlier one (review 2026-12-20)', () {
      final a = timesThrough([
        SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
        SyncVersion(
          '2',
          at(11),
          patient({'gender': 'male', 'birthDate': '1990'}, savedAt: 2),
        ),
        SyncVersion(
          '3',
          at(12),
          withLocalSave(
            patient({'gender': 'male'}),
            instant(9),
            clockAhead: true,
          ),
        ),
        SyncVersion(
          '4',
          at(13),
          withLocalSave(
            patient({'gender': 'female'}),
            instant(1),
            clockAhead: true,
          ),
        ),
      ]);
      expect(a[0].fields, {'gender': ms(1)});
      expect(a[1].fields, {'gender': ms(1), 'birthDate': ms(2)});
      final x = patient({'gender': 'male'}, savedAt: 1);
      final b = timesThrough(
        [
          SyncVersion('1', at(10), x),
          SyncVersion('2', at(11), null),
          SyncVersion('3', at(12), patient({'gender': 'male'}, savedAt: 9)),
          SyncVersion('4', at(13), null),
        ],
        tombstones: {
          '2': {'extension': localSaveExtensions(instant(5))},
          '4': {'extension': localSaveExtensions(instant(7), clockAhead: true)},
        },
      );
      expect(b[2].fields, {'gender': ms(9)});
      expect(b[3].deletedAt, 0);
    });

    test(
        'a value set again by a later save is not the same version: its '
        'time is the later one', () {
      final times = timesThrough([
        SyncVersion('1', at(10), patient({'gender': 'male'}, savedAt: 1)),
        SyncVersion('2', at(10), patient({'gender': 'female'}, savedAt: 2)),
        SyncVersion('3', at(10), patient({'gender': 'male'}, savedAt: 3)),
      ]);
      expect(times.last.fields, {'gender': ms(3)});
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
    final times = timesThrough(history);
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

  test(
      'a time one server marked ahead of its clock stays 0 above it '
      '(review 2026-12-20; Grey 2026-12-20)', () {
    // A phone whose clock ran 50 minutes ahead: saved at 10 by the ground
    // server's clock, stamped 60. The ground keeps 60, marked ahead; the
    // cloud, at 120, must take it as 0 too, or the phone's value beats the
    // cloud's real save at 30.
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
    expect(stamps.single.savedAt, instant(60));
    expect(stamps.single.clockAhead, isTrue);
    final atGround = patient(
      {'gender': 'male'},
    );
    final groundVersion = withLocalSave(
      atGround,
      stamps.single.savedAt,
      clockAhead: stamps.single.clockAhead,
    );
    final cloud = [
      SyncVersion('1', at(30), patient({'gender': 'female'}, savedAt: 30)),
    ];
    final chain = upChain(
      cloud,
      timesThrough(cloud),
      [UpVersion(json: groundVersion, changed: const {})],
      base: '1',
      trusted: true,
    );
    final up = chain.single.up.distrustingAfter(at(120));
    expect(up.changed, {'gender': 0});
    final d = decide(
      Held(cloud.last.json, timesThrough(cloud).last, exists: true),
      up,
    );
    expect(d.after.json?['gender'], 'female');
  });

  group('what a server writes of the history taken down (PR 2b)', () {
    DownVersion above(String id, Map<String, dynamic>? json) => (
          versionId: id,
          json: json,
          deletedBy: null,
          deletedSavedAt: json == null ? instant(9) : null,
          deletedClockAhead: false,
          sentCopy: false,
        );
    final mine = patient({'gender': 'male'}, savedAt: 2);
    final theirs = patient({'gender': 'female'}, savedAt: 3);

    test('its own versions at the start are not written again', () {
      expect(
        notHeldHere(
          [above('7', mine), above('8', theirs)],
          [SyncVersion('1', at(2), mine)],
          const {},
        ).map((v) => v.versionId),
        ['8'],
      );
    });

    test(
        'when it holds them all but the record here moved on, the newest '
        'above is written again', () {
      expect(
        notHeldHere(
          [above('7', mine)],
          [SyncVersion('1', at(2), mine), SyncVersion('2', at(4), theirs)],
          const {},
        ).map((v) => v.versionId),
        ['7'],
      );
    });

    test(
        'a delete of a record deleted here by then is written: a second '
        'tombstone', () {
      expect(
        notHeldHere(
          [above('7', null), above('8', null), above('9', theirs)],
          [SyncVersion('1', at(2), mine)],
          const {},
        ).map((v) => v.versionId),
        ['7', '8', '9'],
      );
    });
  });

  test("a person's phone may not take a record's history", () async {
    final db = FhirAntDb(NativeDatabase.memory());
    addTearDown(db.close);
    final request = Request(
      'POST',
      Uri.parse(r'http://localhost/$sync-down'),
      body: jsonEncode(
        downRequest(const [], history: {'Patient/p1': null}),
      ),
      context: {
        'auth_user': {
          'person_id': 'urn:uuid:00000000-0000-4000-8000-000000000001',
        },
      },
    );
    final r = await syncDownHandler(
      request,
      db: db,
      router: (_) => throw StateError('not reached'),
    );
    expect(r.statusCode, 400);
    expect(await r.readAsString(), contains('newest version'));
  });
}
