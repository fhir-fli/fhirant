import 'dart:convert';

import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:test/test.dart';

/// The level above settles each version sent up to it (Grey 2026-12-15):
/// newest save wins, field by field for Patient, Practitioner, Organization
/// and Location, whole for every other type; a delete against an edit, the
/// later wins; what loses goes into the history first (HIPAA R18).
void main() {
  Map<String, dynamic> patient(Map<String, dynamic> fields) =>
      {'resourceType': 'Patient', 'id': 'p1', ...fields};
  Map<String, dynamic> order(Map<String, dynamic> fields) => {
        'resourceType': 'MedicationRequest',
        'id': 'm1',
        'status': 'active',
        'intent': 'order',
        ...fields,
      };
  Held held(
    Map<String, dynamic>? json,
    Map<String, int> times, {
    int? deletedAt,
  }) =>
      Held(json, RecordTimes(times, deletedAt: deletedAt), exists: true);

  group('field by field (Patient)', () {
    final base = patient({'gender': 'female', 'birthDate': '1990-01-01'});
    final heldBase = held(base, {'gender': 10, 'birthDate': 10});

    test('a field changed only below is taken', () {
      final d = decide(
        heldBase,
        UpVersion(
          json: patient({'gender': 'female', 'birthDate': '1991-01-01'}),
          changed: {'birthDate': 20},
          // Below changed the value it had from above (time 10): no clash.
          replaced: {'birthDate': 10},
        ),
      );
      expect(d.writes, hasLength(1));
      expect(d.after.json!['birthDate'], '1991-01-01');
      expect(d.after.times.fields['birthDate'], 20);
      expect(d.clashes, isEmpty);
    });

    test('different fields changed above and below: both kept', () {
      // Above, the phone number at 15; below, the address at 20, on a copy
      // that never saw the phone number.
      final above = patient({
        'gender': 'female',
        'birthDate': '1990-01-01',
        'telecom': [
          {'value': '0772 000 111'},
        ],
      });
      final d = decide(
        held(above, {'gender': 10, 'birthDate': 10, 'telecom': 15}),
        UpVersion(
          json: patient({
            'gender': 'female',
            'birthDate': '1990-01-01',
            'address': [
              {'city': 'Gulu'},
            ],
          }),
          changed: {'address': 20},
        ),
      );
      expect(d.after.json!['telecom'], [
        {'value': '0772 000 111'},
      ]);
      expect(d.after.json!['address'], [
        {'city': 'Gulu'},
      ]);
      expect(d.writes, hasLength(1));
    });

    test('the same field, later below: below wins', () {
      final d = decide(
        held(patient({'birthDate': '1992-02-02'}), {'birthDate': 15}),
        UpVersion(
          json: patient({'birthDate': '1991-01-01'}),
          changed: {'birthDate': 20},
          // Changed above (15) since below had it (10): a clash.
          replaced: {'birthDate': 10},
        ),
      );
      expect(d.after.json!['birthDate'], '1991-01-01');
      expect(
        [for (final c in d.clashes) c.wire],
        ['birthDate: kept from below'],
      );
      // What the review list shows: both values and when each was saved.
      final c = d.clashes.single;
      expect(c.field, 'birthDate');
      expect(c.keptFromBelow, isTrue);
      expect(c.below, '1991-01-01');
      expect(c.above, '1992-02-02');
      expect(c.belowAt, 20);
      expect(c.aboveAt, 15);
    });

    test(
        'the same field, earlier below: above wins, and the lost value is '
        'written to the history first', () {
      final d = decide(
        held(patient({'birthDate': '1992-02-02'}), {'birthDate': 25}),
        UpVersion(
          json: patient({'birthDate': '1991-01-01'}),
          changed: {'birthDate': 20},
        ),
      );
      expect(d.after.json!['birthDate'], '1992-02-02');
      expect([
        for (final w in d.writes) w.json!['birthDate'],
      ], [
        '1991-01-01',
        '1992-02-02',
      ]);
      expect([for (final c in d.clashes) c.wire], ['birthDate: kept here']);
      final c = d.clashes.single;
      expect(c.keptFromBelow, isFalse);
      expect(c.below, '1991-01-01');
      expect(c.above, '1992-02-02');
      expect(c.belowAt, 20);
      expect(c.aboveAt, 25);
    });

    test('an equal time keeps the value above', () {
      final d = decide(
        held(patient({'birthDate': '1992-02-02'}), {'birthDate': 20}),
        UpVersion(
          json: patient({'birthDate': '1991-01-01'}),
          changed: {'birthDate': 20},
        ),
      );
      expect(d.after.json!['birthDate'], '1992-02-02');
    });

    test('a field removed below, later, is removed', () {
      final d = decide(
        heldBase,
        UpVersion(
          json: patient({'gender': 'female'}),
          changed: {'birthDate': 20},
        ),
      );
      expect(d.after.json!.containsKey('birthDate'), isFalse);
      expect(d.after.times.fields['birthDate'], 20);
    });

    test('a version that changed nothing writes nothing', () {
      final d = decide(heldBase, UpVersion(json: base, changed: const {}));
      expect(d.writes, isEmpty);
      expect(identical(d.after, heldBase), isTrue);
    });
  });

  group('whole (MedicationRequest)', () {
    const amoxicillin = {'text': 'amoxicillin 500 mg capsule'};
    const azithromycin = {'text': 'azithromycin 250 mg tablet'};
    const once = [
      {'text': '1 capsule three times a day'},
    ];
    const twice = [
      {'text': '2 capsules three times a day'},
    ];

    test(
        'drug changed above, dose below later: the later whole order, never '
        'a mix', () {
      final d = decide(
        held(
          order({
            'medicationCodeableConcept': azithromycin,
            'dosageInstruction': once,
          }),
          {'medicationCodeableConcept': 15, 'dosageInstruction': 10},
        ),
        UpVersion(
          json: order({
            'medicationCodeableConcept': amoxicillin,
            'dosageInstruction': twice,
          }),
          changed: {'dosageInstruction': 20},
        ),
      );
      expect(d.after.json!['medicationCodeableConcept'], amoxicillin);
      expect(d.after.json!['dosageInstruction'], twice);
    });

    test('dose below earlier: the order above, whole; below into history', () {
      final above = order({
        'medicationCodeableConcept': azithromycin,
        'dosageInstruction': once,
      });
      final d = decide(
        held(above, {'medicationCodeableConcept': 25, 'dosageInstruction': 10}),
        UpVersion(
          json: order({
            'medicationCodeableConcept': amoxicillin,
            'dosageInstruction': twice,
          }),
          changed: {'dosageInstruction': 20},
        ),
      );
      expect(d.after.json, above);
      expect(d.writes, hasLength(2));
      expect(d.writes.first.json!['dosageInstruction'], twice);
      expect(d.writes.last.json, above);
      // The dose below lost: the review list shows both doses.
      final c = d.clashes.single;
      expect(c.wire, 'dosageInstruction: kept here');
      expect(c.below, twice);
      expect(c.above, once);
      expect(c.belowAt, 20);
      expect(c.aboveAt, 10);
    });
  });

  test(
      'whole, below later: a field changed above that below never saw is '
      'lost, and listed', () {
    // B changed the note above (20); A, on a copy from before it, changed
    // only the status (30). A's whole record wins: B's note is lost.
    Map<String, dynamic> cond(String status, String note) => {
          'resourceType': 'Condition',
          'id': 'c1',
          'clinicalStatus': {'text': status},
          'note': [
            {'text': note},
          ],
        };
    final d = decide(
      held(cond('active', 'B: allergic to penicillin'), {
        'clinicalStatus': 10,
        'note': 20,
      }),
      UpVersion(
        json: cond('remission', 'first note'),
        changed: {'clinicalStatus': 30},
        replaced: {'clinicalStatus': 10},
      ),
    );
    expect(d.after.json!['clinicalStatus'], {'text': 'remission'});
    final c = d.clashes.single;
    expect(c.wire, 'note: kept from below');
    expect(c.lost, [
      {'text': 'B: allergic to penicillin'},
    ]);
    expect(c.kept, [
      {'text': 'first note'},
    ]);
    expect((c.belowAt, c.aboveAt), (null, 20));
  });

  group('deletes', () {
    final p = patient({'gender': 'female'});

    test('a delete below later than every change above deletes it', () {
      final d = decide(
        held(p, {'gender': 10}),
        const UpVersion(json: null, changed: {}, deletedAt: 20),
      );
      expect(d.after.present, isFalse);
      expect(d.writes.single.json, isNull);
      expect(d.after.times.deletedAt, 20);
    });

    test(
        'a delete below that wins over an edit above it never saw lists the '
        'values it removes', () {
      // Both had gender female (10). Above, B set birthDate (30); below,
      // D deleted the record at 40 never having seen it.
      final d = decide(
        held(
          patient({'gender': 'female', 'birthDate': '1995-05-05'}),
          {'gender': 10, 'birthDate': 30},
        ),
        const UpVersion(
          json: null,
          changed: {},
          deletedAt: 40,
          replaced: {'gender': 10},
        ),
      );
      expect(d.after.present, isFalse);
      final c = d.clashes.single;
      expect(c.wire, '(deleted): kept from below');
      expect(c.below, 'deleted');
      expect(c.above, {'birthDate': '1995-05-05'});
      expect((c.belowAt, c.aboveAt), (40, 30));
    });

    test('a delete below of what it had seen lists nothing', () {
      final d = decide(
        held(p, {'gender': 10}),
        const UpVersion(
          json: null,
          changed: {},
          deletedAt: 20,
          replaced: {'gender': 10},
        ),
      );
      expect(d.after.present, isFalse);
      expect(d.clashes, isEmpty);
    });

    test('an edit above later than the delete below keeps the record', () {
      final d = decide(
        held(p, {'gender': 30}),
        const UpVersion(json: null, changed: {}, deletedAt: 20),
      );
      expect(d.after.json, p);
      expect([for (final w in d.writes) w.json], [null, p]);
      final c = d.clashes.single;
      expect(c.wire, '(deleted): kept here');
      expect((c.below, c.above), ('deleted', 'edited'));
      expect((c.belowAt, c.aboveAt), (20, 30));
    });

    test('an edit below later than the delete above brings it back', () {
      final d = decide(
        held(null, {'gender': 10}, deletedAt: 15),
        UpVersion(json: patient({'gender': 'male'}), changed: {'gender': 20}),
      );
      expect(d.after.json!['gender'], 'male');
      final c = d.clashes.single;
      expect(c.wire, '(deleted): kept from below');
      expect((c.below, c.above), ('edited', 'deleted'));
      expect((c.belowAt, c.aboveAt), (20, 15));
    });

    test(
        'an edit below earlier than the delete above: deleted, the edit in '
        'the history', () {
      final d = decide(
        held(null, {'gender': 10}, deletedAt: 25),
        UpVersion(json: patient({'gender': 'male'}), changed: {'gender': 20}),
      );
      expect(d.after.present, isFalse);
      expect([for (final w in d.writes) w.json?['gender']], ['male', null]);
      final c = d.clashes.single;
      expect(c.wire, '(deleted): kept here');
      expect((c.below, c.above), ('edited', 'deleted'));
      expect((c.belowAt, c.aboveAt), (20, 25));
    });

    test('a delete of what is not held writes nothing', () {
      final d = decide(
        Held.nothing,
        const UpVersion(json: null, changed: {}, deletedAt: 20),
      );
      expect(d.writes, isEmpty);
    });
  });

  test('a record new below is written as sent', () {
    final p = patient({'gender': 'female'});
    final d = decide(Held.nothing, UpVersion(json: p, changed: {'gender': 5}));
    expect(d.writes.single.json, p);
    expect(d.after.times.fields, {'gender': 5});
  });

  group('a record with no field but its id', () {
    // Measured 2026-12-15: `Patient/{id}` with nothing else changed no
    // field, so it never went up (server_sync_test, 'a first sync takes one
    // call each way'). Its making is a save of its own.
    final bare = patient({});

    test('new below, is written', () {
      final d = decide(
        Held.nothing,
        UpVersion(json: bare, changed: const {}, createdAt: 5),
      );
      expect(d.writes.single.json, bare);
    });

    test('made again below after a delete above, later, comes back', () {
      final d = decide(
        held(null, const {}, deletedAt: 10),
        UpVersion(json: bare, changed: const {}, createdAt: 20),
      );
      expect(d.writes.last.json, bare);
      expect(d.after.present, isTrue);
    });

    test('made again below before a delete above, the delete stands', () {
      final d = decide(
        held(null, const {}, deletedAt: 30),
        UpVersion(json: bare, changed: const {}, createdAt: 20),
      );
      expect(d.after.present, isFalse);
    });

    test('already held above, writes nothing', () {
      final d = decide(
        held(patient({'gender': 'male'}), {'gender': 10}),
        UpVersion(json: bare, changed: const {}, createdAt: 20),
      );
      expect(d.writes, isEmpty);
    });
  });

  // Grey 2026-12-20: a change built on what is held, with nothing changed
  // above since the lower side's base ([changedAbove] lacks it), is no
  // clash, and applies whatever its time; a time of 0 (a clock ahead)
  // decides only a real clash. Measured: a later save at 0 tied with the
  // earlier one at 0 and lost.
  group('no clash applies whatever its time', () {
    test('field by field: a tie at 0 is taken when nothing changed above', () {
      final h = held(patient({'gender': 'male'}), {'gender': 0});
      final up = UpVersion(
        json: patient({'gender': 'female'}),
        changed: {'gender': 0},
        replaced: {'gender': 0},
      );
      final d = decide(h, up, changedAbove: const {});
      expect(d.after.json!['gender'], 'female');
      expect(d.after.times.fields['gender'], 0);
      expect(d.clashes, isEmpty);
      // Changed above since: a real clash, the time decides (held stays).
      final c = decide(h, up, changedAbove: const {'gender'});
      expect(c.after.json!['gender'], 'male');
      expect(c.clashes.single.field, 'gender');
      // Not known (no base): the time decides, as before.
      expect(decide(h, up).after.json!['gender'], 'male');
    });

    test('field by field: an earlier time is taken when nothing changed above',
        () {
      // A phone clock set back: its new value at 5 over the held one at 10
      // it had itself.
      final d = decide(
        held(patient({'gender': 'male'}), {'gender': 10}),
        UpVersion(
          json: patient({'gender': 'female'}),
          changed: {'gender': 5},
          replaced: {'gender': 10},
        ),
        changedAbove: const {'birthDate'},
      );
      expect(d.after.json!['gender'], 'female');
      expect(d.clashes, isEmpty);
    });

    test('whole: a tie at 0 is taken when nothing changed above', () {
      final h = held(order({'priority': 'routine'}), {'priority': 0});
      final up = UpVersion(
        json: order({'priority': 'urgent'}),
        changed: {'priority': 0},
        replaced: {'priority': 0},
      );
      final d = decide(h, up, changedAbove: const {});
      expect(d.after.json!['priority'], 'urgent');
      expect(d.clashes, isEmpty);
      expect(
        decide(h, up, changedAbove: const {'status'}).after.json!['priority'],
        'routine',
      );
    });

    test('a delete at 0 deletes when nothing changed above', () {
      final h = held(patient({'gender': 'male'}), {'gender': 0});
      const up = UpVersion(
        json: null,
        changed: {},
        deletedAt: 0,
        replaced: {'gender': 0},
      );
      final d = decide(h, up, changedAbove: const {});
      expect(d.after.json, isNull);
      expect(d.after.times.deletedAt, 0);
      expect(d.clashes, isEmpty);
      expect(
        decide(h, up, changedAbove: const {'gender'}).after.json,
        isNotNull,
      );
    });

    test('made again after a delete it had seen, at 0', () {
      final h = Held(
        null,
        const RecordTimes({'gender': 0}, deletedAt: 0),
        exists: true,
      );
      final up = UpVersion(
        json: patient({'gender': 'female'}),
        changed: {'gender': 0},
        createdAt: 0,
      );
      final d = decide(h, up, changedAbove: const {});
      expect(d.after.json!['gender'], 'female');
      expect(d.clashes, isEmpty);
      expect(
        decide(h, up, changedAbove: const {'(deleted)'}).after.json,
        isNull,
      );
    });
  });

  group('a clock more than 5 minutes ahead', () {
    final now = DateTime.utc(2026, 12, 15, 12);
    final ahead = now.add(const Duration(minutes: 6)).millisecondsSinceEpoch;
    final justAhead =
        now.add(const Duration(minutes: 4)).millisecondsSinceEpoch;

    test('wins no clash', () {
      final d = decide(
        held(patient({'birthDate': '1992-02-02'}), {'birthDate': 1}),
        UpVersion(
          json: patient({'birthDate': '1991-01-01'}),
          changed: {'birthDate': ahead},
        ).distrustingAfter(now),
      );
      expect(d.after.json!['birthDate'], '1992-02-02');
    });

    test('still reaches a store that does not have the record', () {
      final d = decide(
        Held.nothing,
        UpVersion(
          json: patient({'birthDate': '1991-01-01'}),
          changed: {'birthDate': ahead},
        ).distrustingAfter(now),
      );
      expect(d.after.json!['birthDate'], '1991-01-01');
      expect(d.after.times.fields['birthDate'], 0);
    });

    test('within 5 minutes is believed', () {
      final v = UpVersion(
        json: patient({'birthDate': '1991-01-01'}),
        changed: {'birthDate': justAhead},
      ).distrustingAfter(now);
      expect(v.changed['birthDate'], justAhead);
    });
  });

  group('field times', () {
    SyncVersion v(String id, int at, Map<String, dynamic>? json) =>
        SyncVersion(id, DateTime.fromMillisecondsSinceEpoch(at), json);

    test('a version with no row: changed fields at its own save time', () {
      final times = timesThrough(
        [
          v('1', 10, patient({'gender': 'female', 'birthDate': '1990-01-01'})),
          v('2', 20, patient({'gender': 'male', 'birthDate': '1990-01-01'})),
          v('3', 30, null),
          v('4', 40, patient({'gender': 'male'})),
        ],
      );
      expect(times[0].fields, {'gender': 10, 'birthDate': 10});
      expect(times[1].fields, {'gender': 20, 'birthDate': 10});
      expect(times[2].deletedAt, 30);
      expect(times[3].fields, {'gender': 40, 'birthDate': 10});
      expect(changedTimes(times[0], times[1]), {'gender': 20});
    });
  });

  group(
      'a note is settled by how it stands before its save time '
      '(Grey 2026-12-30)', () {
    const reasonUrl =
        'http://hl7.org/fhir/StructureDefinition/event-statusReason';
    Map<String, dynamic> note(
      String docStatus,
      String words, {
      String? signer = 'a',
      String? reason,
      List<String> authors = const ['a', 'b'],
      String patient = 'p1',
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
          'subject': {'reference': 'Patient/$patient'},
          'author': [
            for (final a in authors) {'reference': 'Practitioner/$a'},
          ],
          if (signer != null)
            'authenticator': {'reference': 'Practitioner/$signer'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        };
    // [up] saved at [at] against [above] saved at 50, both changed since
    // the lower side had the note: which one stands.
    String stands(
      Map<String, dynamic> above,
      Map<String, dynamic> up, {
      required int at,
    }) {
      final fields = {
        for (final name in {...above.keys, ...up.keys})
          if (!sameJson(above[name], up[name])) name,
      };
      final d = decide(
        held(above, {for (final f in above.keys) f: 50}),
        UpVersion(json: up, changed: {for (final f in fields) f: at}),
        changedAbove: fields,
      );
      final kept = sameJson(d.after.json, up) ? 'sent' : 'held';
      // What lost is written before what stands, or is what stood.
      expect(d.clashes, isNotEmpty);
      expect(d.writes.last.json, kept == 'sent' ? up : above);
      return kept;
    }

    final draft = note('preliminary', 'D', signer: null);
    final signed = note('final', 'S');
    final withdrawn = note('entered-in-error', 'S', reason: 'wrong patient');

    test('a signed note stands over a later draft, and a later signing', () {
      expect(stands(signed, note('preliminary', 'D2', signer: null), at: 90),
          'held');
      expect(stands(signed, note('final', 'S2'), at: 90), 'held');
    });

    test('a signed note sent stands over a later draft held', () {
      expect(stands(draft, signed, at: 10), 'sent');
    });

    test("its signer's amendment is settled by its save time", () {
      final amended = note('amended', 'A', reason: 'typo');
      expect(stands(signed, amended, at: 90), 'sent');
      expect(stands(signed, amended, at: 10), 'held');
    });

    test('an amendment that is not of the note held loses, whatever its time',
        () {
      for (final other in [
        note('amended', 'A', reason: 'typo', signer: 'b'),
        note('amended', 'A', reason: 'typo', authors: ['a']),
        note('amended', 'A', reason: 'typo', patient: 'p2'),
        note('amended', 'A'),
        {...note('amended', 'A', reason: 'typo'), 'status': 'superseded'},
      ]) {
        expect(stands(signed, other, at: 90), 'held', reason: '$other');
      }
    });

    test('a withdrawn note stands over anything later', () {
      for (final later in [
        note('amended', 'A', reason: 'typo'),
        note('entered-in-error', 'S', reason: 'wrong visit'),
        note('preliminary', 'D2', signer: null),
      ]) {
        expect(stands(withdrawn, later, at: 90), 'held', reason: '$later');
      }
    });

    test(
        'a withdrawal stands over a later amendment, when it names the '
        "note's signer", () {
      // An extension that is no reason stays with the note.
      const kept = {'url': 'http://example.org/kept', 'valueString': 'k'};
      final amended = {
        ...note('amended', 'A', reason: 'typo'),
        'extension': [
          ...note('amended', 'A', reason: 'typo')['extension']! as List,
          kept,
        ],
      };
      // It withdraws the note as it stands: the amended words, with the
      // status and the reason of the withdrawal; the withdrawal as sent
      // is not what is written, and its words are listed as lost.
      final d = decide(
        held(amended, {'content': 50, 'docStatus': 50, 'extension': 50}),
        UpVersion(
          json: withdrawn,
          changed: {
            'status': 10,
            'docStatus': 10,
            'extension': 10,
            'content': 10,
          },
        ),
        changedAbove: {'content', 'docStatus', 'extension'},
      );
      expect(d.writes, hasLength(1));
      expect(
        sameJson(d.after.json, {
          ...amended,
          'status': 'entered-in-error',
          'docStatus': 'entered-in-error',
          'extension': [...withdrawn['extension']! as List, kept],
        }),
        isTrue,
        reason: '${d.after.json}',
      );
      expect(
        {for (final c in d.clashes) (c.field, c.keptFromBelow)},
        containsAll([('docStatus', true), ('content', false)]),
      );
      expect(
        stands(
          amended,
          note('entered-in-error', 'D', reason: 'x', signer: null),
          at: 90,
        ),
        'held',
      );
      expect(
        stands(
          amended,
          note('entered-in-error', 'S', reason: 'x', signer: 'b'),
          at: 90,
        ),
        'held',
      );
    });

    test('a withdrawn draft stands over a later draft', () {
      expect(
        stands(
          draft,
          note('entered-in-error', 'D', reason: 'x', signer: null),
          at: 10,
        ),
        'sent',
      );
    });

    test('tags and labels alone are settled by time, on a withdrawn note too',
        () {
      Map<String, dynamic> tagged(String code) => {
            ...withdrawn,
            'meta': {
              'tag': [
                {'code': code},
              ],
            },
          };
      Decision at(int t) => decide(
            held(tagged('one'), {'meta': 50}),
            UpVersion(json: tagged('two'), changed: {'meta': t}),
            changedAbove: {'meta'},
          );
      expect(at(90).after.json, tagged('two'));
      expect(at(10).after.json, tagged('one'));
    });

    test(
        'with nothing changed above, the version sent is taken as any '
        'record is (who may send it is asked where it is written)', () {
      final d = decide(
        held(signed, {'content': 50}),
        UpVersion(
          json: note('preliminary', 'D2', signer: null),
          changed: {'content': 10},
        ),
        changedAbove: const {},
      );
      expect(d.after.json!['docStatus'], 'preliminary');
    });

    test(
        'a delete of a signed note with nothing changed above is settled '
        'as any delete is (it is refused where it is written)', () {
      final d = decide(
        held(signed, {'content': 50}),
        const UpVersion(json: null, changed: {}, deletedAt: 90),
        changedAbove: const {},
      );
      expect(d.unfiled, isFalse);
      expect(d.after.present, isFalse);
      expect(d.writes, hasLength(1));
    });

    test(
        'a delete loses to a signed or withdrawn note and is written '
        'nowhere; to a draft it is settled by time', () {
      Decision deleting(Map<String, dynamic> above, int at) => decide(
            held(above, {'content': 50}),
            UpVersion(json: null, changed: const {}, deletedAt: at),
            changedAbove: {'content'},
          );
      for (final above in [signed, withdrawn]) {
        final d = deleting(above, 90);
        expect(d.writes, isEmpty);
        expect(d.unfiled, isTrue);
        expect(d.after.json, above);
        expect(d.clashes.single.field, '(deleted)');
        expect(d.clashes.single.keptFromBelow, isFalse);
      }
      final later = deleting(draft, 90);
      expect(later.after.present, isFalse);
      expect(later.unfiled, isFalse);
      final earlier = deleting(draft, 10);
      expect(earlier.after.json, draft);
      expect(earlier.writes, hasLength(2));
      expect(earlier.unfiled, isFalse);
    });

    test(
        'a signed or withdrawn note stands over a later delete held; a '
        'draft does not', () {
      Decision over(Map<String, dynamic> up) => decide(
            held(null, {'content': 5}, deletedAt: 50),
            UpVersion(json: up, changed: {'content': 10}),
            changedAbove: {'(deleted)'},
          );
      expect(over(signed).after.json, signed);
      expect(over(withdrawn).after.json, withdrawn);
      expect(over(draft).after.present, isFalse);
    });

    test(
        'another record type is settled by time alone, whatever its '
        'docStatus says', () {
      // A Composition has a status too; none of this is asked of it.
      Map<String, dynamic> other(String status, String title) => {
            'resourceType': 'Composition',
            'id': 'c',
            'status': status,
            'docStatus': status,
            'title': title,
          };
      Decision at(Map<String, dynamic> above, Map<String, dynamic> up, int t) =>
          decide(
            held(above, {'status': 50, 'title': 50}),
            UpVersion(json: up, changed: {'status': t, 'title': t}),
            changedAbove: {'status', 'title'},
          );
      final signedOne = other('final', 'S');
      final draftOne = other('preliminary', 'D');
      final gone = other('entered-in-error', 'E');
      // A later draft over a signed one, and over a withdrawn one.
      expect(at(signedOne, draftOne, 90).after.json, draftOne);
      expect(at(gone, draftOne, 90).after.json, draftOne);
      // An earlier signed one under a draft.
      expect(at(draftOne, signedOne, 10).after.json, draftOne);
      // A later delete over a signed one is written.
      final d = decide(
        held(signedOne, {'status': 50}),
        const UpVersion(json: null, changed: {}, deletedAt: 90),
        changedAbove: {'status'},
      );
      expect(d.unfiled, isFalse);
      expect(d.after.present, isFalse);
    });
  });
}
