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

  group('a note (Grey 2026-12-30)', () {
    const reasonUrl =
        'http://hl7.org/fhir/StructureDefinition/event-statusReason';
    Map<String, dynamic> note(
      String docStatus,
      String words, {
      String? reason,
    }) =>
        {
          'resourceType': 'DocumentReference',
          'id': 'n',
          if (reason != null)
            'extension': [
              {
                'url': reasonUrl,
                'valueCodeableConcept': {'text': reason},
              },
            ],
          'status':
              docStatus == 'entered-in-error' ? 'entered-in-error' : 'current',
          'docStatus': docStatus,
          'author': [
            {'reference': 'Practitioner/a'},
          ],
          if (docStatus != 'preliminary')
            'authenticator': {'reference': 'Practitioner/a'},
          'content': [
            {
              'attachment': {'contentType': 'text/plain', 'data': words},
            },
          ],
        };
    SyncVersion at(String id, int ms, Map<String, dynamic>? json) =>
        SyncVersion(id, DateTime.fromMillisecondsSinceEpoch(ms), json);
    final draft = note('preliminary', 'RA==');
    final signed = note('final', 'RA==');
    Map<String, int> all(Map<String, dynamic> json, int ms) => {
          for (final f in json.keys)
            if (f != 'resourceType' && f != 'id') f: ms,
        };

    test(
        'a delete that loses to a signed note is written nowhere, and the '
        'lower side builds on what it did before', () {
      final p = planNote(
        'DocumentReference/n',
        [UpVersion(json: null, changed: const {}, deletedAt: t - 1000)],
        [at('1', t - 9000, draft), at('2', t - 5000, signed)],
        now,
        callerIsServer: false,
        base: '1',
      );
      expect(p.writes, isEmpty);
      expect(p.sentAsBefore, '1');
      expect(p.clashes.single.field, '(deleted)');
    });

    test(
        'each version sent is asked about as a change to the one it was '
        'made from; what stood, written again, is not asked about', () {
      // A draft edit made on the draft, after it was signed here: it
      // loses, is kept as sent, and the signed note is written again.
      final edit = note('preliminary', 'RTI=');
      final p = planNote(
        'DocumentReference/n',
        [
          UpVersion(json: edit, changed: {'content': t - 1000})
        ],
        [at('1', t - 9000, draft), at('2', t - 5000, signed)],
        now,
        callerIsServer: false,
        base: '1',
      );
      expect(p.writes, [edit, signed]);
      expect(p.copies, [true, false]);
      expect(p.judges[0]!.unjudged, isFalse);
      expect(p.judges[0]!.base, draft);
      // Kept as history: not asked whether it may stand.
      expect(p.judges[0]!.standsOver, isNull);
      expect(p.judges[1]!.unjudged, isTrue);
    });

    test(
        'a version that is to stand is also asked about as its sender\'s '
        'to write over the note held (review 2026-12-30)', () {
      final edit = note('preliminary', 'RTI=');
      final later = note('preliminary', 'RTM=');
      final p = planNote(
        'DocumentReference/n',
        [
          UpVersion(json: later, changed: {'content': t - 1000})
        ],
        [at('1', t - 9000, draft), at('2', t - 5000, edit)],
        now,
        callerIsServer: false,
        base: '1',
      );
      expect(p.writes.last, later);
      expect(p.judges.last!.base, draft);
      expect(p.judges.last!.standsOver, edit);
      expect(p.judges.last!.relayed, isFalse);
    });

    test(
        'a note sent with no base is asked about as a new note, though '
        'one is held (review 2026-12-30: its first answer was lost)', () {
      final p = planNote(
        'DocumentReference/n',
        [UpVersion(json: draft, changed: all(draft, t - 9000))],
        [at('1', t - 9000, draft), at('2', t - 5000, signed)],
        now,
        callerIsServer: false,
      );
      // It loses to the signed note, and is kept as sent.
      expect(p.writes, [draft, signed]);
      expect(p.judges[0]!.unjudged, isFalse);
      expect(p.judges[0]!.base, isNull);
    });

    test(
        "of a trusted server's versions only the note as they leave it "
        'is asked about, as a copy is, against the note held before '
        '(review 2026-12-30)', () {
      final first = note('amended', 'RTI=', reason: 'typo');
      final second = note('amended', 'RTM=', reason: 'typo');
      final p = planNote(
        'DocumentReference/n',
        [
          UpVersion(json: first, changed: all(first, t - 3000)),
          UpVersion(json: second, changed: all(second, t - 1000)),
        ],
        [at('1', t - 9000, signed)],
        now,
        callerIsServer: true,
        base: '1',
      );
      expect(p.writes, [first, second]);
      expect(p.judges[0]!.unjudged, isTrue);
      expect(p.judges[1]!.relayed, isTrue);
      expect(p.judges[1]!.base, signed);
    });

    test(
        'a version whose base is no version here is asked about as a '
        'change to what was held before it', () {
      final amended = note('amended', 'RTI=', reason: 'typo');
      final p = planNote(
        'DocumentReference/n',
        [UpVersion(json: amended, changed: all(amended, t - 1000))],
        [at('1', t - 9000, draft), at('2', t - 5000, signed)],
        now,
        callerIsServer: false,
        base: 'not-here',
      );
      expect(p.writes.last, amended);
      expect(p.judges.last!.unjudged, isFalse);
      expect(p.judges.last!.base, signed);
    });

    test(
        "a server's copy that ends what it sent is followed by what is "
        'held, neither asked about', () {
      final lost = note('preliminary', 'RTI=');
      final p = planNote(
        'DocumentReference/n',
        [
          UpVersion(json: lost, changed: {'content': t - 1000})
        ],
        [at('1', t - 9000, draft), at('2', t - 5000, signed)],
        now,
        callerIsServer: true,
        base: '2',
        copies: [true],
      );
      expect(p.writes, [lost, signed]);
      expect(p.copies, [true, false]);
      expect([for (final j in p.judges) j!.unjudged], [true, true]);
    });

    test(
        "a server's withdrawal that loses here is listed, though a save "
        'that lost to it below was made later (review 2026-12-30)', () {
      // Below: withdrawn at -3 s; an amendment made at -1 s lost to it
      // and is its copy. Here the note was withdrawn for another reason.
      final below = note('entered-in-error', 'RA==', reason: 'wrong visit');
      final amended = note('amended', 'RTI=', reason: 'typo');
      final here = note('entered-in-error', 'RA==', reason: 'wrong patient');
      final p = planNote(
        'DocumentReference/n',
        [
          UpVersion(
            json: below,
            changed: {
              'status': t - 3000,
              'docStatus': t - 3000,
              'extension': t - 3000,
            },
          ),
          UpVersion(
            json: amended,
            changed: {
              'docStatus': t - 1000,
              'extension': t - 1000,
              'content': t - 1000,
            },
          ),
        ],
        [at('1', t - 9000, signed), at('2', t - 5000, here)],
        now,
        callerIsServer: true,
        base: '1',
        copies: [false, true],
      );
      expect(p.writes.last, here);
      expect(
        [for (final c in p.clashes) (c.field, c.keptFromBelow)],
        contains(('extension', false)),
      );
    });
  });
}
