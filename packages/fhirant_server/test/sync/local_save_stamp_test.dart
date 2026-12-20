import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/upper_side.dart';
import 'package:test/test.dart';

/// When, and by whom, the main server or the cloud records each version it
/// writes for a sync was first saved (fhirant_db local_save.dart; Grey
/// 2026-12-19): only our servers set it.
void main() {
  final now = DateTime.now().toUtc();
  int ago(int minutes) =>
      now.subtract(Duration(minutes: minutes)).millisecondsSinceEpoch;
  String instant(int ms) =>
      DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

  // Replaced whole (not field by field), so an older edit loses whole.
  Map<String, dynamic> order(String status, {String? v, int? at}) => {
        'resourceType': 'MedicationRequest',
        'id': 'm1',
        if (v != null) 'meta': {'versionId': v, 'lastUpdated': instant(at!)},
        'status': status,
        'intent': 'order',
      };
  final held = [
    SyncVersion(
      '1',
      DateTime.fromMillisecondsSinceEpoch(ago(60), isUtc: true),
      order('draft', v: '1', at: ago(60)),
    ),
  ];
  const key = 'MedicationRequest/m1';

  test('a phone cannot set them: its own save time and the caller', () {
    final forged = withLocalSave(
      order('active', v: '2', at: ago(10)),
      '2001-01-01T00:00:00.000Z',
      savedBy: 'person-a',
    );
    final stamps = planStamps(
      key,
      [
        UpVersion(json: forged, changed: {'status': ago(10)}),
      ],
      held,
      now,
      callerId: 'nurse-b',
    );
    expect(stamps, [(savedAt: instant(ago(10)), savedBy: 'nurse-b')]);
  });

  test("a phone's delete: its time and the caller", () {
    final stamps = planStamps(
      key,
      [
        UpVersion(
          json: null,
          changed: const {},
          deletedAt: ago(5),
          deletedBy: 'person-a',
        ),
      ],
      held,
      now,
      callerId: 'nurse-b',
    );
    expect(stamps, [(savedAt: instant(ago(5)), savedBy: 'nurse-b')]);
  });

  test("a server's are kept as it sends them, a delete's too", () {
    final carried = withLocalSave(
      order('active', v: '7', at: ago(10)),
      instant(ago(30)),
      savedBy: 'person-a',
    );
    expect(
      planStamps(
        key,
        [
          UpVersion(json: carried, changed: {'status': ago(30)}),
        ],
        held,
        now,
        callerId: null,
        stampsTrusted: true,
      ),
      [(savedAt: instant(ago(30)), savedBy: 'person-a')],
    );
    expect(
      planStamps(
        key,
        [
          UpVersion(
            json: null,
            changed: const {},
            deletedAt: ago(5),
            deletedBy: 'person-a',
          ),
        ],
        held,
        now,
        callerId: null,
        stampsTrusted: true,
      ),
      [(savedAt: instant(ago(5)), savedBy: 'person-a')],
    );
  });

  test(
      'a version written again after an older one from the same call lost '
      'keeps its own save, not a same-numbered version here', () {
    // The phone's clock went back between its two saves: its version 3
    // wins, its version 4 is older and loses, then 3 is written again.
    final stamps = planStamps(
      key,
      [
        UpVersion(
          json: order('active', v: '3', at: ago(10)),
          changed: {'status': ago(10)},
        ),
        UpVersion(
          json: order('stopped', v: '4', at: ago(20)),
          changed: {'status': ago(20)},
        ),
      ],
      held,
      now,
      callerId: 'nurse-b',
      // Version 3 here was saved by someone else.
      saverIdOf: (v) => v == '3' ? 'doctor-here' : null,
    );
    final mine = (savedAt: instant(ago(10)), savedBy: 'nurse-b');
    expect(stamps, [
      mine,
      (savedAt: instant(ago(20)), savedBy: 'nurse-b'),
      mine,
    ]);
  });

  test("a delete written again after a losing edit keeps the delete's save",
      () {
    final stamps = planStamps(
      key,
      [
        UpVersion(json: null, changed: const {}, deletedAt: ago(10)),
        UpVersion(
          json: order('stopped', v: '4', at: ago(20)),
          changed: {'status': ago(20)},
        ),
      ],
      held,
      now,
      callerId: 'nurse-b',
      saverIdOf: (_) => 'doctor-here',
      deleterOf: (_) => (savedAt: instant(ago(40)), savedBy: 'doctor-here'),
    );
    final delete = (savedAt: instant(ago(10)), savedBy: 'nurse-b');
    expect(stamps, [
      delete,
      (savedAt: instant(ago(20)), savedBy: 'nurse-b'),
      delete,
    ]);
  });

  test('a delete held here, written again, keeps its deleter here', () {
    final deletedHere = [
      ...held,
      SyncVersion(
        '2',
        DateTime.fromMillisecondsSinceEpoch(ago(10), isUtc: true),
        null,
      ),
    ];
    final stamps = planStamps(
      key,
      [
        UpVersion(
          json: order('stopped', v: '4', at: ago(20)),
          changed: {'status': ago(20)},
        ),
      ],
      deletedHere,
      now,
      callerId: 'nurse-b',
      // The tombstone's own record of its delete, as first made.
      deleterOf: (v) =>
          v == '2' ? (savedAt: instant(ago(12)), savedBy: 'doctor-here') : null,
    );
    expect(stamps, [
      (savedAt: instant(ago(20)), savedBy: 'nurse-b'),
      (savedAt: instant(ago(12)), savedBy: 'doctor-here'),
    ]);
  });

  test('a caller that is no relaying server cannot set them either', () {
    final forged = withLocalSave(
      order('active', v: '2', at: ago(10)),
      '2001-01-01T00:00:00.000Z',
      savedBy: 'person-a',
    );
    expect(
      planStamps(
        key,
        [
          UpVersion(json: forged, changed: {'status': ago(10)}),
          UpVersion(
            json: null,
            changed: const {},
            deletedAt: ago(5),
            deletedBy: 'person-a',
            deletedSavedAt: '2001-01-01T00:00:00.000Z',
          ),
        ],
        held,
        now,
        callerId: null,
      ),
      [
        (savedAt: instant(ago(10)), savedBy: null),
        (savedAt: instant(ago(5)), savedBy: null),
      ],
    );
  });

  test(
      "a server's delete past the clock drift is kept as 0, so it stays 0 "
      'above', () {
    // A phone's clock ran ahead. Kept as the phone sent it, the time stopped
    // being past the drift by the time a server above settled it, and won
    // there (review 2026-12-20); kept as 0 (1970), every level takes it as
    // 0, as the old field-times table kept it. Who deleted it stays.
    final ahead = now.add(const Duration(hours: 1)).millisecondsSinceEpoch;
    expect(
      planStamps(
        key,
        [
          UpVersion(
            json: null,
            changed: const {},
            deletedAt: 0,
            deletedBy: 'person-a',
            deletedSavedAt: instant(ahead),
          ),
        ],
        held,
        now,
        callerId: null,
        stampsTrusted: true,
        // A time of 0 loses: the delete is written first, then the
        // record held.
      ).first,
      (savedAt: instant(0), savedBy: 'person-a'),
    );
  });

  test(
      'field by field: an edit that loses every field leaves the held '
      "record's own save on it", () {
    Map<String, dynamic> patient(String birthDate, String v, int at) => {
          'resourceType': 'Patient',
          'id': 'p1',
          'meta': {'versionId': v, 'lastUpdated': instant(at)},
          'birthDate': birthDate,
        };
    final stamps = planStamps(
      'Patient/p1',
      [
        UpVersion(
          json: patient('1980-01-01', '5', ago(30)),
          changed: {'birthDate': ago(30)},
        ),
      ],
      [
        SyncVersion(
          '1',
          DateTime.fromMillisecondsSinceEpoch(ago(10), isUtc: true),
          patient('1990-01-01', '1', ago(10)),
        ),
      ],
      now,
      callerId: 'nurse-b',
      saverIdOf: (v) => v == '1' ? 'doctor-here' : null,
    );
    expect(stamps, [
      (savedAt: instant(ago(30)), savedBy: 'nurse-b'),
      (savedAt: instant(ago(10)), savedBy: 'doctor-here'),
    ]);
  });
}
