import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/upper_side.dart';
import 'package:test/test.dart';

/// Which values the server above lists as lost when it settles one call.
void main() {
  final now = DateTime.now();
  final t = now.millisecondsSinceEpoch;
  Map<String, dynamic> pt(String birthDate) =>
      {'resourceType': 'Patient', 'id': 'p1', 'birthDate': birthDate};

  test(
      "a person's later save built on their own earlier one is taken "
      'whatever its time, and nothing is listed; with no base known, one '
      'that loses is listed (Grey 2026-12-20)', () {
    // Save 1 at +3 minutes (inside the drift allowed, so trusted); the
    // clock is then put right and save 2 is stamped a minute earlier.
    final clashes = planClashes(
      'Patient/p1',
      [
        UpVersion(
          json: pt('1991-01-01'),
          changed: {'birthDate': t + 180000},
          replaced: {'birthDate': t - 600000},
        ),
        UpVersion(
          json: pt('1992-02-02'),
          changed: {'birthDate': t + 60000},
          replaced: {'birthDate': t + 180000},
        ),
      ],
      [
        SyncVersion(
          '1',
          DateTime.fromMillisecondsSinceEpoch(t - 600000),
          pt('1990-01-01'),
        ),
      ],
      now,
      caller: 'Person on A',
      callerIsServer: false,
    );
    final c = clashes.single;
    expect((c.lost, c.kept), ('1992-02-02', '1991-01-01'));
    expect((c.belowBy, c.aboveBy), ('Person on A', 'Person on A'));
    expect(
      planClashes(
        'Patient/p1',
        [
          UpVersion(
            json: pt('1991-01-01'),
            changed: {'birthDate': t + 180000},
            replaced: {'birthDate': t - 600000},
          ),
          UpVersion(
            json: pt('1992-02-02'),
            changed: {'birthDate': t + 60000},
            replaced: {'birthDate': t + 180000},
          ),
        ],
        [
          SyncVersion(
            '1',
            DateTime.fromMillisecondsSinceEpoch(t - 600000),
            pt('1990-01-01'),
          ),
        ],
        now,
        caller: 'Person on A',
        callerIsServer: false,
        base: '1',
      ),
      isEmpty,
    );
  });

  test(
      "a server's version that its own later version replaced was settled "
      'below: not listed again', () {
    final clashes = planClashes(
      'Patient/p1',
      [
        UpVersion(
          json: pt('1991-01-01'),
          changed: {'birthDate': t - 300000},
          replaced: {'birthDate': t - 600000},
        ),
        UpVersion(
          json: pt('1992-02-02'),
          changed: {'birthDate': t - 200000},
          replaced: {'birthDate': t - 300000},
        ),
      ],
      [
        SyncVersion(
          '1',
          DateTime.fromMillisecondsSinceEpoch(t - 600000),
          pt('1990-01-01'),
        ),
        SyncVersion(
          '2',
          DateTime.fromMillisecondsSinceEpoch(t - 100000),
          pt('1993-03-03'),
        ),
      ],
      now,
      caller: null,
      callerIsServer: true,
    );
    // 1992 lost to the cloud's later 1993; 1991 lost below already.
    final c = clashes.single;
    expect((c.lost, c.kept), ('1992-02-02', '1993-03-03'));
  });

  test(
      'a value saved again at a time not trusted (0) is a new save: a loss '
      'is listed even though the same value was held at 0 before', () {
    final ahead = t + 3600000; // an hour fast: the time is set to 0
    final clashes = planClashes(
      'Patient/p1',
      [
        UpVersion(
          json: pt('1990-01-01'),
          changed: {'birthDate': ahead},
          replaced: {'birthDate': ahead - 5000},
        ),
      ],
      [
        SyncVersion(
          '1',
          DateTime.fromMillisecondsSinceEpoch(0),
          pt('1990-01-01'),
        ),
        SyncVersion(
          '2',
          DateTime.fromMillisecondsSinceEpoch(t - 1000),
          pt('1995-05-05'),
        ),
      ],
      now,
      caller: 'Person on A',
      callerIsServer: false,
    );
    final c = clashes.single;
    expect((c.lost, c.kept, c.belowAt), ('1990-01-01', '1995-05-05', 0));
  });

  test(
      'a delete held above and undone there, sent again with a value that '
      'lost to it below: neither is listed', () {
    final clashes = planClashes(
      'Patient/p1',
      [
        UpVersion(
          json: pt('1991-01-01'),
          changed: {'birthDate': t - 8500},
          replaced: {'birthDate': t - 9000},
        ),
        UpVersion(json: null, changed: const {}, deletedAt: t - 8000),
      ],
      [
        SyncVersion(
          '1',
          DateTime.fromMillisecondsSinceEpoch(t - 9000),
          pt('1990-01-01'),
        ),
        SyncVersion('2', DateTime.fromMillisecondsSinceEpoch(t - 8000), null),
        SyncVersion(
          '3',
          DateTime.fromMillisecondsSinceEpoch(t - 5000),
          pt('1990-01-01'),
        ),
      ],
      now,
      caller: null,
      callerIsServer: true,
    );
    expect([for (final c in clashes) c.wire], isEmpty);
  });
}
