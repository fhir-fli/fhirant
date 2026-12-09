import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class MockFhirAntDb extends Mock implements FhirAntDb {}

const _device = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';

void main() {
  late MockFhirAntDb mockDb;
  late Middleware middleware;
  late AuditQueue queue;

  setUpAll(() {
    registerFallbackValue(fhir.Patient());
    registerFallbackValue(<fhir.Resource>[]);
    registerFallbackValue(() => (clientId: '', privateJwk: ''));
  });

  setUp(() {
    mockDb = MockFhirAntDb();
    queue = AuditQueue(mockDb);
    middleware = auditMiddleware(mockDb, queue: queue);

    // Default stub: accept any batch write
    when(() => mockDb.saveResources(any())).thenAnswer((_) async => true);
    // The audit trail resolves the subject of care before writing (F10).
    when(() => mockDb.subjectOfCare(any(), any()))
        .thenAnswer((_) async => null);
    // This device's identity, which every event names as its observer.
    when(() => mockDb.deviceIdentity(any())).thenAnswer(
      (_) async => (clientId: _device, privateJwk: '{"kid":"k"}'),
    );
  });

  Handler wrapHandler({
    int statusCode = 200,
    String body = '{"resourceType":"Patient"}',
    Map<String, Object>? context,
  }) {
    Future<Response> inner(Request request) async {
      return Response(
        statusCode,
        body: body,
        headers: {'content-type': 'application/json'},
        context: context ?? const {},
      );
    }

    return middleware(inner);
  }

  /// The events written so far, once the queue has flushed them.
  Future<List<fhir.Resource>> savedAuditEvents() async {
    // The event is built after the response, asynchronously; give it a turn.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await queue.drain();
    final batches = verify(() => mockDb.saveResources(captureAny())).captured;
    return [
      for (final batch in batches) ...(batch as List<fhir.Resource>),
    ];
  }

  group('auditMiddleware', () {
    test('audit event created on POST (action=C, subtype=create)', () async {
      final handler = wrapHandler();
      final request = Request(
        'POST',
        Uri.parse('http://localhost:8080/Patient'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      final captured = await savedAuditEvents();
      expect(captured, isNotEmpty);

      final auditEvent = captured.last;
      final json = auditEvent.toJson();
      expect(json['resourceType'], equals('AuditEvent'));
      expect(json['action'], equals('C'));
      expect(json['subtype'][0]['code'], equals('create'));
      // The device that recorded it, which the receiving server's feed checks.
      expect(json['source']['observer']['identifier'], {
        'system': 'urn:ietf:rfc:3986',
        'value': _device,
      });
    });

    test('an app signed in as itself is named by its client_id', () async {
      // The auth middleware puts who the token proved on the response.
      final handler = wrapHandler(
        context: {
          'audit_agent': {
            'username': _device,
            'role': 'app',
            'client_id': _device,
          },
        },
      );
      await handler(
        Request('POST', Uri.parse('http://localhost:8080/AuditEvent')),
      );
      final json = (await savedAuditEvents()).last.toJson();
      expect(json['agent'][0]['who']['identifier'], {
        'system': 'urn:fhirant:clients',
        'value': _device,
      });
    });

    test('audit event created on GET by ID (action=R, subtype=read)', () async {
      final handler = wrapHandler();
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/Patient/123'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      expect(captured, isNotEmpty);

      final json = captured.last.toJson();
      expect(json['action'], equals('R'));
      expect(json['subtype'][0]['code'], equals('read'));
      expect(json['entity'][0]['what']['reference'], equals('Patient/123'));
    });

    test('audit event created on PUT (action=U, subtype=update)', () async {
      final handler = wrapHandler();
      final request = Request(
        'PUT',
        Uri.parse('http://localhost:8080/Patient/123'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['action'], equals('U'));
      expect(json['subtype'][0]['code'], equals('update'));
    });

    test('audit event created on DELETE (action=D, subtype=delete)', () async {
      final handler = wrapHandler(statusCode: 204, body: '');
      final request = Request(
        'DELETE',
        Uri.parse('http://localhost:8080/Patient/123'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['action'], equals('D'));
      expect(json['subtype'][0]['code'], equals('delete'));
    });

    test('failed request records minor failure outcome (4xx)', () async {
      final handler = wrapHandler(statusCode: 404);
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/Patient/999'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['outcome'], equals('4'));
    });

    test('server error records serious failure outcome (5xx)', () async {
      final handler = wrapHandler(statusCode: 500);
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/Patient/123'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['outcome'], equals('8'));
    });

    test('auth user captured in agent (username from context)', () async {
      // The auth middleware runs inside this one and names the user on the
      // RESPONSE, so that a request it refuses is recorded too.
      final handler = wrapHandler(
        context: {
          'audit_agent': {'username': 'dr_smith', 'role': 'admin'},
        },
      );
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/Patient'),
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['agent'][0]['who']['display'], equals('dr_smith'));
      // No fragment reference — display-only is spec-compliant
      expect(json['agent'][0]['who']['reference'], isNull);
      expect(json['source']['observer']['reference'], isNull);
    });

    test('anonymous agent when no auth_user in context', () async {
      final handler = wrapHandler();
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/Patient'),
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['agent'][0]['who']['display'], equals('anonymous'));
    });

    test('type-level request has no entity (no bare resource type ref)',
        () async {
      final handler = wrapHandler();
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/Patient'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['entity'], isNull);
    });

    test('_search request has no entity', () async {
      final handler = wrapHandler();
      final request = Request(
        'POST',
        Uri.parse('http://localhost:8080/Patient/_search'),
        context: {
          'auth_user': {'username': 'doc', 'role': 'clinician'},
        },
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final captured = await savedAuditEvents();
      final json = captured.last.toJson();
      expect(json['entity'], isNull);
    });

    test('metadata requests not audited', () async {
      final handler = wrapHandler();
      final request = Request(
        'GET',
        Uri.parse('http://localhost:8080/metadata'),
      );

      await handler(request);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      await Future<void>.delayed(const Duration(milliseconds: 20));
      await queue.drain();
      verifyNever(() => mockDb.saveResources(any()));
    });

    // It used to be skipped "to prevent infinite loop", but the server's
    // own records go straight to the store, never through this pipeline.
    // A device's log entry sent here (auth/audit_feed.dart) is a create
    // like any other, and is recorded as one.
    test('a POST to AuditEvent is recorded like any create', () async {
      final handler = wrapHandler();
      final request = Request(
        'POST',
        Uri.parse('http://localhost:8080/AuditEvent'),
        context: {
          'auth_user': {'username': 'phone', 'role': 'clinician'},
        },
      );

      await handler(request);
      final captured = await savedAuditEvents();
      expect(captured, isNotEmpty);
      final json = captured.last.toJson();
      expect(json['action'], equals('C'));
      expect(json['subtype'][0]['code'], equals('create'));
    });
  });
}
