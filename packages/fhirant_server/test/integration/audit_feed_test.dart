import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A device sending its own log to this server: IHE ITI-20 FHIR Feed
/// (auth/audit_feed.dart). A phone may add the AuditEvents it recorded
/// about itself, signed in as the registered app its device id names, and
/// nothing else: not another device's, not without being a device, not a
/// change to one already kept, not an invalid one.

const _phone = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
const _otherPhone = 'urn:uuid:0a1b2c3d-4e5f-4061-8273-94a5b6c7d8e9';
const _person = 'urn:uuid:3f2a9c1e-5b7d-4e8f-9a0b-1c2d3e4f5a6b';

/// A sign-in on [device], shaped as scarab writes one
/// (lib/core/security/sign_in_audit.dart): DICOM User Authentication,
/// Login, the person by their id, the phone as the observer.
Map<String, dynamic> _signIn({
  String device = _phone,
  String system = 'urn:ietf:rfc:3986',
}) =>
    {
      'resourceType': 'AuditEvent',
      'type': {
        'system': 'http://dicom.nema.org/resources/ontology/DCM',
        'code': '110114',
        'display': 'User Authentication',
      },
      'subtype': [
        {
          'system': 'http://dicom.nema.org/resources/ontology/DCM',
          'code': '110122',
          'display': 'Login',
        },
      ],
      'action': 'E',
      'recorded': '2026-12-06T08:00:00Z',
      'outcome': '0',
      'agent': [
        {
          'who': {
            'reference': 'Practitioner/on-the-phone',
            'identifier': {'system': 'urn:ietf:rfc:3986', 'value': _person},
          },
          'requestor': true,
        },
      ],
      'source': {
        'observer': {
          'type': 'Device',
          'identifier': {'system': system, 'value': device},
          'display': 'Scarab on this device',
        },
      },
    };

/// The definitions validation reads, from the specification this server
/// ships (assets/fhir_spec), as the server loads them on first boot: the
/// data types, the AuditEvent definition and the value sets.
Future<void> _loadDefinitions(FhirAntDb db) async {
  const dir = 'assets/fhir_spec';
  Stream<String> lines(String file, [bool Function(String)? keep]) =>
      Stream.fromIterable(
        File('$dir/$file')
            .readAsLinesSync()
            .where((l) => l.trim().isNotEmpty && (keep?.call(l) ?? true)),
      );
  await loadSpecLines(db, lines('profiles-types.ndjson'), 'types');
  await loadSpecLines(
    db,
    lines(
      'profiles-resources.ndjson',
      (l) => l.contains(
        '"url":"http://hl7.org/fhir/StructureDefinition/AuditEvent"',
      ),
    ),
    'resources',
  );
  await loadSpecLines(db, lines('valuesets.ndjson'), 'valuesets');
}

void main() {
  late FhirAntDb db;
  late Handler handler;
  late String phone;

  /// A session of the app [clientId] for an account with `user/*.cruds`.
  Future<String> deviceToken(String clientId, {String user = 'nurse'}) async {
    await issueTestToken(db, username: user, scopes: ['user/*.cruds']);
    final account = (await db.getUserByUsername(user))!;
    return JwtService(testJwtSecret).generateToken(
      subject: account.accountKey,
      scopes: ['user/*.cruds'],
      generation: account.tokenGeneration,
      clientId: clientId,
    );
  }

  setUp(() async {
    final server = await createTestServer();
    db = server.db;
    handler = server.handler;
    await _loadDefinitions(db);
    await registerTestApp(db, clientId: _phone);
    phone = await deviceToken(_phone);
  });
  tearDown(() => db.close());

  Future<Response> send(
    String method,
    String path, {
    Object? body,
    required String token,
    String contentType = 'application/fhir+json',
  }) async =>
      handler(
        testRequest(
          method,
          path,
          body: body == null ? null : jsonEncode(body),
          headers: {'content-type': contentType},
          authToken: token,
        ),
      );

  Future<Map<String, dynamic>> json(Response r) async =>
      jsonDecode(await r.readAsString()) as Map<String, dynamic>;

  Map<String, dynamic> batch(List<Map<String, dynamic>> events) => {
        'resourceType': 'Bundle',
        'type': 'batch',
        'entry': [
          for (final e in events)
            {
              'resource': e,
              'request': {'method': 'POST', 'url': 'AuditEvent'},
            },
        ],
      };

  /// The AuditEvents the device sent that were kept: those naming a phone
  /// as their observer.
  Future<List<fhir.AuditEvent>> kept() async =>
      (await db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
          .whereType<fhir.AuditEvent>()
          .where((e) => e.source.observer.type?.valueString == 'Device')
          .toList();

  /// The server's own record of the request that stored [id], once the
  /// audit queue has written it.
  Future<fhir.AuditEvent?> serverRecordOf(String id) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      final all = (await db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
          .whereType<fhir.AuditEvent>();
      for (final e in all) {
        if (e.entity?.any(
              (x) => x.what?.reference?.valueString == 'AuditEvent/$id',
            ) ??
            false) {
          return e;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    return null;
  }

  group('a device adds its own log', () {
    test('one entry: kept, and recorded by the server', () async {
      final r =
          await send('POST', '/AuditEvent', body: _signIn(), token: phone);
      expect(r.statusCode, 201, reason: await r.readAsString());
      final stored = await kept();
      expect(stored, hasLength(1));
      expect(
        stored.single.source.observer.identifier!.value!.valueString,
        _phone,
      );
      final record = await serverRecordOf(stored.single.id!.valueString!);
      expect(record, isNotNull, reason: 'the server records each one it kept');
      expect(record!.action?.valueString, 'C');
    });

    test('a batch, each entry answered on its own', () async {
      final invalid = _signIn()..remove('recorded');
      final r = await send(
        'POST',
        '/',
        body: batch([
          _signIn(),
          _signIn(device: _otherPhone),
          invalid,
          _signIn(),
        ]),
        token: phone,
      );
      final text = await r.readAsString();
      expect(r.statusCode, 200, reason: text);
      final reply = jsonDecode(text) as Map<String, dynamic>;
      expect(reply['type'], 'batch-response');
      final statuses = [
        for (final e in reply['entry'] as List)
          ((e as Map)['response'] as Map)['status'] as String,
      ];
      expect(statuses[0], startsWith('201'));
      expect(statuses[1], startsWith('403'));
      expect(statuses[2], startsWith('400'));
      expect(statuses[3], startsWith('201'));
      expect(await kept(), hasLength(2));
    });

    test('found again by the person it names', () async {
      await send('POST', '/AuditEvent', body: _signIn(), token: phone);
      // Searched by whoever looks after the server: a phone (a nurse's
      // `user/*.cruds`) may add its own log but not read the server's
      // (Principal.mayReadAuditLog, 2026-12-19).
      final admin = await issueTestToken(
        db,
        username: 'log-reader',
        role: 'admin',
      );
      final r = await send(
        'GET',
        '/AuditEvent?agent:identifier=urn:ietf:rfc:3986|$_person',
        token: admin,
      );
      expect(r.statusCode, 200);
      final found = await json(r);
      expect(found['total'], 1);
    });
  });

  group('refused', () {
    test("another device's entry", () async {
      final r = await send(
        'POST',
        '/AuditEvent',
        body: _signIn(device: _otherPhone),
        token: phone,
      );
      expect(r.statusCode, 403);
      expect(await kept(), isEmpty);
    });

    test('an entry naming the device under another system', () async {
      final r = await send(
        'POST',
        '/AuditEvent',
        body: _signIn(system: 'urn:oid:1.2.3'),
        token: phone,
      );
      expect(r.statusCode, 403);
      expect(await kept(), isEmpty);
    });

    test('an entry naming no device at all', () async {
      final event = _signIn();
      (event['source'] as Map)['observer'] = {'display': 'a phone'};
      final r = await send('POST', '/AuditEvent', body: event, token: phone);
      expect(r.statusCode, 403);
      expect(await kept(), isEmpty);
    });

    test('a caller that is not a device, the administrator included', () async {
      for (final (user, role, scopes) in [
        ('clin', 'clinician', ['user/*.cruds']),
        ('boss', 'admin', ['system/*.*']),
      ]) {
        final token = await issueTestToken(
          db,
          username: user,
          role: role,
          scopes: scopes,
        );
        expect(
          (await send('POST', '/AuditEvent', body: _signIn(), token: token))
              .statusCode,
          403,
          reason: user,
        );
        final r =
            await send('POST', '/', body: batch([_signIn()]), token: token);
        final status = (((await json(r))['entry'] as List).single
            as Map)['response']['status'] as String;
        expect(status, startsWith('403'), reason: '$user, as a batch entry');
      }
      expect(await kept(), isEmpty);
    });

    test('a device whose app was removed', () async {
      await db.deleteOAuthClient(_phone);
      final r =
          await send('POST', '/AuditEvent', body: _signIn(), token: phone);
      expect(r.statusCode, 401);
      expect(await kept(), isEmpty);
    });

    test('an entry that is not a valid AuditEvent', () async {
      final event = _signIn()..['action'] = 'X';
      final r = await send('POST', '/AuditEvent', body: event, token: phone);
      expect(r.statusCode, 400);
      expect(await kept(), isEmpty);
    });

    test('any change to an entry already kept, by the device that sent it',
        () async {
      final created =
          await send('POST', '/AuditEvent', body: _signIn(), token: phone);
      final id = (await json(created))['id'] as String;
      final changed = _signIn()
        ..['id'] = id
        ..['outcome'] = '8';
      expect(
        (await send('PUT', '/AuditEvent/$id', body: changed, token: phone))
            .statusCode,
        403,
      );
      expect(
        (await send(
          'PATCH',
          '/AuditEvent/$id',
          body: [
            {'op': 'replace', 'path': '/outcome', 'value': '8'},
          ],
          token: phone,
          contentType: 'application/json-patch+json',
        ))
            .statusCode,
        403,
      );
      expect(
        (await send('DELETE', '/AuditEvent/$id', token: phone)).statusCode,
        403,
      );
      expect(
        (await send(
          'POST',
          '/AuditEvent/$id/\$meta-add',
          body: {
            'resourceType': 'Parameters',
            'parameter': [
              {
                'name': 'meta',
                'valueMeta': {
                  'tag': [
                    {'system': 'urn:x', 'code': 'y'},
                  ],
                },
              },
            ],
          },
          token: phone,
        ))
            .statusCode,
        403,
      );
      final r = await send(
        'POST',
        '/',
        body: {
          'resourceType': 'Bundle',
          'type': 'batch',
          'entry': [
            {
              'resource': changed,
              'request': {'method': 'PUT', 'url': 'AuditEvent/$id'},
            },
            {
              'request': {'method': 'DELETE', 'url': 'AuditEvent/$id'},
            },
          ],
        },
        token: phone,
      );
      for (final e in (await json(r))['entry'] as List) {
        expect(
          ((e as Map)['response'] as Map)['status'] as String,
          startsWith('403'),
        );
      }
      final stored = await db.getResource(fhir.R4ResourceType.AuditEvent, id);
      expect(stored!.meta!.versionId!.valueString, '1');
      expect((stored as fhir.AuditEvent).outcome?.valueString, '0');
    });
  });

  test('without the definitions to validate against, nothing is kept',
      () async {
    final bare = await createTestServer();
    addTearDown(bare.db.close);
    await registerTestApp(bare.db, clientId: _phone);
    await issueTestToken(bare.db, username: 'nurse', scopes: ['user/*.cruds']);
    final account = (await bare.db.getUserByUsername('nurse'))!;
    final token = JwtService(testJwtSecret).generateToken(
      subject: account.accountKey,
      scopes: ['user/*.cruds'],
      generation: account.tokenGeneration,
      clientId: _phone,
    );
    final r = await bare.handler(
      testRequest(
        'POST',
        '/AuditEvent',
        body: jsonEncode(_signIn()),
        headers: {'content-type': 'application/fhir+json'},
        authToken: token,
      ),
    );
    expect(r.statusCode, 422);
    final events =
        await bare.db.getResourcesByType(fhir.R4ResourceType.AuditEvent);
    expect(
      events.whereType<fhir.AuditEvent>().where(
            (e) => e.source.observer.type?.valueString == 'Device',
          ),
      isEmpty,
    );
  });
}
