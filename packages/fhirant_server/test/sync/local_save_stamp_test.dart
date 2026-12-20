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

  test('a phone\'s delete: its time and the caller', () {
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

  test('a server\'s are kept as it sends them, a delete\'s too', () {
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

  test('a delete written again after a losing edit keeps the delete\'s save',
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
      deleterOf: (_) => 'doctor-here',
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
      deleterOf: (v) => v == '2' ? 'doctor-here' : null,
    );
    expect(stamps, [
      (savedAt: instant(ago(20)), savedBy: 'nurse-b'),
      (savedAt: instant(ago(10)), savedBy: 'doctor-here'),
    ]);
  });
}
