import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/history_handler.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class MockFhirAntDb extends Mock implements FhirAntDb {}

class MockRequest extends Mock implements Request {}

/// [entries] cut to the page the call asked for, as the store does.
List<E> _page<E extends HistoryEntry>(List<E> entries, Invocation i) {
  final count = i.namedArguments[#count] as int?;
  final offset = i.namedArguments[#offset] as int? ?? 0;
  final from = entries.skip(offset);
  return (count == null ? from : from.take(count)).toList();
}

/// The entry of [entries] at [versionId], as `getVersion` would find it.
HistoryEntry? _versionOf(List<HistoryEntry> entries, String versionId) {
  for (final e in entries) {
    if (e.versionId == versionId) return e;
  }
  return null;
}

/// History entries for stored versions, as the database hands them to the
/// handlers: a type or system page carries each version's save time in
/// microseconds, which is its `lastUpdated`.
List<PagedVersion> _entries(List<fhir.Resource> resources) => [
      for (final r in resources) _paged(r),
    ];

PagedVersion _paged(fhir.Resource r) {
  final at = r.meta?.lastUpdated?.valueDateTime ?? DateTime.now();
  return PagedVersion(
    HistoryEntry(
      resourceType: r.resourceTypeString,
      id: r.id!.valueString!,
      versionId: r.meta?.versionId?.valueString ?? '1',
      lastUpdated: at,
      deleted: false,
      resource: r,
    ),
    stamp: at.microsecondsSinceEpoch,
  );
}

void main() {
  setUpAll(() {
    registerFallbackValue(fhir.R4ResourceType.Patient);
  });

  group('resourceHistoryHandler', () {
    late MockFhirAntDb mockDb;
    late MockRequest mockRequest;

    setUp(() {
      mockDb = MockFhirAntDb();
      mockRequest = MockRequest();
      when(() => mockRequest.context).thenReturn(const <String, Object>{});
    });

    test('returns 200 with history bundle', () async {
      final patient1 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'Original'},
        ],
      });
      final patient2 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-01-02T00:00:00Z'},
        'name': [
          {'family': 'Updated'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/123/_history'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/Patient/123/_history'),
      );
      when(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient2, patient1]), i));
      when(
        () => mockDb.countHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient2, patient1]).length);

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('Bundle'));
      expect(json['type'], equals('history'));
      expect((json['entry'] as List).length, equals(2));
    });

    test('returns 404 when no history', () async {
      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/123/_history'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/Patient/123/_history'),
      );
      when(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([]), i));
      when(
        () => mockDb.countHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([]).length);

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(404));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
      expect(json['issue'][0]['code'], equals('not-found'));
    });

    test('returns 400 for invalid type', () async {
      final response = await resourceHistoryHandler(
        mockRequest,
        'InvalidType',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(400));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
    });

    test('respects pagination params', () async {
      final patients = List.generate(
        5,
        (i) => fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': '123',
          'meta': {
            'versionId': 'v${i + 1}',
            'lastUpdated': '2024-01-0${i + 1}T00:00:00Z',
          },
          'name': [
            {'family': 'Version${i + 1}'},
          ],
        }),
      );

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/123/_history?_count=2&_offset=1'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/123/_history?_count=2&_offset=1',
        ),
      );
      when(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries(patients), i));
      when(
        () => mockDb.countHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries(patients).length);

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('Bundle'));
      expect(json['type'], equals('history'));
      // Paginated: skip 1, take 2
      expect((json['entry'] as List).length, equals(2));
      // Total should reflect all history entries
      expect(json['total'], equals(5));
    });

    test('_since filters history entries', () async {
      final patient1 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-06-01T00:00:00Z'},
        'name': [
          {'family': 'Recent'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/123/_history?_since=2024-03-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/123/_history?_since=2024-03-01T00:00:00Z',
        ),
      );
      when(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient1]), i));
      when(
        () => mockDb.countHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient1]).length);

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect((json['entry'] as List).length, equals(1));

      // Verify _since was passed to the DB method
      final captured = verify(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: captureAny(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).captured;
      expect(captured.single, isA<DateTime>());
    });

    test('_at returns single version at that point in time', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'AtVersion'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/123/_history?_at=2024-02-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/123/_history?_at=2024-02-01T00:00:00Z',
        ),
      );
      when(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient]), i));
      when(
        () => mockDb.countHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient]).length);

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect((json['entry'] as List).length, equals(1));

      final captured = verify(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: captureAny(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).captured;
      expect(captured.single, isA<DateTime>());
    });

    test('_at returns 404 when no version exists at that time', () async {
      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/123/_history?_at=2020-01-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/123/_history?_at=2020-01-01T00:00:00Z',
        ),
      );
      when(
        () => mockDb.getHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([]), i));
      when(
        () => mockDb.countHistory(
          fhir.R4ResourceType.Patient,
          '123',
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([]).length);

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(404));
    });

    test('_since and _at together returns 400', () async {
      when(() => mockRequest.url).thenReturn(
        Uri.parse(
          'Patient/123/_history?_since=2024-01-01T00:00:00Z&_at=2024-06-01T00:00:00Z',
        ),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/123/_history?_since=2024-01-01T00:00:00Z&_at=2024-06-01T00:00:00Z',
        ),
      );

      final response = await resourceHistoryHandler(
        mockRequest,
        'Patient',
        '123',
        mockDb,
      );

      expect(response.statusCode, equals(400));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
    });
  });

  group('typeHistoryHandler', () {
    late MockFhirAntDb mockDb;
    late MockRequest mockRequest;

    setUp(() {
      mockDb = MockFhirAntDb();
      mockRequest = MockRequest();
      when(() => mockRequest.context).thenReturn(const <String, Object>{});
    });

    test('returns 200 with type-level history', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '456',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'Smith'},
        ],
      });
      final patientV2 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '456',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-01-02T00:00:00Z'},
        'name': [
          {'family': 'SmithUpdated'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/_history'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/Patient/_history'),
      );
      when(
        () => mockDb.getTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patientV2, patient]), i));
      when(
        () => mockDb.countTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patientV2, patient]).length);

      final response = await typeHistoryHandler(
        mockRequest,
        'Patient',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('Bundle'));
      expect(json['type'], equals('history'));
      expect((json['entry'] as List).length, equals(2));
    });

    test('returns 400 for invalid type', () async {
      final response = await typeHistoryHandler(
        mockRequest,
        'InvalidType',
        mockDb,
      );

      expect(response.statusCode, equals(400));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
    });

    test('_since filters type-level history', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '456',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-06-01T00:00:00Z'},
        'name': [
          {'family': 'Recent'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/_history?_since=2024-03-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/_history?_since=2024-03-01T00:00:00Z',
        ),
      );
      when(
        () => mockDb.getTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient]), i));
      when(
        () => mockDb.countTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient]).length);

      final response = await typeHistoryHandler(
        mockRequest,
        'Patient',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect((json['entry'] as List).length, equals(1));

      final captured = verify(
        () => mockDb.getTypeHistory(
          fhir.R4ResourceType.Patient,
          since: captureAny(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).captured;
      expect(captured.single, isA<DateTime>());
    });

    test('_at returns versions at that point in time', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '456',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'AtVersion'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('Patient/_history?_at=2024-02-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/_history?_at=2024-02-01T00:00:00Z',
        ),
      );
      when(
        () => mockDb.getTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient]), i));
      when(
        () => mockDb.countTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient]).length);

      final response = await typeHistoryHandler(
        mockRequest,
        'Patient',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect((json['entry'] as List).length, equals(1));

      final captured = verify(
        () => mockDb.getTypeHistory(
          fhir.R4ResourceType.Patient,
          since: any(named: 'since'),
          at: captureAny(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).captured;
      expect(captured.single, isA<DateTime>());
    });

    test('_since and _at together returns 400', () async {
      when(() => mockRequest.url).thenReturn(
        Uri.parse(
          'Patient/_history?_since=2024-01-01T00:00:00Z&_at=2024-06-01T00:00:00Z',
        ),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/Patient/_history?_since=2024-01-01T00:00:00Z&_at=2024-06-01T00:00:00Z',
        ),
      );

      final response = await typeHistoryHandler(
        mockRequest,
        'Patient',
        mockDb,
      );

      expect(response.statusCode, equals(400));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
    });
  });

  group('systemHistoryHandler', () {
    late MockFhirAntDb mockDb;
    late MockRequest mockRequest;

    setUp(() {
      mockDb = MockFhirAntDb();
      mockRequest = MockRequest();
      when(() => mockRequest.context).thenReturn(const <String, Object>{});
    });

    test('returns 200 with system history', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '789',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'Jones'},
        ],
      });
      final patientV2 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '789',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-01-02T00:00:00Z'},
        'name': [
          {'family': 'JonesUpdated'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('_history'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/_history'),
      );
      when(
        () => mockDb.getSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patientV2, patient]), i));
      when(
        () => mockDb.countSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patientV2, patient]).length);

      final response = await systemHistoryHandler(
        mockRequest,
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('Bundle'));
      expect(json['type'], equals('history'));
      expect((json['entry'] as List).length, equals(2));
    });

    test('returns 200 empty when no resources', () async {
      when(() => mockRequest.url).thenReturn(
        Uri.parse('_history'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/_history'),
      );
      when(
        () => mockDb.getSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([]), i));
      when(
        () => mockDb.countSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([]).length);

      final response = await systemHistoryHandler(
        mockRequest,
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('Bundle'));
      expect(json['type'], equals('history'));
      expect(json['total'], equals(0));
    });

    test('_since filters system-level history', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '789',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-06-01T00:00:00Z'},
        'name': [
          {'family': 'Recent'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('_history?_since=2024-03-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/_history?_since=2024-03-01T00:00:00Z'),
      );
      when(
        () => mockDb.getSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient]), i));
      when(
        () => mockDb.countSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient]).length);

      final response = await systemHistoryHandler(
        mockRequest,
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect((json['entry'] as List).length, equals(1));

      final captured = verify(
        () => mockDb.getSystemHistory(
          since: captureAny(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).captured;
      expect(captured.single, isA<DateTime>());
    });

    test('_at returns versions at that point in time', () async {
      final patient = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '789',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'AtVersion'},
        ],
      });

      when(() => mockRequest.url).thenReturn(
        Uri.parse('_history?_at=2024-02-01T00:00:00Z'),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse('http://localhost:8080/_history?_at=2024-02-01T00:00:00Z'),
      );
      when(
        () => mockDb.getSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).thenAnswer((i) async => _page(_entries([patient]), i));
      when(
        () => mockDb.countSystemHistory(
          since: any(named: 'since'),
          at: any(named: 'at'),
        ),
      ).thenAnswer((_) async => _entries([patient]).length);

      final response = await systemHistoryHandler(
        mockRequest,
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect((json['entry'] as List).length, equals(1));

      final captured = verify(
        () => mockDb.getSystemHistory(
          since: any(named: 'since'),
          at: captureAny(named: 'at'),
          count: any(named: 'count'),
          offset: any(named: 'offset'),
        ),
      ).captured;
      expect(captured.single, isA<DateTime>());
    });

    test('_since and _at together returns 400', () async {
      when(() => mockRequest.url).thenReturn(
        Uri.parse(
          '_history?_since=2024-01-01T00:00:00Z&_at=2024-06-01T00:00:00Z',
        ),
      );
      when(() => mockRequest.requestedUri).thenReturn(
        Uri.parse(
          'http://localhost:8080/_history?_since=2024-01-01T00:00:00Z&_at=2024-06-01T00:00:00Z',
        ),
      );

      final response = await systemHistoryHandler(
        mockRequest,
        mockDb,
      );

      expect(response.statusCode, equals(400));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
    });
  });

  group('vreadResourceHandler', () {
    late MockFhirAntDb mockDb;
    late MockRequest mockRequest;

    setUp(() {
      mockDb = MockFhirAntDb();
      mockRequest = MockRequest();
      when(() => mockRequest.context).thenReturn(const <String, Object>{});
    });

    test('returns 200 with specific version', () async {
      final patient1 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'Original'},
        ],
      });
      final patient2 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v2', 'lastUpdated': '2024-01-02T00:00:00Z'},
        'name': [
          {'family': 'Updated'},
        ],
      });

      when(() => mockDb.getVersion(fhir.R4ResourceType.Patient, '123', any()))
          .thenAnswer(
        (i) async => _versionOf(
          _entries([patient2, patient1]),
          i.positionalArguments[2] as String,
        ),
      );
      when(() => mockDb.countHistory(fhir.R4ResourceType.Patient, '123'))
          .thenAnswer((_) async => _entries([patient2, patient1]).length);

      final response = await vreadResourceHandler(
        mockRequest,
        'Patient',
        '123',
        'v1',
        mockDb,
      );

      expect(response.statusCode, equals(200));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('Patient'));
      final names = json['name'] as List;
      expect(names[0]['family'], equals('Original'));
    });

    test('returns 404 when resource not found', () async {
      when(() => mockDb.getVersion(fhir.R4ResourceType.Patient, '123', any()))
          .thenAnswer(
        (i) async =>
            _versionOf(_entries([]), i.positionalArguments[2] as String),
      );
      when(() => mockDb.countHistory(fhir.R4ResourceType.Patient, '123'))
          .thenAnswer((_) async => _entries([]).length);

      final response = await vreadResourceHandler(
        mockRequest,
        'Patient',
        '123',
        'v1',
        mockDb,
      );

      expect(response.statusCode, equals(404));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
      expect(json['issue'][0]['code'], equals('not-found'));
    });

    test('returns 404 when version not found', () async {
      final patient1 = fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': '123',
        'meta': {'versionId': 'v1', 'lastUpdated': '2024-01-01T00:00:00Z'},
        'name': [
          {'family': 'Original'},
        ],
      });

      when(() => mockDb.getVersion(fhir.R4ResourceType.Patient, '123', any()))
          .thenAnswer(
        (i) async => _versionOf(
          _entries([patient1]),
          i.positionalArguments[2] as String,
        ),
      );
      when(() => mockDb.countHistory(fhir.R4ResourceType.Patient, '123'))
          .thenAnswer((_) async => _entries([patient1]).length);

      final response = await vreadResourceHandler(
        mockRequest,
        'Patient',
        '123',
        'v99',
        mockDb,
      );

      expect(response.statusCode, equals(404));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
      expect(json['issue'][0]['diagnostics'], contains('_history/'));
    });

    test('returns 400 for invalid type', () async {
      final response = await vreadResourceHandler(
        mockRequest,
        'InvalidType',
        '123',
        'v1',
        mockDb,
      );

      expect(response.statusCode, equals(400));
      final body = await response.readAsString();
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['resourceType'], equals('OperationOutcome'));
    });
  });
}
