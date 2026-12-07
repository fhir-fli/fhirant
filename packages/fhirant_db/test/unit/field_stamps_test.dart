import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Field stamps (field_stamps.dart): each field of a record carries when it
/// was given its value, by a hybrid logical clock, and a store never
/// restamps a value it received.
///
/// The clock cases check Algorithm 2 of Kulkarni et al., "Logical Physical
/// Clocks and Consistent Snapshots in Globally Distributed Databases"
/// (2014, cse.buffalo.edu/tech-reports/2014-04.pdf), line by line, so the
/// package that implements it (hlc_dart) is held to the paper, not to
/// itself.
void main() {
  DateTime at(int ms) => DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);

  group('the clock, Algorithm 2', () {
    test(
        'send or local event: l := max(l, pt); c := c + 1 if l unchanged, '
        'else 0', () {
      final clock = StoreClock('n', l: 1000, c: 4);
      // pt ahead: l takes pt, c restarts.
      expect(clock.tick(now: at(2000)), (2000, 0));
      // pt behind (the device's clock went back): l stays, c counts.
      expect(clock.tick(now: at(1500)), (2000, 1));
      expect(clock.tick(now: at(2000)), (2000, 2));
    });

    test('receive event: the four branches', () {
      FieldStamp s(int l, int c) => FieldStamp(l, c, 'm', 'h');
      // l = l' = l.m: c := max(c, c.m) + 1.
      final a = StoreClock('n', l: 5000, c: 2)
        ..receive(s(5000, 7), now: at(4000));
      expect((a.l, a.c), (5000, 8));
      // l = l' only: c := c + 1.
      final b = StoreClock('n', l: 5000, c: 2)
        ..receive(s(4000, 9), now: at(4000));
      expect((b.l, b.c), (5000, 3));
      // l = l.m only: c := c.m + 1.
      final c = StoreClock('n', l: 3000, c: 2)
        ..receive(s(5000, 9), now: at(4000));
      expect((c.l, c.c), (5000, 10));
      // l = pt: c := 0.
      final d = StoreClock('n', l: 3000, c: 2)
        ..receive(s(3500, 9), now: at(4000));
      expect((d.l, d.c), (4000, 0));
    });

    test(
        'a save after a received change orders after it, even when this '
        "device's clock is behind", () {
      final clock = StoreClock('slow')
        ..receive(const FieldStamp(10000, 0, 'fast', 'h'), now: at(9000));
      final (l, c) = clock.tick(now: at(9001));
      expect(
        FieldStamp(l, c, 'slow', 'h')
            .compareTo(const FieldStamp(10000, 0, 'fast', 'h')),
        greaterThan(0),
      );
    });

    test('a stamp more than 5 minutes ahead is refused; 5 minutes is not', () {
      final now = at(1000000);
      final edge = 1000000 + maxClockDrift.inMilliseconds;
      StoreClock('n').receive(FieldStamp(edge, 0, 'm', 'h'), now: now);
      expect(
        () => StoreClock('n')
            .receive(FieldStamp(edge + 1, 0, 'm', 'h'), now: now),
        throwsA(isA<StampTooFarAhead>()),
      );
    });
  });

  group('stampSave', () {
    Map<String, dynamic> patient(Map<String, dynamic> fields) =>
        {'resourceType': 'Patient', 'id': 'p1', ...fields};

    test('a new record: every field takes one stamp of this save', () {
      final clock = StoreClock('here');
      final stamps = stampSave(
        previous: null,
        incoming: patient({'gender': 'female', 'birthDate': '1990-01-01'}),
        clock: clock,
        now: at(1000),
      );
      expect(stamps.keys, unorderedEquals(['gender', 'birthDate']));
      expect(stamps['gender']!.l, 1000);
      expect(stamps['gender']!.node, 'here');
      expect(stamps['gender']!.stamps('female'), isTrue);
      expect(stamps['birthDate']!.stamps('1990-01-01'), isTrue);
    });

    test('a saved copy with one field changed restamps only that field', () {
      final clock = StoreClock('here');
      final first = withStamps(
        patient({'gender': 'female', 'birthDate': '1990-01-01'}),
        stampSave(
          previous: null,
          incoming: patient({'gender': 'female', 'birthDate': '1990-01-01'}),
          clock: clock,
          now: at(1000),
        ),
      );
      final edited = Map<String, dynamic>.of(first)..['birthDate'] = '1991';
      final stamps = stampSave(
        previous: first,
        incoming: edited,
        clock: clock,
        now: at(2000),
      );
      expect(stamps['gender']!.l, 1000);
      expect(stamps['birthDate']!.l, 2000);
    });

    test("another store's stamp is kept, and the clock moves past it", () {
      final clock = StoreClock('here');
      final stored = withStamps(
        patient({'birthDate': '1990'}),
        stampSave(
          previous: null,
          incoming: patient({'birthDate': '1990'}),
          clock: clock,
          now: at(1000),
        ),
      );
      final theirs = FieldStamp(5000, 3, 'there', valueHash('1992'));
      final relayed =
          withStamps(patient({'birthDate': '1992'}), {'birthDate': theirs});
      final stamps = stampSave(
        previous: stored,
        incoming: relayed,
        clock: clock,
        now: at(4000),
      );
      expect(stamps['birthDate']!.same(theirs), isTrue);
      expect((clock.l, clock.c), (5000, 4));
    });

    test('a stamp that no longer matches its value is not believed', () {
      // The app saved from an older copy: the stamp it carries is for the
      // value it held then.
      final clock = StoreClock('here');
      final old = FieldStamp(500, 0, 'there', valueHash('1990'));
      final stored = withStamps(patient({'birthDate': '1991'}), {
        'birthDate': FieldStamp(900, 0, 'there', valueHash('1991')),
      });
      final edited =
          withStamps(patient({'birthDate': '1993'}), {'birthDate': old});
      final stamps = stampSave(
        previous: stored,
        incoming: edited,
        clock: clock,
        now: at(2000),
      );
      expect(stamps['birthDate']!.node, 'here');
      expect(stamps['birthDate']!.l, 2000);
    });

    test('a removed field keeps a stamp of its removal', () {
      final clock = StoreClock('here');
      final stored = withStamps(
        patient({'gender': 'female', 'birthDate': '1990'}),
        stampSave(
          previous: null,
          incoming: patient({'gender': 'female', 'birthDate': '1990'}),
          clock: clock,
          now: at(1000),
        ),
      );
      final removed = Map<String, dynamic>.of(stored)..remove('birthDate');
      final stamps = stampSave(
        previous: stored,
        incoming: removed,
        clock: clock,
        now: at(2000),
      );
      expect(stamps['birthDate']!.l, 2000);
      expect(stamps['birthDate']!.stamps(null), isTrue);
    });

    test('a record stored before stamps: unchanged fields stay unstamped', () {
      final stamps = stampSave(
        previous: patient({'gender': 'female', 'birthDate': '1990'}),
        incoming: patient({'gender': 'female', 'birthDate': '1991'}),
        clock: StoreClock('here'),
        now: at(1000),
      );
      expect(stamps.keys, ['birthDate']);
    });

    test('the stamps are not a field, and other meta extensions are', () {
      final json = withStamps(
        patient({
          'meta': {
            'extension': [
              {'url': 'http://example.org/x', 'valueString': 'kept'},
            ],
          },
        }),
        {'gender': const FieldStamp(1, 0, 'n', 'h')},
      );
      expect(syncFields(json).keys, ['meta.extension']);
      expect(readStamps(json)['gender']!.l, 1);
      expect((json['meta'] as Map)['extension'], hasLength(2));
    });
  });

  group('the store', () {
    late Directory dir;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('fhirant_db_stamps_');
    });
    tearDown(() async => dir.delete(recursive: true));

    test(
        'every save is stamped; a read copy saved with one change '
        'restamps one field; the clock survives a reopen', () async {
      final file = File('${dir.path}/a.sqlite');
      var db = FhirAntDb(NativeDatabase(file));
      await db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'p1',
          'gender': 'female',
          'birthDate': '1990-01-01',
        }),
      );
      final first =
          (await db.getResource(fhir.R4ResourceType.Patient, 'p1'))!.toJson();
      final firstStamps = readStamps(first);
      expect(firstStamps.keys, unorderedEquals(['gender', 'birthDate']));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await db.saveResource(
        fhir.Patient.fromJson({...first, 'birthDate': '1991-01-01'}),
      );
      final second = readStamps(
        (await db.getResource(fhir.R4ResourceType.Patient, 'p1'))!.toJson(),
      );
      expect(second['gender']!.same(firstStamps['gender']), isTrue);
      expect(
        second['birthDate']!.compareTo(firstStamps['birthDate']!),
        greaterThan(0),
      );
      final node = second['birthDate']!.node;
      await db.close();

      db = FhirAntDb(NativeDatabase(file));
      addTearDown(db.close);
      final clock = await db.storeClock;
      expect(clock.node, node);
      expect(clock.l, second['birthDate']!.l);
    });

    test("the server's own writes carry no stamps", () async {
      final db = FhirAntDb(NativeDatabase.memory());
      addTearDown(db.close);
      await db.saveResource(
        fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p1'}),
        asServer: true,
      );
      await db.saveResources(
        [
          fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'p2'}),
        ],
        asServer: true,
      );
      for (final id in ['p1', 'p2']) {
        final json =
            (await db.getResource(fhir.R4ResourceType.Patient, id))!.toJson();
        expect(readStamps(json), isEmpty);
      }
    });

    test(
        'a save carrying a stamp too far ahead is kept, its time not '
        'trusted, and the clock does not jump', () async {
      final db = FhirAntDb(NativeDatabase.memory());
      addTearDown(db.close);
      final ahead = DateTime.now().add(const Duration(minutes: 10));
      await db.saveResourceList([
        fhir.Patient.fromJson(
          withStamps({
            'resourceType': 'Patient',
            'id': 'p1',
            'gender': 'male',
          }, {
            'gender': FieldStamp(
              ahead.millisecondsSinceEpoch,
              0,
              'wrong-clock',
              valueHash('male'),
            ),
          }),
        ),
      ]);
      final json =
          (await db.getResource(fhir.R4ResourceType.Patient, 'p1'))!.toJson();
      expect(json['gender'], 'male');
      final stamp = readStamps(json)['gender']!;
      expect(stamp.timeDistrusted, isTrue);
      expect(stamp.node, 'wrong-clock');
      expect(stamp.stamps('male'), isTrue);
      final clock = await db.storeClock;
      expect(clock.l, lessThan(ahead.millisecondsSinceEpoch));
      // A save made here after it, with a trusted clock, orders after it.
      final (l, c) = clock.tick();
      expect(
        FieldStamp(l, c, clock.node, 'h').compareTo(stamp),
        greaterThan(0),
      );
    });
  });
}
