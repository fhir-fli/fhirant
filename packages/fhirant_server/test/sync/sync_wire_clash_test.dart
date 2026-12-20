import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:test/test.dart';

/// `$sync-up`'s answer carries each clash whole (Grey 2026-12-18): the
/// level below keeps the clashes the level above settled for review, so
/// both values, their times and who saved them travel down.
void main() {
  test('a clash goes down with both values, times and savers', () {
    const clash = Clash(
      'dosageInstruction',
      keptFromBelow: false,
      below: [
        {'text': '2 capsules three times a day'},
      ],
      above: [
        {'text': '1 capsule three times a day'},
      ],
      belowAt: 20,
      aboveAt: 25,
      belowBy: 'Amina Okello',
      aboveBy: 'Dr Okot (cloud)',
    );
    const deleted = Clash(
      '(deleted)',
      keptFromBelow: true,
      below: 'edited',
      above: 'deleted',
      belowAt: 30,
      aboveAt: null,
    );
    final json = upResponse([
      (
        key: 'MedicationRequest/m1',
        status: 200,
        versionId: '3',
        sentAs: null,
        wrote: 2,
        deleted: false,
        clashes: const [clash, deleted],
        detail: null,
      ),
    ]);
    // Each parameter has one of value or part (R4B Parameters inv-1).
    for (final p in json['parameter'] as List) {
      for (final part in (p as Map)['part'] as List) {
        final m = part as Map;
        final has = [
          for (final k in m.keys)
            if (k.toString().startsWith('value') || k == 'part') k,
        ];
        expect(has, hasLength(1), reason: '$m');
      }
    }
    final back = readUpResponse(json).single.clashes;
    expect(back, hasLength(2));
    final c = back.first;
    expect(c.wire, 'dosageInstruction: kept here');
    expect(c.below, clash.below);
    expect(c.above, clash.above);
    expect((c.belowAt, c.aboveAt), (20, 25));
    expect((c.belowBy, c.aboveBy), ('Amina Okello', 'Dr Okot (cloud)'));
    final d = back.last;
    expect(d.wire, '(deleted): kept from below');
    expect(
      (d.below, d.above, d.belowAt, d.aboveAt),
      ('edited', 'deleted', 30, null),
    );
    expect((d.belowBy, d.aboveBy), (null, null));
  });

  test(
      'a value over 1 MB (a photo) goes down whole: as an attachment, not a '
      'string', () {
    // R4B profiles-types.json, string: "Note that FHIR strings SHALL NOT
    // exceed 1MB in size". base64Binary states no limit.
    final photo = [
      {
        'contentType': 'image/jpeg',
        'data': base64Encode(List<int>.filled(1536 * 1024, 7)),
      },
    ];
    final clash = Clash(
      'photo',
      keptFromBelow: true,
      below: photo,
      above: null,
      belowAt: 20,
      aboveAt: 10,
    );
    final json = upResponse([
      (
        key: 'Patient/p1',
        status: 200,
        versionId: '3',
        sentAs: null,
        wrote: 1,
        deleted: false,
        clashes: [clash],
        detail: null,
      ),
    ]);
    final strings = <int>[];
    void walk(Object? v) {
      if (v is Map) {
        for (final MapEntry(:key, :value) in v.entries) {
          if (key == 'valueString' && value is String) {
            strings.add(utf8.encode(value).length);
          }
          walk(value);
        }
      } else if (v is List) {
        v.forEach(walk);
      }
    }

    walk(json);
    expect(strings.every((n) => n <= 1024 * 1024), isTrue);
    expect(fhir.Parameters.fromJson(json).parameter, isNotEmpty);
    final back = readUpResponse(json).single.clashes.single;
    expect(back.below, photo);
    expect(back.above, isNull);
  });

  test('a version goes up with what it builds on, and no field times', () {
    // Grey 2026-12-19: the level above works out what each version changed
    // from its own history; the lower side sends only the version and the
    // version above it builds on.
    final json = upRequest([
      (
        key: 'Patient/p1',
        version: const UpVersion(
          json: null,
          changed: {'gender': 10},
          deletedAt: 40,
          replaced: {'gender': 10, 'birthDate': 20},
          base: '7',
        ),
      ),
    ]);
    final names = {
      for (final p in (json['parameter'] as List).single['part'] as List)
        (p as Map)['name'],
    };
    expect(names, {'key', 'deletedAt', 'base'});
    final back = readUpRequest(json);
    expect(back.problem, isNull);
    expect(back.versions.single.version.base, '7');
    expect(back.versions.single.version.deletedAt, 40);
  });

  test('a version part it does not know is refused', () {
    // The field times a lower side once sent: no longer read, so never
    // taken silently.
    final json = upRequest([
      (
        key: 'Patient/p1',
        version: const UpVersion(json: null, changed: {}, deletedAt: 40),
      ),
    ]);
    (((json['parameter'] as List).single as Map)['part'] as List).add({
      'name': 'field',
      'part': [
        {'name': 'name', 'valueString': 'gender'},
      ],
    });
    expect(readUpRequest(json).problem, contains('unknown part field'));
  });

  test('a field one side does not have goes down as absent', () {
    const clash = Clash(
      'address',
      keptFromBelow: true,
      below: null,
      above: [
        {'city': 'Gulu'},
      ],
      belowAt: 20,
      aboveAt: 10,
    );
    final back = readUpResponse(
      upResponse([
        (
          key: 'Patient/p1',
          status: 200,
          versionId: '2',
          sentAs: null,
          wrote: 1,
          deleted: false,
          clashes: const [clash],
          detail: null,
        ),
      ]),
    ).single.clashes.single;
    expect(back.below, isNull);
    expect(back.above, clash.above);
  });

  // Grey 2026-12-20: a delete's save time marked ahead of a server's clock
  // goes with the delete, up and down.
  group("a delete's clock-ahead mark", () {
    Map<String, dynamic> upWith(List<Map<String, dynamic>> parts) => {
          'resourceType': 'Parameters',
          'parameter': [
            {
              'name': 'version',
              'part': [
                {'name': 'key', 'valueString': 'Patient/p1'},
                ...parts,
              ],
            },
          ],
        };

    test('goes up with a delete, and is refused without its time', () {
      final sent = upRequest([
        (
          key: 'Patient/p1',
          version: const UpVersion(
            json: null,
            changed: {},
            deletedAt: 20,
            deletedSavedAt: '2026-12-20T10:00:00.000Z',
            deletedClockAhead: true,
          ),
        ),
      ]);
      final read = readUpRequest(
        jsonDecode(jsonEncode(sent)) as Map<String, dynamic>,
      );
      expect(read.problem, isNull);
      expect(read.versions.single.version.deletedClockAhead, isTrue);
      expect(
        readUpRequest(
          upWith([
            {'name': 'deletedAt', 'valueInstant': '2026-12-20T10:00:00Z'},
            {'name': 'deletedClockAhead', 'valueBoolean': true},
          ]),
        ).problem,
        contains('deletedClockAhead'),
      );
      expect(
        readUpRequest(
          upWith([
            {
              'name': 'resource',
              'resource': {'resourceType': 'Patient', 'id': 'p1'},
            },
            {'name': 'deletedClockAhead', 'valueBoolean': true},
          ]),
        ).problem,
        contains('deletedClockAhead'),
      );
      expect(
        readUpRequest(
          upWith([
            {'name': 'deletedAt', 'valueInstant': '2026-12-20T10:00:00Z'},
            {'name': 'deletedClockAhead', 'valueString': 'yes'},
          ]),
        ).problem,
        contains('deletedClockAhead must be a boolean'),
      );
    });

    test('goes down with a deleted record and a deleted version', () {
      final back = readDownResponse(
        jsonDecode(
          jsonEncode(
            downResponse([
              (
                key: 'Patient/p1',
                status: 200,
                versionId: '3',
                json: null,
                deletedBy: null,
                deletedSavedAt: '2026-12-19T10:05:00.123Z',
                deletedClockAhead: true,
                history: [
                  (
                    versionId: '3',
                    json: null,
                    deletedBy: null,
                    deletedSavedAt: '2026-12-19T10:05:00.123Z',
                    deletedClockAhead: true,
                    sentCopy: false,
                  ),
                ],
              ),
            ]),
          ),
        ) as Map<String, dynamic>,
        withHistory: {'Patient/p1'},
      );
      expect(back.single.deletedClockAhead, isTrue);
      expect(back.single.history!.single.deletedClockAhead, isTrue);
    });
  });

  // fhirant_db local_save.dart: a server sends who deleted a record with
  // the delete, up and down.
  group('who deleted it', () {
    test('goes up with a delete', () {
      final sent = upRequest([
        (
          key: 'Patient/p1',
          version: const UpVersion(
            json: null,
            changed: {},
            deletedAt: 20,
            deletedBy: 'urn:uuid:00000000-0000-4000-8000-0000000000aa',
          ),
        ),
      ]);
      final read = readUpRequest(
        jsonDecode(jsonEncode(sent)) as Map<String, dynamic>,
      );
      expect(read.problem, isNull);
      expect(
        read.versions.single.version.deletedBy,
        'urn:uuid:00000000-0000-4000-8000-0000000000aa',
      );
    });

    test('with a resource is refused', () {
      final read = readUpRequest({
        'resourceType': 'Parameters',
        'parameter': [
          {
            'name': 'version',
            'part': [
              {'name': 'key', 'valueString': 'Patient/p1'},
              {
                'name': 'resource',
                'resource': {'resourceType': 'Patient', 'id': 'p1'},
              },
              {'name': 'deletedBy', 'valueUri': 'urn:uuid:x'},
            ],
          },
        ],
      });
      expect(read.problem, contains('deletedBy'));
    });

    test('goes down with a deleted record', () {
      final back = readDownResponse(
        jsonDecode(
          jsonEncode(
            downResponse([
              (
                key: 'Patient/p1',
                status: 200,
                versionId: '3',
                json: null,
                deletedBy: 'urn:uuid:00000000-0000-4000-8000-0000000000aa',
                deletedSavedAt: '2026-12-19T10:05:00.123Z',
                deletedClockAhead: false,
                history: null,
              ),
            ]),
          ),
        ) as Map<String, dynamic>,
      );
      expect(
        back.single.deletedBy,
        'urn:uuid:00000000-0000-4000-8000-0000000000aa',
      );
      expect(back.single.deletedSavedAt, '2026-12-19T10:05:00.123Z');
    });

    test(
        'a server asks for a history since a version, and gets each version '
        'with its delete and copy marks', () {
      final asked = readDownRequest(
        jsonDecode(
          jsonEncode(
            downRequest(
              ['Patient/a'],
              history: {'Patient/b': '4', 'Patient/c': null},
            ),
          ),
        ) as Map<String, dynamic>,
      );
      expect(asked.problem, isNull);
      expect(asked.keys, ['Patient/a', 'Patient/b', 'Patient/c']);
      expect(asked.history, {'Patient/b': '4', 'Patient/c': null});
      final p = {'resourceType': 'Patient', 'id': 'b'};
      final back = readDownResponse(
        jsonDecode(
          jsonEncode(
            downResponse([
              (
                key: 'Patient/b',
                status: 200,
                versionId: '7',
                json: p,
                deletedBy: null,
                deletedSavedAt: null,
                deletedClockAhead: false,
                history: [
                  (
                    versionId: '5',
                    json: null,
                    deletedBy: 'urn:uuid:00000000-0000-4000-8000-0000000000aa',
                    deletedSavedAt: '2026-12-19T10:05:00.123Z',
                    deletedClockAhead: false,
                    sentCopy: true,
                  ),
                  (
                    versionId: '7',
                    json: p,
                    deletedBy: null,
                    deletedSavedAt: null,
                    deletedClockAhead: false,
                    sentCopy: false,
                  ),
                ],
              ),
            ]),
          ),
        ) as Map<String, dynamic>,
        withHistory: {'Patient/b'},
      );
      expect(back.single.history, hasLength(2));
      expect(back.single.history!.first.sentCopy, isTrue);
      expect(
        back.single.history!.first.deletedSavedAt,
        '2026-12-19T10:05:00.123Z',
      );
      expect(back.single.history!.last.json, p);
    });

    test('a version of another record in a history is refused', () {
      expect(
        () => readDownResponse(
          {
            'resourceType': 'Parameters',
            'parameter': [
              {
                'name': 'record',
                'part': [
                  {'name': 'key', 'valueString': 'Patient/b'},
                  {'name': 'status', 'valueInteger': 200},
                  {
                    'name': 'version',
                    'part': [
                      {'name': 'versionId', 'valueString': '1'},
                      {
                        'name': 'resource',
                        'resource': {'resourceType': 'Patient', 'id': 'x'},
                      },
                    ],
                  },
                ],
              },
            ],
          },
          withHistory: {'Patient/b'},
        ),
        throwsFormatException,
      );
    });

    test('a history part it does not know, or a key asked twice, is refused',
        () {
      Map<String, dynamic> req(List<Map<String, dynamic>> ps) =>
          {'resourceType': 'Parameters', 'parameter': ps};
      expect(
        readDownRequest(
          req([
            {
              'name': 'history',
              'part': [
                {'name': 'key', 'valueString': 'Patient/b'},
                {'name': 'until', 'valueString': '3'},
              ],
            },
          ]),
        ).problem,
        contains('until'),
      );
      expect(
        readDownRequest(
          req([
            {'name': 'key', 'valueString': 'Patient/b'},
            {
              'name': 'history',
              'part': [
                {'name': 'key', 'valueString': 'Patient/b'},
              ],
            },
          ]),
        ).problem,
        contains('twice'),
      );
    });
  });
}
