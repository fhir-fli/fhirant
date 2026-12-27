import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The access log (AuditEvent) is read by whoever looks after the server
/// and by an app granted a scope that names it, and by nobody else: not a
/// clinician whose `user/*.*` covers every other type, and not a phone
/// signed in as itself. Measured 2026-12-19: every phone sync downloaded
/// the main server's new AuditEvents in its whole-server history, 111 of
/// 112 KB of an idle run. Grey 2026-12-19: "We shouldn't be downloading
/// the servers logs onto other phones".
///
/// SMART App Launch 2.2.0 scopes-and-launch-context.html (read
/// 2026-12-19): scopes are "always limited by underlying system policies
/// and permissions", and a client may receive a "200 OK response to a
/// search interaction that appears to be allowed by the granted scopes,
/// but where results have been omitted from the response Bundle". So a
/// read that names AuditEvent is refused, and a read that spans types and
/// does not name it leaves it out.
void main() {
  late FhirAntDb db;
  late Handler handler;
  late Directory exportDir;
  late String clinician;
  late String admin;
  late String named;
  late Future<void> Function() stopExports;

  Map<String, dynamic> auditEvent(String id) => {
        'resourceType': 'AuditEvent',
        'id': id,
        'type': {
          'system': 'http://terminology.hl7.org/CodeSystem/audit-event-type',
          'code': 'rest',
        },
        'recorded': '2026-12-19T10:00:00Z',
        'agent': [
          {
            'requestor': true,
            'who': {'display': 'someone'},
          },
        ],
        'source': {
          'observer': {'display': 'main server'},
        },
        'entity': [
          {
            'what': {'reference': 'Patient/p1'},
          },
        ],
      };

  setUp(() async {
    exportDir = await Directory.systemTemp.createTemp('audit-readers');
    final server = await createTestServer(exportDir: exportDir.path);
    db = server.db;
    handler = server.handler;
    stopExports = server.server.exportJobs.stop;
    await db.saveResource(fhir.Patient(id: 'p1'.toFhirId));
    await db.saveResource(fhir.AuditEvent.fromJson(auditEvent('a1')));
    await db.saveResource(
      fhir.Observation.fromJson({
        'resourceType': 'Observation',
        'id': 'o1',
        'status': 'final',
        'code': {'text': 'x'},
        'subject': {'reference': 'Patient/p1'},
      }),
    );
    clinician = await issueTestToken(db, username: 'clinician');
    admin = await issueTestToken(db, username: 'admin', role: 'admin');
    named = await issueTestToken(
      db,
      username: 'log-reader-app',
      scopes: ['user/AuditEvent.rs', 'user/Patient.rs'],
    );
  });

  tearDown(() async {
    await stopExports();
    await db.close();
    await exportDir.delete(recursive: true);
  });

  Future<(int, String)> send(
    String token,
    String method,
    String path, {
    Object? body,
    Map<String, String> headers = const {},
  }) async {
    final r = await handler(
      testRequest(
        method,
        path,
        authToken: token,
        headers: {
          if (body != null) 'content-type': 'application/fhir+json',
          ...headers,
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
    return (r.statusCode, await r.readAsString());
  }

  /// Whether [body] carries an AuditEvent anywhere in it.
  bool carriesAuditEvent(String body) =>
      RegExp(r'"resourceType"\s*:\s*"AuditEvent"').hasMatch(body);

  // Every read that names AuditEvent, and every read that spans types.
  const naming = {
    'search': '/AuditEvent',
    'read': '/AuditEvent/a1',
    'vread': '/AuditEvent/a1/_history/1',
    'instance history': '/AuditEvent/a1/_history',
    'type history': '/AuditEvent/_history',
    'root search by _type': '/?_type=AuditEvent',
    'compartment search': '/Patient/p1/AuditEvent',
    r'$everything by _type': r'/Patient/p1/$everything?_type=AuditEvent',
  };
  const spanning = {
    'system history': '/_history',
    'root search of two types': '/?_type=Patient,AuditEvent',
    r'$everything': r'/Patient/p1/$everything',
    '_revinclude': '/Patient?_revinclude=AuditEvent:entity',
    '_has': '/Patient?_has:AuditEvent:entity:type=rest',
  };

  group('a clinician', () {
    for (final MapEntry(key: name, value: path) in naming.entries) {
      test('is refused the access log: $name', () async {
        final (status, body) = await send(clinician, 'GET', path);
        expect(status, anyOf(403, 404), reason: body);
        expect(carriesAuditEvent(body), isFalse, reason: body);
      });
    }

    for (final MapEntry(key: name, value: path) in spanning.entries) {
      test('gets everything else without the access log: $name', () async {
        final (status, body) = await send(clinician, 'GET', path);
        expect(carriesAuditEvent(body), isFalse, reason: '$status $body');
      });
    }

    test(r'gets the patient through $everything, without the log', () async {
      final (status, body) =
          await send(clinician, 'GET', r'/Patient/p1/$everything');
      expect(status, 200, reason: body);
      expect(body, contains('"Observation"'));
      expect(carriesAuditEvent(body), isFalse);
    });

    test('gets system history, without the log', () async {
      final (status, body) = await send(clinician, 'GET', '/_history');
      expect(status, 200, reason: body);
      expect(body, contains('"Observation"'));
      expect(carriesAuditEvent(body), isFalse);
      // The total counts what the page may hold, not the log.
      final total = (jsonDecode(body) as Map<String, dynamic>)['total'];
      if (total != null) {
        expect(total, 2, reason: 'Patient p1 and Observation o1');
      }
    });

    test('gets no access log in a batch entry', () async {
      final (status, body) = await send(
        clinician,
        'POST',
        '/',
        body: {
          'resourceType': 'Bundle',
          'type': 'batch',
          'entry': [
            {
              'request': {'method': 'GET', 'url': 'AuditEvent/a1'},
            },
            {
              'request': {'method': 'GET', 'url': 'AuditEvent'},
            },
          ],
        },
      );
      expect(status, 200, reason: body);
      expect(carriesAuditEvent(body), isFalse, reason: body);
    });

    test('may not watch the access log', () async {
      final (status, body) = await send(
        clinician,
        'POST',
        '/Subscription',
        body: {
          'resourceType': 'Subscription',
          'status': 'requested',
          'reason': 'watch',
          'criteria': 'AuditEvent?type=rest',
          'channel': {'type': 'websocket'},
        },
      );
      // Refused, or kept in error: either way it never runs.
      if (status == 201) {
        final saved = jsonDecode(body) as Map<String, dynamic>;
        expect(saved['status'], 'error', reason: body);
      } else {
        expect(status, 403, reason: body);
      }
    });
  });

  test('a document that references the log is refused, not sent with it',
      () async {
    // $document refuses a reader who may not read every type the
    // document carries, rather than hand back a document with holes
    // (document_handler.dart); the access log is one such type.
    await db.saveResource(
      fhir.Composition.fromJson({
        'resourceType': 'Composition',
        'id': 'c1',
        'status': 'final',
        'type': {'text': 'note'},
        'date': '2026-12-19',
        'author': [
          {'reference': 'Patient/p1'},
        ],
        'title': 't',
        'subject': {'reference': 'Patient/p1'},
        'section': [
          {
            'title': 's',
            'entry': [
              {'reference': 'AuditEvent/a1'},
              {'reference': 'Observation/o1'},
            ],
          },
        ],
      }),
    );
    final (status, body) =
        await send(clinician, 'GET', r'/Composition/c1/$document');
    expect(status, 403, reason: body);
    expect(carriesAuditEvent(body), isFalse);
    final (adminStatus, adminBody) =
        await send(admin, 'GET', r'/Composition/c1/$document');
    expect(adminStatus, 200, reason: adminBody);
    expect(carriesAuditEvent(adminBody), isTrue);
  });

  /// The types the export at [path], run as [token], wrote.
  Future<Set<String>> exported(String token, String path) async {
    final kick = await handler(
      testRequest(
        'GET',
        path,
        authToken: token,
        headers: {'prefer': 'respond-async'},
      ),
    );
    expect(kick.statusCode, 202, reason: await kick.readAsString());
    final jobId = kick.headers['content-location']!.split('/').last;
    final done = await pollExport(handler, jobId, authToken: token);
    final body = await done.readAsString();
    expect(done.statusCode, 200, reason: body);
    final manifest = jsonDecode(body) as Map<String, dynamic>;
    return {
      for (final o in manifest['output'] as List)
        (o as Map<String, dynamic>)['type'] as String,
    };
  }

  test(r"a clinician's Patient/$export holds the record, not the log",
      () async {
    // Bulk Data STU2 export.html (hl7.org/fhir/uv/bulkdata/STU2, read
    // 2026-12-19): with no `_type`, "the server SHALL return all supported
    // resources within the scope of the client authorization". It used to
    // refuse the whole export, the log being a Patient-compartment type.
    final types = await exported(clinician, r'/Patient/$export');
    expect(types, containsAll(['Patient', 'Observation']));
    expect(types, isNot(contains('AuditEvent')));
  });

  // Bulk Data STU2 export.html (read 2026-12-27): with `_type` omitted,
  // "the server SHALL return all supported resources within the scope of
  // the client authorization". A registration clerk's Patient/$export was
  // refused outright (roles audit 2026-12-27).
  test(r"a registration clerk's Patient/$export holds what they may read",
      () async {
    final clerk = await issueTestToken(
      db,
      username: 'clerk',
      role: 'registration',
    );
    final types = await exported(clerk, r'/Patient/$export');
    expect(types, contains('Patient'));
    expect(types, isNot(contains('Observation')));
    expect(types, isNot(contains('AuditEvent')));
    final named = await handler(
      testRequest(
        'GET',
        r'/Patient/$export?_type=Observation',
        authToken: clerk,
        headers: {'prefer': 'respond-async'},
      ),
    );
    expect(named.statusCode, 403, reason: await named.readAsString());
  });

  test(r"a system app's $export holds the record, not the log", () async {
    final app = await issueTestToken(
      db,
      username: 'system-app',
      scopes: ['system/*.rs'],
    );
    final types = await exported(app, r'/$export');
    expect(types, containsAll(['Patient', 'Observation']));
    expect(types, isNot(contains('AuditEvent')));
    expect(await exported(admin, r'/$export'), contains('AuditEvent'));
  });

  test('a phone signed in as a device is refused the access log', () async {
    final phone = await issueTestToken(
      db,
      username: 'phone',
      role: 'device',
      scopes: ['system/*.cruds', 'system/AuditEvent.c'],
    );
    final (status, body) = await send(phone, 'GET', '/AuditEvent');
    expect(status, anyOf(403, 404), reason: body);
    expect(carriesAuditEvent(body), isFalse);
  });

  /// A phone's session: a nurse (`user/*.cruds`) signed in through the
  /// registered app the phone is, which may add its own log entries
  /// (auth/audit_feed.dart) and not read the server's.
  Future<String> phoneSession() async {
    const clientId = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
    await registerTestApp(db, clientId: clientId);
    await issueTestToken(db, username: 'nurse', scopes: ['user/*.cruds']);
    final account = (await db.getUserByUsername('nurse'))!;
    return JwtService(testJwtSecret).generateToken(
      subject: account.accountKey,
      scopes: ['user/*.cruds'],
      generation: account.tokenGeneration,
      clientId: clientId,
    );
  }

  // Found by the review of 2026-12-19, each reproduced before the fix.
  group('no other route hands it over', () {
    test(r'$fhirpath on a stored log entry', () async {
      const path =
          r'/$fhirpath?resourceType=AuditEvent&resourceId=a1&expression=$this';
      for (final token in [clinician, await phoneSession()]) {
        final (status, body) = await send(token, 'GET', path);
        expect(status, 403, reason: body);
        expect(body, isNot(contains('main server')));
      }
      final (status, body) = await send(admin, 'GET', path);
      expect(status, 200, reason: body);
      expect(body, contains('main server'));
    });

    test('a conditional create whose search finds a log entry', () async {
      final phone = await phoneSession();
      final (status, body) = await send(
        phone,
        'POST',
        '/AuditEvent',
        body: auditEvent('zz'),
        headers: {'if-none-exist': '_id=a1'},
      );
      expect(status, 403, reason: body);
      expect(carriesAuditEvent(body), isFalse);
      // Nor does a match count come back: two entries matched gave 412.
      await db.saveResource(fhir.AuditEvent.fromJson(auditEvent('a2')));
      final (many, _) = await send(
        phone,
        'POST',
        '/AuditEvent',
        body: auditEvent('zz'),
        headers: {'if-none-exist': 'entity=Patient/p1'},
      );
      expect(many, 403);
    });

    test("a batch entry's ifNoneExist that finds a log entry", () async {
      final (status, body) = await send(
        await phoneSession(),
        'POST',
        '/',
        body: {
          'resourceType': 'Bundle',
          'type': 'batch',
          'entry': [
            {
              'resource': auditEvent('zz'),
              'request': {
                'method': 'POST',
                'url': 'AuditEvent',
                'ifNoneExist': '_id=a1',
              },
            },
          ],
        },
      );
      expect(status, 200, reason: body);
      expect(carriesAuditEvent(body), isFalse);
      expect(body, contains('403'));
    });

    test(r'a system $export that names the log', () async {
      final app = await issueTestToken(
        db,
        username: 'system-app',
        scopes: ['system/*.rs'],
      );
      final (status, body) = await send(
        app,
        'GET',
        r'/$export?_type=AuditEvent',
        headers: {'prefer': 'respond-async'},
      );
      expect(status, 403, reason: body);
      expect(await exported(admin, r'/$export?_type=AuditEvent'), {
        'AuditEvent',
      });
    });

    test(r'a Group $export naming only types outside the compartment',
        () async {
      await db.saveResource(
        fhir.FhirGroup.fromJson({
          'resourceType': 'Group',
          'id': 'g1',
          'type': 'person',
          'actual': true,
          'member': [
            {
              'entity': {'reference': 'Patient/p1'},
            },
          ],
        }),
      );
      // It exported every type, the log included: an empty type filter
      // reads as "all".
      expect(
        await exported(clinician, r'/Group/g1/$export?_type=Medication'),
        isEmpty,
      );
    });

    test('a log entry written after the export was asked for', () async {
      // The store held no log when the export was asked for; the worker
      // reads the store's types when it runs.
      await db.deleteResource(fhir.R4ResourceType.AuditEvent, 'a1');
      final app = await issueTestToken(
        db,
        username: 'system-app',
        scopes: ['system/*.rs'],
      );
      final kick = await handler(
        testRequest(
          'GET',
          r'/$export',
          authToken: app,
          headers: {'prefer': 'respond-async'},
        ),
      );
      expect(kick.statusCode, 202, reason: await kick.readAsString());
      await db.saveResource(fhir.AuditEvent.fromJson(auditEvent('late')));
      final jobId = kick.headers['content-location']!.split('/').last;
      final done = await pollExport(handler, jobId, authToken: app);
      final manifest =
          jsonDecode(await done.readAsString()) as Map<String, dynamic>;
      expect(
        [for (final o in manifest['output'] as List) (o as Map)['type']],
        isNot(contains('AuditEvent')),
      );
    });
  });

  group('whoever may read the log', () {
    for (final (who, token) in [
      ('admin', () => admin),
      ('named', () => named),
    ]) {
      test('reads it: $who', () async {
        final (status, body) = await send(token(), 'GET', '/AuditEvent/a1');
        expect(status, 200, reason: body);
        expect(carriesAuditEvent(body), isTrue);
      });
    }

    test('finds it in system history: admin', () async {
      final (status, body) = await send(admin, 'GET', '/_history');
      expect(status, 200, reason: body);
      expect(carriesAuditEvent(body), isTrue);
    });
  });
}
