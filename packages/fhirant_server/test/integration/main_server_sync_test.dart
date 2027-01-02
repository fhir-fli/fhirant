import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show noteReasonUrl, personIdSystem;
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Phones that keep the main server's records sync with it (Scarab
/// SYNC-PLAN.md): a main server over HTTPS with its own certificate, pinned,
/// and phones, each a fhirant store with no port open, registered at the
/// main server for their access log alone, as the QR code registers them.
/// A phone syncs as the people on it (Grey 2026-12-16): each version goes up
/// as the person who saved it, once an administrator of the main server has
/// approved that person on that phone (auth/person_grant.dart).

const _amina = PhonePerson(
  id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111',
  name: 'Amina Okello',
);
const _aminaId = '6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
const _okot = PhonePerson(
  id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222',
  name: 'Okot Ojok',
);
const _okotId = '6f1c2c1e-0f0a-4c3b-9d0e-222222222222';
const _akello = PhonePerson(
  id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-333333333333',
  name: 'Akello Grace',
);
const _akelloId = '6f1c2c1e-0f0a-4c3b-9d0e-333333333333';

/// Answers 503 to the next `$sync-up` once [failNext] is set: the main
/// server out of reach for one call.
class _Flaky extends http.BaseClient {
  _Flaky(this.inner);
  final http.Client inner;
  bool failNext = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (failNext && request.url.path.endsWith(r'$sync-up')) {
      failNext = false;
      return http.StreamedResponse(Stream.value(utf8.encode('down')), 503);
    }
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

/// One phone: its store, its in-process request handling, its sync and
/// the people on it.
/// Answers every `$sync-up` with [status] and [body] itself; passes the
/// rest on.
class _AnswersUp extends http.BaseClient {
  _AnswersUp(this.inner, this.status, this.body);
  final http.Client inner;
  final int status;
  final String body;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path.endsWith(r'$sync-up')) {
      return http.StreamedResponse(
        Stream.value(utf8.encode(body)),
        status,
        headers: {'retry-after': '0'},
      );
    }
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}

class _Phone {
  _Phone(this.db, this.server, this.sync, this.people);
  final FhirAntDb db;
  final FhirAntServer server;
  final MainServerSync sync;
  final List<PhonePerson> people;
}

void main() {
  late FhirAntDb mainServerDb;
  late FhirAntServer mainServer;
  late String mainServerBase;
  late String mainServerCertificate;
  late http.Client toMainServer;
  late String mainServerAdmin;
  final phones = <_Phone>[];
  // Run once at the main server's next reading of its clock in a
  // `$sync-up`: after it read what it holds, before it writes.
  void Function()? atMainClock;

  setUp(() async {
    atMainClock = null;
    mainServerDb = FhirAntDb(NativeDatabase.memory())
      ..savesSaverInVersion = true;
    await mainServerDb.initialize();
    mainServer = FhirAntServer(
      mainServerDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      syncClock: () {
        final hook = atMainClock;
        atMainClock = null;
        hook?.call();
        return DateTime.now();
      },
    );
    final tls = generateTlsIdentity();
    mainServerCertificate = sha256
        .convert(certificateDer(tls.certificatePem))
        .bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
    await mainServer.startHttps(0, tls.privateKeyPem, tls.certificatePem);
    mainServerBase = 'https://127.0.0.1:${mainServer.port}';
    mainServer.baseUrl = mainServerBase;
    toMainServer = AuditForwarder.pinnedClient(mainServerCertificate);
    mainServerAdmin = await issueTestToken(
      mainServerDb,
      username: 'main-server-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
  });
  tearDown(() async {
    toMainServer.close();
    await mainServer.stop();
    await mainServerDb.close();
    for (final p in phones) {
      await p.db.close();
    }
    phones.clear();
  });

  Future<_Phone> newPhone([
    List<PhonePerson> people = const [_amina],
    http.Client Function(http.Client)? wrapClient,
    Handler Function(Handler)? wrapRouter,
    DateTime Function()? now,
  ]) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    final phone = _Phone(
      db,
      server,
      MainServerSync(
        db,
        router: (wrapRouter ?? (h) => h)(server.createRouter().call),
        localBase: Uri.parse('http://127.0.0.1'),
        client: (certificate) => (wrapClient ?? (c) => c)(
          AuditForwarder.pinnedClient(certificate),
        ),
        now: now,
      ),
      people,
    );
    phones.add(phone);
    return phone;
  }

  /// Registers [phone] at the main server as a device for its access log.
  Future<void> register(_Phone phone) async {
    final identity = await DeviceIdentity.load(phone.db);
    final r = await toMainServer.put(
      Uri.parse(
        '$mainServerBase/admin/clients/'
        '${Uri.encodeComponent(identity.clientId)}',
      ),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'name': 'Phone',
        'jwks': identity.publicJwks,
        'system_scopes': const [auditForwardScope],
        'device': true,
      }),
    );
    expect(r.statusCode, 201, reason: r.body);
  }

  Future<SyncJob?> startSync(
    _Phone phone, {
    List<PhonePerson>? people,
    bool Function()? shouldStop,
  }) =>
      phone.sync.startAsPeople(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        people: people ?? phone.people,
        shouldStop: shouldStop,
      );

  /// The main server's administrator approves [person] on [phone], with
  /// [role]; the phone must have asked.
  Future<void> approve(
    _Phone phone,
    PhonePerson person, {
    String role = 'clinician',
    bool canAddPeople = false,
    bool saysYes = false,
  }) async {
    final identity = await DeviceIdentity.load(phone.db);
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/phone-people/approve'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'person_id': person.id,
        'client_id': identity.clientId,
        'role': role,
        'can_add_people': canAddPeople,
      }),
    );
    if (!saysYes) {
      expect(r.statusCode, 200, reason: r.body);
      return;
    }
    // Two administrators count, and the person has an account: another
    // phone for them waits for their own yes (2027-01-01).
    expect(r.statusCode, 202, reason: r.body);
    final account = (await mainServerDb.getUserByPersonId(person.id))!;
    final change = (jsonDecode(r.body) as Map)['change'] as Map;
    final yes = await toMainServer.post(
      Uri.parse('$mainServerBase/auth/changes/${change['id']}/approve'),
      headers: {
        'Authorization': 'Bearer ${await issueTestToken(
          mainServerDb,
          username: account.username,
        )}',
        'Content-Type': 'application/json',
      },
      body: '{}',
    );
    expect(yes.statusCode, 200, reason: yes.body);
  }

  /// Registers [phone], lets it ask for its people (a sync that stops at
  /// the sign-in), and approves [approved] of them (all when null).
  Future<void> enrol(
    _Phone phone, {
    List<PhonePerson>? approved,
    String role = 'clinician',
    bool canAddPeople = false,
    bool saysYes = false,
  }) async {
    await register(phone);
    await expectLater(startSync(phone), throwsA(isA<PersonSignInFailure>()));
    for (final p in approved ?? phone.people) {
      await approve(
        phone,
        p,
        role: role,
        canAddPeople: canAddPeople,
        saysYes: saysYes,
      );
    }
  }

  /// Runs one sync of [phone] with the main server to its end.
  Future<SyncJob> syncNow(_Phone phone, {List<PhonePerson>? people}) async {
    final job = await startSync(phone, people: people);
    expect(job, isNotNull);
    await job!.done;
    return job;
  }

  /// Saves on [db] as [person] (the phone's own screens save inside such a
  /// zone), or as nobody when [person] is null (the main server's own).
  Future<void> save(
    FhirAntDb db,
    Map<String, dynamic> fields, {
    PhonePerson? by = _amina,
  }) async {
    // Saves a few milliseconds apart, so "later" is unambiguous.
    await Future<void>.delayed(const Duration(milliseconds: 3));
    Future<void> write() => db.saveResource(
          fhir.Patient.fromJson({'resourceType': 'Patient', ...fields}),
        );
    if (by == null || identical(db, mainServerDb)) {
      await write();
    } else {
      await runZoned(write, zoneValues: {savedByZoneKey: by.id});
    }
  }

  Future<Map<String, dynamic>?> read(FhirAntDb db, String id) async =>
      (await db.getResource(fhir.R4ResourceType.Patient, id))?.toJson();

  /// Who the main server recorded as saving each version of Patient/[id].
  Future<Map<String, String>> saversAbove(String id) async =>
      (await mainServerDb.versionSavers(['Patient/$id']))['Patient/$id'] ??
      const {};

  test('a List goes up and comes down by its FHIR name', () async {
    // Its enum member is FhirList (so are FhirGroup and FhirEndpoint, which
    // a clinician may not write); a key built from that named no record
    // that was sent (Scarab security, 2026-12-26: a List's versions had no
    // saver).
    final a = await newPhone();
    final b = await newPhone([_okot]);
    await enrol(a);
    await enrol(b);
    await runZoned(
      () => a.db.saveResource(
        fhir.Resource.fromJson({
          'resourceType': 'List',
          'id': 'l1',
          'status': 'current',
          'mode': 'working',
        }),
      ),
      zoneValues: {savedByZoneKey: _amina.id},
    );
    final up = await syncNow(a);
    expect(up.error, isNull);
    expect(up.report.waiting, isEmpty);
    expect(up.report.writtenToPeer, 1);
    expect(
      await mainServerDb.getResource(fhir.R4ResourceType.FhirList, 'l1'),
      isNotNull,
    );
    final down = await syncNow(b);
    expect(down.error, isNull);
    expect(
      await b.db.getResource(fhir.R4ResourceType.FhirList, 'l1'),
      isNotNull,
    );
  });

  test(
      "a note's amendment reaches the other phone holding the signed note "
      '(found by review, 2026-12-28)', () async {
    final a = await newPhone();
    final b = await newPhone([_okot]);
    await enrol(a);
    await enrol(b);
    Map<String, dynamic> note(String docStatus, String words) => {
          'resourceType': 'DocumentReference',
          'id': 'n1',
          if (docStatus == 'amended')
            'extension': [
              {
                'url': noteReasonUrl,
                'valueCodeableConcept': {'text': 'Wrong dose'},
              },
            ],
          'status': 'current',
          'docStatus': docStatus,
          'subject': {'reference': 'Patient/p1'},
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
          ],
          if (docStatus != 'preliminary')
            'authenticator': {'reference': 'Practitioner/$_aminaId'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        };
    Future<void> saveOnA(Map<String, dynamic> json) => runZoned(
          () => a.db.saveResource(fhir.Resource.fromJson(json)),
          zoneValues: {savedByZoneKey: _amina.id},
        );
    await saveOnA({
      'resourceType': 'Practitioner',
      'id': _aminaId,
      'identifier': [
        {'system': personIdSystem, 'value': _amina.id},
      ],
    });
    await saveOnA({'resourceType': 'Patient', 'id': 'p1'});
    await saveOnA(note('final', 'Amoxicillin 500 mg'));
    expect((await syncNow(a)).report.waiting, isEmpty);
    expect((await syncNow(b)).report.failures, isEmpty);
    await saveOnA(note('amended', 'Amoxicillin 250 mg'));
    final up = await syncNow(a);
    expect(up.report.waiting, isEmpty);
    expect(up.report.failures, isEmpty);
    final down = await syncNow(b);
    expect(down.report.failures, isEmpty);
    final held =
        await b.db.getResource(fhir.R4ResourceType.DocumentReference, 'n1');
    expect((held! as fhir.DocumentReference).docStatus?.valueString, 'amended');
  });

  // Until 2026-12-30 a signed note that came down signed with other words
  // was refused too. It no longer is (request_authorization.dart
  // `_downRefusal`): the level above may itself be overruled by the one
  // above it, and then hands down a signed note in place of the signed
  // note it served (note_sync_chain_test.dart, where the phone stayed on
  // the old one for good). The refusal kept little: the same words could
  // come down marked amended, with any reason.
  test(
      'a signed note made a draft or deleted above, as no rule there lets '
      'it be, is not copied down; one signed again there is (found by '
      'review, 2026-12-28: an administrator may point a sync at any '
      'server)', () async {
    final a = await newPhone();
    final b = await newPhone([_okot]);
    await enrol(a);
    await enrol(b);
    fhir.Resource note(String id, String words, {bool signed = true}) =>
        fhir.Resource.fromJson({
          'resourceType': 'DocumentReference',
          'id': id,
          'status': 'current',
          'docStatus': signed ? 'final' : 'preliminary',
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
          ],
          if (signed) 'authenticator': {'reference': 'Practitioner/$_aminaId'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        });
    Future<void> saveOnA(fhir.Resource r) => runZoned(
          () => a.db.saveResource(r),
          zoneValues: {savedByZoneKey: _amina.id},
        );
    await saveOnA(
      fhir.Resource.fromJson({
        'resourceType': 'Practitioner',
        'id': _aminaId,
        'identifier': [
          {'system': personIdSystem, 'value': _amina.id},
        ],
      }),
    );
    await saveOnA(note('kept', 'As signed'));
    await saveOnA(note('gone', 'As signed'));
    await saveOnA(note('again', 'As signed'));
    await saveOnA(note('noreason', 'As signed'));
    expect((await syncNow(a)).report.waiting, isEmpty);
    expect((await syncNow(b)).report.failures, isEmpty);
    // Straight to the store above, past every rule: what a server that
    // does not keep it would send.
    await mainServerDb.saveResource(
      note('kept', 'Rewritten', signed: false),
    );
    await mainServerDb.saveResource(note('again', 'Signed again'));
    await mainServerDb.saveResource(
      fhir.Resource.fromJson({
        ...note('noreason', 'Amended').toJson(),
        'docStatus': 'amended',
      }),
    );
    await mainServerDb.deleteResource(
      fhir.R4ResourceType.DocumentReference,
      'gone',
    );
    final down = await syncNow(b);
    expect(
      {for (final f in down.report.failures) f.split(':').first},
      {
        'DocumentReference/kept',
        'DocumentReference/gone',
        'DocumentReference/noreason',
      },
    );
    String? words(fhir.Resource? r) => r == null
        ? null
        : utf8.decode(
            base64Decode(
              (r as fhir.DocumentReference)
                  .content
                  .first
                  .attachment
                  .data!
                  .valueString!,
            ),
          );
    for (final id in ['kept', 'gone', 'noreason']) {
      expect(
        words(
          await b.db.getResource(fhir.R4ResourceType.DocumentReference, id),
        ),
        'As signed',
        reason: id,
      );
    }
    expect(
      words(
        await b.db.getResource(fhir.R4ResourceType.DocumentReference, 'again'),
      ),
      'Signed again',
    );
  });

  test(
      "a record tried again once its writer's Practitioner is in goes "
      'through the same way as the first time: a version it cannot store '
      'is left out (found by review, 2026-12-28)', () async {
    final a = await newPhone();
    await enrol(a);
    Future<void> saveOnA(Map<String, dynamic> json) => runZoned(
          () => a.db.saveResource(fhir.Resource.fromJson(json)),
          zoneValues: {savedByZoneKey: _amina.id},
        );
    Map<String, dynamic> note(String docStatus, {bool badCode = false}) => {
          'resourceType': 'DocumentReference',
          'id': 'n2',
          'status': 'current',
          'docStatus': docStatus,
          // A code document-relationship-type does not define (a required
          // binding: utils/unknown_codes.dart), refused 400 after the
          // check of who may write it.
          if (badCode)
            'relatesTo': [
              {
                'code': 'not-a-code',
                'target': {'reference': 'DocumentReference/other'},
              },
            ],
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
          ],
          if (docStatus != 'preliminary')
            'authenticator': {'reference': 'Practitioner/$_aminaId'},
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode('Seen')),
              },
            },
          ],
        };
    await saveOnA({
      'resourceType': 'Practitioner',
      'id': _aminaId,
      'identifier': [
        {'system': personIdSystem, 'value': _amina.id},
      ],
    });
    await saveOnA(note('preliminary', badCode: true));
    await saveOnA(note('final'));
    final up = await syncNow(a);
    expect(up.report.waiting, isEmpty);
    expect(up.report.failures, isEmpty);
    final held = await mainServerDb.getResource(
      fhir.R4ResourceType.DocumentReference,
      'n2',
    );
    expect(
      (held! as fhir.DocumentReference).docStatus?.valueString,
      'final',
    );
  });

  test(
      'a record saved on one phone reaches the main server and the other phone',
      () async {
    final a = await newPhone();
    final b = await newPhone([_okot]);
    await enrol(a);
    await enrol(b);
    await save(a.db, {
      'id': 'p1',
      'name': [
        {'family': 'Okello'},
      ],
    });
    final first = await syncNow(a);
    expect(first.error, isNull);
    expect(first.report.writtenToPeer, 1);
    expect((await read(mainServerDb, 'p1'))!['name'], [
      {'family': 'Okello'},
    ]);
    final second = await syncNow(b);
    expect(second.error, isNull);
    expect((await read(b.db, 'p1'))!['name'], [
      {'family': 'Okello'},
    ]);
  });

  test(
      "a clinician's phone syncs up every record Scarab writes, and their "
      'own staff records', () async {
    // Scarab's demo records (test/fixtures/README.md) and the Practitioner
    // and PractitionerRole a phone writes when someone joins it
    // (Scarab session.dart, _practitionerFor and _saveRole). A clinician
    // holds a list, not user/*.* (auth/role_scopes.dart, Grey
    // 2026-12-26): every one of these must still go up.
    final records = <fhir.Resource>[
      for (final file in [
        'test/fixtures/scarab_demo_patient.json',
        'test/fixtures/scarab_demo_patients.json',
      ])
        for (final e in (jsonDecode(File(file).readAsStringSync())
            as Map<String, dynamic>)['entry'] as List)
          fhir.Resource.fromJson(
            (e as Map<String, dynamic>)['resource'] as Map<String, dynamic>,
          ),
      fhir.Practitioner.fromJson({
        'resourceType': 'Practitioner',
        'id': _aminaId,
        'identifier': [
          {'system': personIdSystem, 'value': _amina.id},
        ],
        'active': true,
        'name': [
          {'text': _amina.name},
        ],
      }),
      fhir.PractitionerRole.fromJson({
        'resourceType': 'PractitionerRole',
        'id': 'amina-role',
        'practitioner': {'reference': 'Practitioner/$_aminaId'},
        'code': [
          {'text': 'Nurse'},
        ],
      }),
      // A note Amina wrote and signed herself, which goes up.
      fhir.DocumentReference.fromJson({
        'resourceType': 'DocumentReference',
        'id': 'amina-note',
        'status': 'current',
        'docStatus': 'final',
        'subject': {
          'reference': 'Patient/a8f59b39-fd98-51c1-98cc-09c3315fbad8',
        },
        'author': [
          {'reference': 'Practitioner/$_aminaId'},
        ],
        'authenticator': {'reference': 'Practitioner/$_aminaId'},
        'content': [
          {
            'attachment': {
              'contentType': 'text/plain',
              'data': base64Encode(utf8.encode('Seen on the ward round.')),
            },
          },
        ],
      }),
    ];
    final types = {for (final r in records) r.resourceTypeString};
    // The 15 types in Scarab's demo patient and the two in its patient
    // list (Patient, RelatedPerson; Patient is in both), and the two
    // staff records.
    expect(types, hasLength(18));
    expect(types, containsAll(['Observation', 'Practitioner', 'Task']));
    final a = await newPhone();
    await enrol(a);
    for (final r in records) {
      await runZoned(
        () => a.db.saveResource(r),
        zoneValues: {savedByZoneKey: _amina.id},
      );
    }
    final job = await syncNow(a);
    expect(job.error, isNull);
    // Five of Scarab's radiology reports carry their text as a text/html
    // file (DiagnosticReport.presentedForm), a type this server does not
    // store (utils/file_type.dart): they wait on the phone, refused, and
    // are reported. Found 2026-12-26; not a matter of who may write what.
    final html = {
      for (final r in records)
        if (r is fhir.DiagnosticReport &&
            (r.presentedForm ?? const <fhir.Attachment>[])
                .any((f) => f.contentType?.valueString == 'text/html'))
          'DiagnosticReport/${r.id}',
    };
    expect(html, hasLength(5));
    // Scarab's seven demo notes were written by other clinicians (named
    // in author.display, no reference) and are signed (docStatus final)
    // with no authenticator. A signed note names its signer, and a note
    // is changed only by the person who wrote it (Grey 2026-12-28;
    // _noteRefusal in auth/request_authorization.dart): Amina may not
    // send them, so they wait, refused. Her own note goes up. Nothing
    // else is held back.
    final othersNotes = {
      for (final r in records)
        if (r is fhir.DocumentReference && r.id!.valueString != 'amina-note')
          'DocumentReference/${r.id}',
    };
    expect(othersNotes, hasLength(7));
    final heldBack = {...html, ...othersNotes};
    expect(job.report.failures, isEmpty);
    expect(job.report.retryLater, isEmpty);
    expect(
      {for (final w in job.report.waiting) w.split(':').first},
      heldBack,
    );
    expect(
      [
        for (final w in job.report.waiting)
          if (html.contains(w.split(':').first)) w,
      ],
      allOf(
        hasLength(5),
        everyElement(endsWith('the level above refused it (422)')),
      ),
    );
    expect(
      [
        for (final w in job.report.waiting)
          if (othersNotes.contains(w.split(':').first)) w,
      ],
      allOf(
        hasLength(7),
        // They are signed and name no signer (no authenticator), which
        // is refused before who wrote them is looked at.
        everyElement(contains('A signed note names its signer')),
      ),
    );
    final missing = [
      for (final r in records)
        if (await mainServerDb.getResource(
              fhir.R4ResourceType.fromString(r.resourceTypeString)!,
              r.id!.valueString!,
            ) ==
            null)
          '${r.resourceTypeString}/${r.id}',
    ];
    expect(missing.toSet(), heldBack);
    expect(job.report.writtenToPeer, records.length - heldBack.length);
  });

  for (final canAddPeople in [true, false]) {
    test(
        'a person who ${canAddPeople ? 'may' : 'may not'} add people adds '
        "someone on the phone: the new person's staff records "
        '${canAddPeople ? 'go up' : 'wait, refused'}', () async {
      // Scarab writes a new person's Practitioner and role as the person
      // adding them (session.dart, savedBy the current account), and an
      // occupation change to someone else's role the same way
      // (setOccupation). Grey 2026-12-26: the main server lets a person
      // who may add people do so; only its administrator gives that.
      final staff = <fhir.Resource>[
        fhir.Practitioner.fromJson({
          'resourceType': 'Practitioner',
          'id': _okotId,
          'identifier': [
            {'system': personIdSystem, 'value': _okot.id},
          ],
          'name': [
            {'text': _okot.name},
          ],
        }),
        fhir.PractitionerRole.fromJson({
          'resourceType': 'PractitionerRole',
          'id': 'okot-role',
          'practitioner': {'reference': 'Practitioner/$_okotId'},
          'code': [
            {'text': 'Nurse'},
          ],
        }),
      ];
      final a = await newPhone();
      await enrol(a, canAddPeople: canAddPeople);
      for (final r in staff) {
        await runZoned(
          () => a.db.saveResource(r),
          zoneValues: {savedByZoneKey: _amina.id},
        );
      }
      final job = await syncNow(a);
      expect(job.error, isNull);
      final arrived = [
        for (final r in staff)
          if (await mainServerDb.getResource(
                fhir.R4ResourceType.fromString(r.resourceTypeString)!,
                r.id!.valueString!,
              ) !=
              null)
            '${r.resourceTypeString}/${r.id}',
      ];
      if (canAddPeople) {
        expect(
          arrived,
          ['Practitioner/$_okotId', 'PractitionerRole/okot-role'],
        );
        expect(job.report.waiting, isEmpty);
      } else {
        expect(arrived, isEmpty);
        expect(
          {for (final w in job.report.waiting) w.split(':').first},
          {'Practitioner/$_okotId', 'PractitionerRole/okot-role'},
        );
        expect(
          job.report.waiting,
          everyElement(contains('Amina Okello may not write it there')),
        );
      }
    });
  }

  test('when a sync with the main server last completed, read offline',
      () async {
    final a = await newPhone();
    await enrol(a);
    expect(await a.sync.lastCompleted(mainServer: mainServerBase), isNull);
    // Whole seconds: the store keeps the time to the second.
    final before = DateTime.now().subtract(const Duration(seconds: 1));
    await save(a.db, {'id': 'p1'});
    final job = await syncNow(a);
    expect(job.error, isNull);
    final first = await a.sync.lastCompleted(mainServer: mainServerBase);
    expect(first, isNotNull);
    expect(first!.isAfter(before), isTrue);
    expect(first.isAfter(DateTime.now()), isFalse);
    // A run with nothing to send or fetch completes too: an idle phone is
    // not shown as stale (Scarab security 2026-12-19). A second apart, so
    // the whole-second time can move.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final idle = await syncNow(a);
    expect(idle.error, isNull);
    expect(idle.report.writtenToPeer, 0);
    final second = await a.sync.lastCompleted(mainServer: mainServerBase);
    expect(second!.isAfter(first), isTrue);
    // Kept for that main server alone.
    expect(
      await a.sync.lastCompleted(mainServer: 'https://nowhere.invalid'),
      isNull,
    );
  });

  test('a change the main server refuses does not stop the others syncing',
      () async {
    // Review 2026-12-19: any refusal but a person's 403 was a failure, so
    // the cursor and "last synced" stayed where they were for good while
    // the change was refused again every run. Kept as refused and held by
    // name, as a person's 403 is, it is tried every run and the cursor
    // passes it.
    final a = await newPhone();
    await enrol(a);
    await syncNow(a);
    // A code the bound value set does not define: the main server answers
    // 400 (R4B http.html 3.1.0.8; utils/unknown_codes.dart).
    await save(a.db, {'id': 'bad', 'gender': 'not-a-gender'});
    await save(a.db, {'id': 'good'});
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(await read(mainServerDb, 'good'), isNotNull);
    expect(await read(mainServerDb, 'bad'), isNull);
    final refused = await a.sync.refusedChanges(mainServer: mainServerBase);
    expect(
      [for (final r in refused) (r.key, r.status)],
      [('Patient/bad', 400)],
    );
    final first = await a.sync.lastCompleted(mainServer: mainServerBase);
    // Tried again next run, and refused again; the time still moves.
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final again = await syncNow(a);
    expect(again.report.failures, isEmpty);
    expect(
      [
        for (final r in await a.sync.refusedChanges(mainServer: mainServerBase))
          r.key,
      ],
      ['Patient/bad'],
    );
    expect(
      (await a.sync.lastCompleted(mainServer: mainServerBase))!.isAfter(first!),
      isTrue,
    );
  });

  /// Every version of Patient/[id] the main server holds, oldest first.
  Future<List<Map<String, dynamic>>> historyAbove(String id) async => [
        for (final r in (await mainServerDb.getResourceHistory(
          fhir.R4ResourceType.Patient,
          id,
        ))
            .reversed)
          r.toJson(),
      ];

  // fhirant #194 (2026-12-19): every unsent version goes up in one
  // history Bundle, applied whole, so a record whose earlier version the
  // main server refused never went up again, even once put right. Grey
  // 2026-12-19: "don't save invalid resources": the main server keeps the
  // versions it can store and leaves out the ones it cannot, as CouchDB
  // replication stores no intermediate body and DHIS2's Android SDK sends
  // the corrected object (fhirant#194 comment).
  test(
      'a refused record put right on the phone goes up without the bad '
      'version', () async {
    final a = await newPhone();
    await enrol(a);
    await syncNow(a);
    await save(a.db, {'id': 'bad', 'gender': 'not-a-gender'});
    await syncNow(a);
    expect(await read(mainServerDb, 'bad'), isNull);
    await save(a.db, {'id': 'bad', 'gender': 'female'});
    await save(
      a.db,
      {'id': 'bad', 'gender': 'female', 'birthDate': '1990-01-01'},
    );
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(job.report.waiting, isEmpty);
    expect(await a.sync.refusedChanges(mainServer: mainServerBase), isEmpty);
    expect(
      [for (final v in await historyAbove('bad')) v['gender']],
      ['female', 'female'],
    );
    expect((await read(mainServerDb, 'bad'))!['birthDate'], '1990-01-01');
  });

  test('a bad version between good ones is left out, and the good kept',
      () async {
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {'id': 'p', 'gender': 'male'});
    await save(a.db, {'id': 'p', 'gender': 'not-a-gender'});
    await save(a.db, {'id': 'p', 'gender': 'female'});
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(await a.sync.refusedChanges(mainServer: mainServerBase), isEmpty);
    expect(
      [for (final v in await historyAbove('p')) v['gender']],
      ['male', 'female'],
    );
  });

  test('the values that lost are those to the versions kept', () async {
    // Review 2026-12-19: a value the left-out version replaced was listed
    // for review as lost to it, a value never stored.
    await save(mainServerDb, {'id': 'c', 'gender': 'male'}, by: null);
    final a = await newPhone();
    await enrol(a);
    await syncNow(a);
    await save(a.db, {'id': 'c', 'gender': 'not-a-gender'});
    await save(a.db, {'id': 'c', 'gender': 'female'});
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    expect((await read(mainServerDb, 'c'))!['gender'], 'female');
    final lost = [
      for (final c in await mainServerDb.syncClashes())
        if (c.key == 'Patient/c') (c.field, c.above, c.below),
    ];
    // The phone had male, and its kept version replaced it with female:
    // no clash (the main server compares the kept versions with what the
    // phone built on, Grey 2026-12-19). The left-out value is not listed.
    expect(lost, isEmpty);
    expect(
      [for (final v in await historyAbove('c')) v['gender']],
      ['male', 'female'],
    );
  });

  test('a fault while storing a version leaves none of the record out',
      () async {
    // Review 2026-12-19: a database fault on one version was answered as
    // that version's refusal, and the sync left a good version out.
    // A trigger stands in for the fault: it fails the store of a version
    // whose name is "fault-me", as a full disk would.
    for (final table in ['resources', 'resources_history']) {
      await mainServerDb.customStatement(
        'CREATE TRIGGER fault_$table BEFORE INSERT ON $table '
        "WHEN NEW.resource LIKE '%fault-me%' "
        "BEGIN SELECT RAISE(ABORT, 'simulated fault'); END",
      );
    }
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {
      'id': 'f',
      'name': [
        {'text': 'fault-me'},
      ],
    });
    await save(a.db, {
      'id': 'f',
      'name': [
        {'text': 'Okello'},
      ],
    });
    await save(a.db, {
      'id': 'f',
      'name': [
        {'text': 'Okello'},
      ],
      'birthDate': '1990-01-01',
    });
    await syncNow(a);
    expect(await historyAbove('f'), isEmpty);
    for (final table in ['resources', 'resources_history']) {
      await mainServerDb.customStatement('DROP TRIGGER fault_$table');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await syncNow(a);
    expect(await historyAbove('f'), hasLength(3));
  });

  test(
      'a record whose newest version is bad is refused, and none of it '
      'kept', () async {
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {'id': 'p', 'gender': 'male'});
    await save(a.db, {'id': 'p', 'gender': 'not-a-gender'});
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    expect(await read(mainServerDb, 'p'), isNull);
    expect(
      [
        for (final r in await a.sync.refusedChanges(mainServer: mainServerBase))
          (r.key, r.status),
      ],
      [('Patient/p', 400)],
    );
    // The phone keeps every version it saved.
    expect((await read(a.db, 'p'))!['gender'], 'not-a-gender');
  });

  test(
      'a version left out: what is listed as lost is what was written '
      '(review 2026-12-20)', () async {
    await save(
      mainServerDb,
      {'id': 'r', 'gender': 'male', 'birthDate': '1990-01-01'},
      by: null,
    );
    final a = await newPhone();
    await enrol(a);
    await syncNow(a);
    await save(
      a.db,
      {'id': 'r', 'gender': 'not-a-gender', 'birthDate': '1980-01-01'},
    );
    await save(
      mainServerDb,
      {'id': 'r', 'gender': 'male', 'birthDate': '1991-01-01'},
      by: null,
    );
    await save(
      a.db,
      {'id': 'r', 'gender': 'female', 'birthDate': '1980-01-01'},
    );
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    // The phone's 1980, saved after the main server's 1991, is kept, and
    // the main server's 1991 is listed as lost to it.
    final kept = (await read(mainServerDb, 'r'))!;
    expect(kept['birthDate'], '1980-01-01');
    expect(kept['gender'], 'female');
    final rows = [
      for (final c in await mainServerDb.syncClashes())
        if (c.key == 'Patient/r' && c.field == 'birthDate')
          (c.keptFromBelow, c.below, c.above),
    ];
    expect(rows, [(true, '"1980-01-01"', '"1991-01-01"')]);
    expect((await read(a.db, 'r'))!['birthDate'], '1980-01-01');
  });

  test(
      'a record whose newest version is bad is refused even when its bad '
      'value loses: the phone builds on it next', () async {
    // The version as sent is what the phone's next version is compared
    // with (`sentAs`); one that cannot be stored leaves nothing to build
    // on, so the record is refused, as when the bad value would win
    // (fhirant#194; Grey 2026-12-19: "don't save invalid resources").
    await save(mainServerDb, {'id': 'q', 'gender': 'male'}, by: null);
    final a = await newPhone();
    await enrol(a);
    await syncNow(a);
    await save(a.db, {'id': 'q', 'gender': 'not-a-gender'});
    await save(mainServerDb, {'id': 'q', 'gender': 'female'}, by: null);
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    expect(
      [
        for (final r in await a.sync.refusedChanges(mainServer: mainServerBase))
          (r.key, r.status),
      ],
      [('Patient/q', 400)],
    );
    expect(
      [for (final v in await historyAbove('q')) v['gender']],
      ['male', 'female'],
    );
    expect((await read(a.db, 'q'))!['gender'], 'not-a-gender');
  });

  /// The local-save extensions (sync/local_save.dart) on [meta], by url.
  Map<String, Object?> localSave(Map<String, dynamic>? meta) => {
        for (final e in (meta?['extension'] as List?) ?? const [])
          if ((e as Map)['url'] case final String url
              when url.startsWith(localSaveExtensionBase))
            url.substring(localSaveExtensionBase.length):
                e['valueInstant'] ?? e['valueUri'] ?? e['valueBoolean'],
      };

  // Grey 2026-12-19: the main server keeps, on each version it stores, when
  // and by whom it was saved where it was first saved (the phone); the
  // version's own lastUpdated is the main server's, as R4B
  // resource-definitions.html Meta.lastUpdated (read 2026-12-19) has it:
  // "The server / resource manager sets this value; what a client provides
  // is irrelevant."
  group('when and by whom a version was saved on the phone', () {
    test('kept on each version the main server stores', () async {
      final a = await newPhone();
      await enrol(a);
      await save(a.db, {'id': 'ls', 'gender': 'female'});
      await save(a.db, {'id': 'ls', 'gender': 'male'});
      final onPhone = [
        for (final v in await a.db.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'ls',
        ))
          (v.toJson()['meta'] as Map)['lastUpdated'],
      ].reversed.toList();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await syncNow(a);
      final above = [
        for (final v in await mainServerDb.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'ls',
        ))
          v.toJson()['meta'] as Map<String, dynamic>,
      ].reversed.toList();
      expect(above, hasLength(2));
      for (var i = 0; i < 2; i++) {
        expect(localSave(above[i]), {
          'saved-at': onPhone[i],
          'saved-by': _amina.id,
        });
        expect(above[i]['lastUpdated'], isNot(onPhone[i]));
      }
    });

    test('kept on a delete', () async {
      final a = await newPhone();
      // Deleting a patient is an administrator's (auth/role_scopes.dart).
      await enrol(a, role: 'admin');
      await save(a.db, {'id': 'ld'});
      await syncNow(a);
      await runZoned(
        () => a.db.deleteResource(fhir.R4ResourceType.Patient, 'ld'),
        zoneValues: {savedByZoneKey: _amina.id},
      );
      final deletedAt = (await a.db.getHistory(
        fhir.R4ResourceType.Patient,
        'ld',
      ))
          .first
          .lastUpdated;
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await syncNow(a);
      final tomb =
          (await mainServerDb.getHistory(fhir.R4ResourceType.Patient, 'ld'))
              .first;
      expect(tomb.deleted, isTrue);
      // A delete's time goes up in milliseconds (`UpVersion.deletedAt`), so
      // that is what is kept of it; the phone's own record of the delete
      // holds the microsecond too (fhir_db 0.17.1).
      expect(
        DateTime.parse(localSave(tomb.meta)['saved-at']! as String),
        DateTime.fromMillisecondsSinceEpoch(
          deletedAt.millisecondsSinceEpoch,
          isUtc: true,
        ),
      );
      expect(localSave(tomb.meta)['saved-by'], _amina.id);
    });

    test('never on a phone', () async {
      final a = await newPhone();
      final b = await newPhone();
      await enrol(a);
      await enrol(b);
      await save(a.db, {'id': 'lp', 'gender': 'female'});
      await syncNow(a);
      await syncNow(b);
      expect((await read(b.db, 'lp'))?['gender'], 'female');
      // Changed on B, so A takes a new version down too.
      await save(b.db, {'id': 'lp', 'gender': 'male'});
      await syncNow(b);
      await syncNow(a);
      expect((await read(a.db, 'lp'))?['gender'], 'male');
      for (final db in [a.db, b.db]) {
        for (final v in await db.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'lp',
        )) {
          expect(
            localSave(v.toJson()['meta'] as Map<String, dynamic>?),
            isEmpty,
          );
        }
      }
    });

    test('not taken from an account that is no relaying server', () async {
      // The administrator's token names no person and no server.
      final at = DateTime.now().toUtc().millisecondsSinceEpoch;
      final forged = withLocalSave(
        {
          'resourceType': 'Patient',
          'id': 'lf',
          'meta': {
            'lastUpdated': DateTime.fromMillisecondsSinceEpoch(at, isUtc: true)
                .toIso8601String(),
          },
          'gender': 'female',
        },
        '2001-01-01T00:00:00.000Z',
        savedBy: _amina.id,
      );
      final r = await toMainServer.post(
        Uri.parse('$mainServerBase/\$sync-up'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(
          upRequest([
            (
              key: 'Patient/lf',
              version: UpVersion(
                json: forged,
                changed: {'gender': at},
                createdAt: at,
              ),
            ),
          ]),
        ),
      );
      expect(r.statusCode, 200, reason: r.body);
      final stored = localSave(
        (await read(mainServerDb, 'lf'))!['meta'] as Map<String, dynamic>,
      );
      expect(stored['saved-at'], isNot('2001-01-01T00:00:00.000Z'));
      expect(stored['saved-by'], isNull);
    });

    test('not taken from any other client', () async {
      final ext = {
        'resourceType': 'Patient',
        'id': 'lc',
        'meta': {
          'extension': [
            {
              'url': '${localSaveExtensionBase}saved-at',
              'valueInstant': '2000-01-01T00:00:00Z',
            },
          ],
        },
      };
      final r = await toMainServer.put(
        Uri.parse('$mainServerBase/Patient/lc'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(ext),
      );
      expect(r.statusCode, anyOf(200, 201), reason: r.body);
      final stored = await read(mainServerDb, 'lc');
      expect(localSave(stored!['meta'] as Map<String, dynamic>?), isEmpty);
    });
  });

  group('every version a phone sends is kept (Grey 2026-12-19)', () {
    bool copy(Map<String, dynamic> json) => isSentCopy(json);

    test(
        'one the main server merged with a newer value goes into the history '
        'as sent, before the merged record', () async {
      await save(mainServerDb, {'id': 'm', 'gender': 'male'}, by: null);
      final a = await newPhone();
      await enrol(a);
      await syncNow(a);
      await save(
        mainServerDb,
        {'id': 'm', 'gender': 'male', 'birthDate': '1990-01-01'},
        by: null,
      );
      await save(a.db, {
        'id': 'm',
        'gender': 'male',
        'telecom': [
          {'system': 'phone', 'value': '0772 000 111'},
        ],
      });
      final job = await syncNow(a);
      expect(job.report.failures, isEmpty);
      final history = await historyAbove('m');
      final sent = history.where(
        (v) => v['telecom'] != null && v['birthDate'] == null,
      );
      expect(sent, hasLength(1));
      expect(copy(sent.single), isTrue);
      expect(localSaveOf(sent.single)?.savedBy, _amina.id);
      expect(copy(history.last), isFalse);
      expect(history.last['telecom'], isNotNull);
      expect(history.last['birthDate'], '1990-01-01');
      // Nothing was lost: no review.
      expect(await mainServerDb.syncClashes(), isEmpty);
      // The phone holds the merged record, with no mark.
      final onPhone = (await read(a.db, 'm'))!;
      expect(onPhone['birthDate'], '1990-01-01');
      expect(hasLocalSave(onPhone), isFalse);
    });

    test(
        "a second person's version is compared with the first's as sent, so "
        'a newer value it never had stays', () async {
      await save(mainServerDb, {'id': 'n', 'gender': 'male'}, by: null);
      final a = await newPhone([_amina, _okot]);
      await enrol(a);
      await syncNow(a);
      // Saved on the main server after the phone took the record, before
      // either save on the phone.
      await save(
        mainServerDb,
        {'id': 'n', 'gender': 'male', 'birthDate': '1990-01-01'},
        by: null,
      );
      final telecom = [
        {'system': 'phone', 'value': '0772 000 111'},
      ];
      await save(a.db, {'id': 'n', 'gender': 'male', 'telecom': telecom});
      await save(
        a.db,
        {
          'id': 'n',
          'gender': 'male',
          'telecom': telecom,
          'address': [
            {'city': 'Gulu'},
          ],
        },
        by: _okot,
      );
      final job = await syncNow(a);
      expect(job.report.failures, isEmpty);
      expect(job.report.waiting, isEmpty);
      final above = (await read(mainServerDb, 'n'))!;
      expect(above['birthDate'], '1990-01-01');
      expect(above['telecom'], telecom);
      expect(above['address'], [
        {'city': 'Gulu'},
      ]);
      expect(await mainServerDb.syncClashes(), isEmpty);
      expect((await read(a.db, 'n'))!['birthDate'], '1990-01-01');
    });

    test(
        'several records merged in one upload: each next version builds on '
        'its own record as sent', () async {
      // One history Bundle carries every record's writes; each record's
      // sentAs must name its own version as sent.
      final a = await newPhone([_amina, _okot]);
      await enrol(a);
      for (final id in ['x', 'y', 'z']) {
        await save(mainServerDb, {'id': id, 'gender': 'male'}, by: null);
      }
      await syncNow(a);
      for (final id in ['x', 'y', 'z']) {
        await save(
          mainServerDb,
          {'id': id, 'gender': 'male', 'birthDate': '1990-01-01'},
          by: null,
        );
      }
      final telecom = [
        {'system': 'phone', 'value': '0772 000 111'},
      ];
      for (final id in ['x', 'y', 'z']) {
        await save(a.db, {'id': id, 'gender': 'male', 'telecom': telecom});
      }
      for (final id in ['x', 'y', 'z']) {
        await save(
          a.db,
          {
            'id': id,
            'gender': 'male',
            // The second person takes the number off again.
            'address': [
              {'city': id},
            ],
          },
          by: _okot,
        );
      }
      final job = await syncNow(a);
      expect(job.report.failures, isEmpty);
      for (final id in ['x', 'y', 'z']) {
        final above = (await read(mainServerDb, id))!;
        expect(above['birthDate'], '1990-01-01', reason: id);
        expect(above['telecom'], isNull, reason: id);
        expect(
          above['address'],
          [
            {'city': id},
          ],
          reason: id,
        );
        expect(
          (await historyAbove(id)).where(isSentCopy),
          hasLength(2),
          reason: id,
        );
      }
      expect(await mainServerDb.syncClashes(), isEmpty);
    });

    test(
        "a second person's undo of the first's change goes up: compared with "
        'the first as sent, not with what the phone last took', () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a);
      await save(a.db, {'id': 'u', 'gender': 'male'});
      await syncNow(a);
      await save(a.db, {
        'id': 'u',
        'gender': 'male',
        'telecom': [
          {'system': 'phone', 'value': '0772 000 111'},
        ],
      });
      await save(a.db, {'id': 'u', 'gender': 'male'}, by: _okot);
      final job = await syncNow(a);
      expect(job.report.failures, isEmpty);
      expect(job.report.waiting, isEmpty);
      expect((await read(mainServerDb, 'u'))!['telecom'], isNull);
      expect((await read(a.db, 'u'))!['telecom'], isNull);
    });
  });

  test('each version goes up as the person who saved it on the phone',
      () async {
    final a = await newPhone([_amina, _okot]);
    await enrol(a);
    await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
    await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'}, by: _okot);
    await save(a.db, {'id': 'p1', 'birthDate': '1992-01-01'});
    await save(a.db, {'id': 'p2', 'gender': 'male'}, by: _okot);
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(job.report.waiting, isEmpty);
    expect(await saversAbove('p1'), {
      '1': _amina.id,
      '2': _okot.id,
      '3': _amina.id,
    });
    expect(await saversAbove('p2'), {'1': _okot.id});
    expect((await read(mainServerDb, 'p1'))!['birthDate'], '1992-01-01');
  });

  test(
      'a person not approved yet: their saves wait on the phone, and the '
      "others' go up", () async {
    final a = await newPhone([_amina, _akello]);
    await enrol(a, approved: [_amina]);
    await save(a.db, {'id': 'p1', 'gender': 'female'});
    await save(a.db, {'id': 'p2', 'gender': 'male'}, by: _akello);
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(await read(mainServerDb, 'p1'), isNotNull);
    expect(await read(mainServerDb, 'p2'), isNull);
    expect(job.report.waiting, [
      allOf(contains('Patient/p2'), contains('Akello Grace')),
    ]);
    // Held back, not "changed during the sync": not taken down either.
    expect(job.report.retryLater, isEmpty);
    // The phone's copy stays as it was.
    expect((await read(a.db, 'p2'))!['gender'], 'male');

    // A later save moves the cursors past it; it is kept by name.
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await save(a.db, {'id': 'p3'});
    final between = await syncNow(a);
    expect(between.report.waiting, [contains('Patient/p2')]);
    expect(await read(mainServerDb, 'p3'), isNotNull);

    // Approved later: it goes up at the next sync, though nothing was
    // saved since.
    await approve(a, _akello);
    final next = await syncNow(a);
    expect(next.report.waiting, isEmpty);
    expect((await read(mainServerDb, 'p2'))!['gender'], 'male');
    expect(await saversAbove('p2'), {'1': _akello.id});
  });

  test(
      'a record edited by an approved person after one who waits stays '
      'whole on the phone until both can go up', () async {
    final a = await newPhone([_amina, _akello]);
    await enrol(a, approved: [_amina]);
    await save(a.db, {'id': 'p1', 'gender': 'female'}, by: _akello);
    await save(a.db, {'id': 'p1', 'gender': 'other'});
    final job = await syncNow(a);
    expect(await read(mainServerDb, 'p1'), isNull);
    expect(job.report.waiting, hasLength(1));
    expect((await read(a.db, 'p1'))!['gender'], 'other');
    await approve(a, _akello);
    await syncNow(a);
    expect(await saversAbove('p1'), {'1': _akello.id, '2': _amina.id});
    expect((await read(mainServerDb, 'p1'))!['gender'], 'other');
  });

  test(
      'a record whose first saver may not write: what a later saver did '
      'waits behind it', () async {
    final a = await newPhone([_amina, _okot]);
    await enrol(a, approved: [_amina]);
    await approve(a, _okot, role: 'readonly');
    await save(a.db, {'id': 'p1', 'gender': 'female'}, by: _okot);
    await save(a.db, {'id': 'p1', 'gender': 'other'});
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    expect(job.report.waiting, [contains('Patient/p1')]);
    expect(await read(mainServerDb, 'p1'), isNull);
    expect((await read(a.db, 'p1'))!['gender'], 'other');
  });

  test('records saved by one person go up together, each as theirs', () async {
    final a = await newPhone();
    await enrol(a);
    for (final id in ['p1', 'p2', 'p3']) {
      await save(a.db, {'id': id});
    }
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    for (final id in ['p1', 'p2', 'p3']) {
      expect(await saversAbove(id), {'1': _amina.id}, reason: id);
    }
  });

  test(
      'a record already on the main server, edited by a person who waits: '
      'not taken down over, and not counted as changed during the sync',
      () async {
    final a = await newPhone([_amina, _akello]);
    await enrol(a, approved: [_amina]);
    await save(a.db, {'id': 'p1', 'gender': 'female'});
    await syncNow(a);
    await save(a.db, {'id': 'p1', 'gender': 'other'}, by: _akello);
    final job = await syncNow(a);
    expect(job.report.waiting, [contains('Patient/p1')]);
    expect(job.report.retryLater, isEmpty);
    expect((await read(a.db, 'p1'))!['gender'], 'other');
    expect((await read(mainServerDb, 'p1'))!['gender'], 'female');
  });

  test(
      'a record deleted above before the phone held it, then made on the '
      'phone by a person who waits: it goes up once they are approved',
      () async {
    final a = await newPhone([_amina, _akello]);
    await enrol(a, approved: [_amina]);
    await save(mainServerDb, {'id': 'p5'});
    await mainServerDb.deleteResource(fhir.R4ResourceType.Patient, 'p5');
    await syncNow(a);
    await save(a.db, {'id': 'p5', 'gender': 'male'}, by: _akello);
    await save(a.db, {'id': 'p3'});
    expect((await syncNow(a)).report.waiting, [contains('Patient/p5')]);
    await approve(a, _akello);
    final job = await syncNow(a);
    expect(job.report.waiting, isEmpty);
    expect(await a.db.syncWaiting(mainServerBase), isEmpty);
    expect((await read(mainServerDb, 'p5'))!['gender'], 'male');
  });

  test(
      'a record held back, then out of reach once approved: it stays on '
      'the list and goes up when the main server answers', () async {
    final flaky = <_Flaky>[];
    final a = await newPhone(
      [_amina, _akello],
      (c) => (flaky..add(_Flaky(c))).last,
    );
    await enrol(a, approved: [_amina]);
    await save(a.db, {'id': 'p2', 'gender': 'male'}, by: _akello);
    await syncNow(a);
    // A later save moves the cursors past it.
    await save(a.db, {'id': 'p3'});
    expect((await syncNow(a)).report.waiting, [contains('Patient/p2')]);
    await approve(a, _akello);

    final out = await startSync(a);
    flaky.last.failNext = true;
    await out!.done;
    expect(out.report.failures, isNotEmpty);
    expect(await a.db.syncWaiting(mainServerBase), contains('Patient/p2'));

    final back = await syncNow(a);
    expect(back.report.failures, isEmpty);
    expect(back.report.waiting, isEmpty);
    expect((await read(mainServerDb, 'p2'))!['gender'], 'male');
    expect(await saversAbove('p2'), {'1': _akello.id});
  });

  test(
      'a sync stopped right after writing a record taken down: the next '
      'sends what was saved here since and takes down what changed above',
      () async {
    var stopAfterWrite = false;
    final a = await newPhone([_amina], null, (inner) {
      return (request) async {
        final body = await request.readAsString();
        final reply = await inner(request.change(body: body));
        if (stopAfterWrite &&
            request.method == 'POST' &&
            body.contains('"type":"history"')) {
          // The write committed; the sync never hears so (a 400 is not
          // tried again, as a stop would not be).
          stopAfterWrite = false;
          return Response.badRequest(body: 'stopped');
        }
        return reply;
      };
    });
    await enrol(a);
    await save(mainServerDb, {'id': 'p1', 'gender': 'male'});
    await syncNow(a);
    await save(mainServerDb, {'id': 'p1', 'gender': 'female'});
    stopAfterWrite = true;
    final stopped = await syncNow(a);
    expect(stopAfterWrite, isFalse, reason: 'the write was never seen');
    expect(stopped.report.failures, isNotEmpty);
    expect((await read(a.db, 'p1'))!['gender'], 'female');

    await save(
      a.db,
      {'id': 'p1', 'gender': 'female', 'birthDate': '1990-01-01'},
    );
    await save(
      mainServerDb,
      {'id': 'p1', 'gender': 'female', 'active': true},
    );
    for (var i = 0; i < 2; i++) {
      final job = await syncNow(a);
      expect(job.report.waiting, isEmpty, reason: 'run ${i + 1}');
    }
    final above = (await read(mainServerDb, 'p1'))!;
    final here = (await read(a.db, 'p1'))!;
    for (final r in [above, here]) {
      expect(r['birthDate'], '1990-01-01');
      expect(r['active'], isTrue);
    }
  });

  test(
      'a record pointing at one that waits goes up on its own: the main '
      'server holds the reference before the record it names', () async {
    final a = await newPhone([_amina, _akello]);
    await enrol(a, approved: [_amina]);
    await save(a.db, {'id': 'p9'}, by: _akello);
    await runZoned(
      () => a.db.saveResource(
        fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': 'o9',
          'status': 'final',
          'code': {'text': 'weight'},
          'subject': {'reference': 'Patient/p9'},
        }),
      ),
      zoneValues: {savedByZoneKey: _amina.id},
    );
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    expect(job.report.waiting, [contains('Patient/p9')]);
    expect(
      await mainServerDb.getResource(fhir.R4ResourceType.Observation, 'o9'),
      isNotNull,
    );
    expect(await read(mainServerDb, 'p9'), isNull);
  });

  test('a save whose saver is not recorded waits, and says why', () async {
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {'id': 'p1'}, by: null);
    final job = await syncNow(a);
    expect(await read(mainServerDb, 'p1'), isNull);
    expect(job.report.waiting, [contains('who saved')]);
  });

  test('a person whose role may not write: their saves wait, and say so',
      () async {
    final a = await newPhone();
    await register(a);
    await expectLater(startSync(a), throwsA(isA<PersonSignInFailure>()));
    await approve(a, _amina, role: 'readonly');
    await save(a.db, {'id': 'p1'});
    final job = await syncNow(a);
    expect(job.report.failures, isEmpty);
    expect(job.report.waiting, [contains('Patient/p1')]);
    expect(await read(mainServerDb, 'p1'), isNull);
  });

  group('changes the main server refused', () {
    // Kept on the phone with the main server's answer until they go
    // through, as DHIS2 keeps a refused upload's conflicts
    // (dhis2-android-sdk workflow.md "Tracker conflicts") and CommCare a
    // refused form in quarantine: the phone's sync screen lists them, and
    // never says synced while one is held (Grey 2026-12-18).
    test('a refused change is kept with its answer until it goes through',
        () async {
      final a = await newPhone();
      await register(a);
      await expectLater(startSync(a), throwsA(isA<PersonSignInFailure>()));
      await approve(a, _amina, role: 'readonly');
      final before = DateTime.now().subtract(const Duration(seconds: 1));
      await save(a.db, {'id': 'p1'});
      await syncNow(a);
      var refused = await a.sync.refusedChanges(mainServer: mainServerBase);
      expect(refused, hasLength(1));
      final r = refused.single;
      expect(r.key, 'Patient/p1');
      expect(r.versionId, '1');
      expect(r.savedBy, _amina.id);
      expect(r.status, 403);
      // The main server's own answer, as it sent it: its OperationOutcome,
      // not this phone's account of the call (Scarab security 2026-12-19:
      // it read "POST history of 1 answered 403: {...}").
      final answer = jsonDecode(r.answer) as Map<String, dynamic>;
      expect(answer['resourceType'], 'OperationOutcome');
      expect(r.code, 'forbidden');
      expect(r.diagnostics, isNotEmpty);
      expect(r.answer, isNot(contains('answered')));
      expect(r.since.isAfter(before), isTrue);
      final since = r.since;

      // Tried again at the next sync: still refused, first refusal kept.
      await syncNow(a);
      refused = await a.sync.refusedChanges(mainServer: mainServerBase);
      expect(refused.single.since, since);
      expect(refused.single.last.isAfter(since), isTrue);
      // Not on the main server, so still among the changes waiting to send.
      expect(
        [
          for (final w
              in await a.sync.waitingToSend(mainServer: mainServerBase))
            w.key,
        ],
        ['Patient/p1'],
      );
      // Read on the phone alone.
      expect(
        await a.sync.refusedChanges(mainServer: 'https://nowhere.invalid'),
        isEmpty,
      );

      // Her role now lets her write: it goes through, and the list empties.
      final account = (await mainServerDb.getUserByPersonId(_amina.id))!;
      await mainServerDb.updateUserRole(account.id, 'clinician');
      await mainServerDb.bumpTokenGeneration(account.id);
      await syncNow(a);
      expect(await read(mainServerDb, 'p1'), isNotNull);
      expect(await a.sync.refusedChanges(mainServer: mainServerBase), isEmpty);
    });

    test('a main server out of reach refused nothing', () async {
      final flaky = <_Flaky>[];
      final a = await newPhone(
        [_amina],
        (c) => (flaky..add(_Flaky(c))).last,
      );
      await enrol(a);
      await save(a.db, {'id': 'p1'});
      final job = await startSync(a);
      flaky.last.failNext = true;
      await job!.done;
      expect(job.report.failures, isNotEmpty);
      expect(await a.sync.refusedChanges(mainServer: mainServerBase), isEmpty);
    });

    // Answers about the main server or the call, not the change: a busy
    // main server (429, after the waits run out), a timeout (408), a call
    // it could not read (400 for the whole call).
    for (final (status, body) in [
      (429, 'busy'),
      (408, 'timeout'),
      (400, 'Body must be a Parameters.'),
    ]) {
      test('a whole-call $status refused no change', () async {
        final a = await newPhone(
          [_amina],
          (c) => _AnswersUp(c, status, body),
        );
        await enrol(a);
        await save(a.db, {'id': 'p1'});
        final job = await startSync(a);
        await job!.done;
        expect(job.report.failures, isNotEmpty);
        expect(
          await a.sync.refusedChanges(mainServer: mainServerBase),
          isEmpty,
        );
      });
    }

    test('a person not yet approved: their changes wait, not refused',
        () async {
      final a = await newPhone([_amina, _akello]);
      await enrol(a, approved: [_amina]);
      await save(a.db, {'id': 'p2'}, by: _akello);
      await syncNow(a);
      expect(await a.sync.refusedChanges(mainServer: mainServerBase), isEmpty);
    });
  });

  test(
      'with nobody on the phone approved, the sync stops at the sign-in '
      'and says who waits', () async {
    final a = await newPhone([_amina, _okot]);
    await register(a);
    await expectLater(
      startSync(a),
      throwsA(
        isA<PersonSignInFailure>()
            .having(
              (e) => e.message,
              'message',
              allOf(contains('Amina Okello'), contains('Okot Ojok')),
            )
            // Why, for a phone to act on without reading the words: each
            // person's, and the whole sync's when they all agree.
            .having((e) => e.reason, 'reason', PersonSignInReason.waiting)
            .having(
          (e) => {
            for (final MapEntry(:key, :value) in e.people.entries)
              key: (value.reason, value.status),
          },
          'people',
          {
            _amina.id: (PersonSignInReason.waiting, 400),
            _okot.id: (PersonSignInReason.waiting, 400),
          },
        ),
      ),
    );
    expect(a.sync.jobs.current, isNull);
  });

  test(
      'records come down as the first person who may read them all; one who '
      'may write only observations sends theirs up', () async {
    final a = await newPhone([_okot, _amina]);
    await enrol(a);
    // Okot may read and write observations alone.
    final okot = (await mainServerDb.getUserByPersonId(_okot.id))!;
    await mainServerDb.updateUserScopes(
      okot.id,
      jsonEncode(['user/Observation.cruds']),
    );
    await save(mainServerDb, {'id': 'p2', 'gender': 'male'});
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await runZoned(
      () => a.db.saveResource(
        fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': 'o1',
          'status': 'final',
          'code': {'text': 'weight'},
        }),
      ),
      zoneValues: {savedByZoneKey: _okot.id},
    );
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect((await read(a.db, 'p2'))!['gender'], 'male');
    // `$sync-up` checks each record against what its sender may write
    // (Grey 2026-12-26); it used to ask for a scope on every type, and
    // Okot's observation waited.
    expect(job.report.waiting, isEmpty);
    expect(
      await mainServerDb.getResource(fhir.R4ResourceType.Observation, 'o1'),
      isNotNull,
    );
    expect(
      (await mainServerDb.versionSavers(['Observation/o1']))['Observation/o1'],
      {'1': _okot.id},
    );
  });

  test('with nobody who may read every record, each takes down what they may',
      () async {
    final a = await newPhone([_okot]);
    await enrol(a);
    final okot = (await mainServerDb.getUserByPersonId(_okot.id))!;
    await mainServerDb.updateUserScopes(
      okot.id,
      jsonEncode(['user/Observation.cruds']),
    );
    await save(mainServerDb, {'id': 'p2'});
    await runZoned(
      () => mainServerDb.saveResource(
        fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': 'o9',
          'status': 'final',
          'code': {'text': 'weight'},
        }),
      ),
    );
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(
      await a.db.getResource(fhir.R4ResourceType.Observation, 'o9'),
      isNotNull,
    );
    expect(await read(a.db, 'p2'), isNull);
  });

  test(
      "a person who may not sync yet is reported with why, while another's "
      'sync goes on', () async {
    final a = await newPhone([_amina, _okot]);
    await enrol(a, approved: [_amina]);
    final job = await syncNow(a);
    expect(job.error, isNull);
    final okot = job.report.people[_okot.id]!;
    expect(okot.signedIn, isFalse);
    expect(okot.reason, PersonSignInReason.waiting);
    expect(job.report.people[_amina.id]!.reason, isNull);
  });

  test(
      'people refused for different reasons: the whole sync says other, '
      'each keeps their own', () async {
    final a = await newPhone([_amina, _okot]);
    await register(a);
    await expectLater(startSync(a), throwsA(isA<PersonSignInFailure>()));
    final identity = await DeviceIdentity.load(a.db);
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/phone-people/refuse'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'person_id': _okot.id, 'client_id': identity.clientId}),
    );
    expect(r.statusCode, 200, reason: r.body);
    await expectLater(
      startSync(a),
      throwsA(
        isA<PersonSignInFailure>()
            .having((e) => e.reason, 'reason', PersonSignInReason.other)
            .having(
          (e) => {
            for (final MapEntry(:key, :value) in e.people.entries)
              key: value.reason,
          },
          'people',
          {
            _amina.id: PersonSignInReason.waiting,
            _okot.id: PersonSignInReason.refused,
          },
        ),
      ),
    );
  });

  test(
      'a phone removed between syncs: the person is reported as on an '
      'unknown phone', () async {
    final a = await newPhone([_amina]);
    await enrol(a);
    await syncNow(a);
    final identity = await DeviceIdentity.load(a.db);
    await toMainServer.delete(
      Uri.parse(
        '$mainServerBase/admin/clients/'
        '${Uri.encodeComponent(identity.clientId)}',
      ),
      headers: {'Authorization': 'Bearer $mainServerAdmin'},
    );
    await save(a.db, {'id': 'p1'});
    final job = await syncNow(a);
    expect(
      job.report.people[_amina.id]!.reason,
      PersonSignInReason.unknownPhone,
    );
  });

  test('two phones changing different fields of one record keep both',
      () async {
    final a = await newPhone();
    final b = await newPhone([_okot]);
    await enrol(a);
    await enrol(b);
    await save(a.db, {'id': 'p1', 'gender': 'female'});
    await syncNow(a);
    await syncNow(b);
    // Offline from each other: a nurse changes the phone number on A, a
    // clerk the address on B.
    await save(a.db, {
      'id': 'p1',
      'gender': 'female',
      'telecom': [
        {'system': 'phone', 'value': '0772 000 111'},
      ],
    });
    await save(
      b.db,
      {
        'id': 'p1',
        'gender': 'female',
        'address': [
          {'city': 'Gulu'},
        ],
      },
      by: _okot,
    );
    await syncNow(a);
    await syncNow(b);
    await syncNow(a);
    for (final db in [mainServerDb, a.db, b.db]) {
      final p = (await read(db, 'p1'))!;
      expect(p['telecom'], [
        {'system': 'phone', 'value': '0772 000 111'},
      ]);
      expect(p['address'], [
        {'city': 'Gulu'},
      ]);
    }
  });

  // Both orders: the phone whose save is later syncing last, and first.
  for (final laterLast in [true, false]) {
    test(
        'the same field changed on two phones, the later save syncing '
        '${laterLast ? 'last' : 'first'}: the later save is kept', () async {
      final a = await newPhone();
      final b = await newPhone([_okot]);
      await enrol(a);
      await enrol(b);
      await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
      await syncNow(a);
      await syncNow(b);
      await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'});
      await save(b.db, {'id': 'p1', 'birthDate': '1992-02-02'}, by: _okot);
      if (laterLast) {
        await syncNow(a);
        final job = await syncNow(b);
        expect(job.report.conflicts, isNotEmpty);
      } else {
        await syncNow(b);
        final job = await syncNow(a);
        expect(job.report.conflicts, isNotEmpty);
      }
      await syncNow(a);
      await syncNow(b);
      for (final db in [mainServerDb, a.db, b.db]) {
        expect((await read(db, 'p1'))!['birthDate'], '1992-02-02');
      }
    });
  }

  // HIPAA integrity (fhir-fli/hipaa-program risk R18): a value that loses a
  // clash is replaced, never erased. 45 CFR 164.312(c)(1) asks that ePHI not be
  // "improperly altered or destroyed"; the main server's history is where a
  // reviewer finds what each phone wrote. Both orders: the losing phone syncing
  // first, and the winning phone syncing first.
  for (final losingFirst in [true, false]) {
    test(
        'the same field changed on two phones, the '
        '${losingFirst ? 'losing' : 'winning'} phone syncing first: the '
        "losing value is in the main server's history of the record", () async {
      final a = await newPhone();
      final b = await newPhone([_okot]);
      await enrol(a);
      await enrol(b);
      await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
      await syncNow(a);
      await syncNow(b);
      await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'});
      await save(b.db, {'id': 'p1', 'birthDate': '1992-02-02'}, by: _okot);
      if (losingFirst) {
        await syncNow(a);
        await syncNow(b);
      } else {
        await syncNow(b);
        await syncNow(a);
      }
      expect((await read(mainServerDb, 'p1'))!['birthDate'], '1992-02-02');
      final onA = await a.db.getResourceHistory(
        fhir.R4ResourceType.Patient,
        'p1',
      );
      expect(
        [for (final v in onA) v.toJson()['birthDate']],
        contains('1991-01-01'),
        reason: 'phone A keeps its own value in its history',
      );
      final history = await mainServerDb.getResourceHistory(
        fhir.R4ResourceType.Patient,
        'p1',
      );
      expect(
        [for (final v in history) v.toJson()['birthDate']],
        contains('1991-01-01'),
        reason:
            "phone A's value lost the clash; the main server must still hold "
            'it',
      );
    });
  }

  Future<List<Object?>> birthDates(FhirAntDb db) async => [
        for (final v in await db.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'p1',
        ))
          v.toJson()['birthDate'],
      ].reversed.toList();

  test(
      'two edits on a phone between syncs: the main server holds both, in '
      'order (versions go up)', () async {
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
    await syncNow(a);
    await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'});
    await save(a.db, {'id': 'p1', 'birthDate': '1993-03-03'});
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(await birthDates(mainServerDb), [
      '1990-01-01',
      '1991-01-01',
      '1993-03-03',
    ]);
  });

  test(
      'a record only on the phone, saved twice before its first sync: the '
      'main server holds both versions', () async {
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
    await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'});
    final job = await syncNow(a);
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
    expect(await birthDates(mainServerDb), ['1990-01-01', '1991-01-01']);
  });

  test(
      "the main server's own edits between syncs: the phone gets the current "
      'record only (current records come down)', () async {
    final a = await newPhone();
    await enrol(a);
    await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
    await syncNow(a);
    await save(mainServerDb, {'id': 'p1', 'birthDate': '1994-04-04'});
    await save(mainServerDb, {'id': 'p1', 'birthDate': '1995-05-05'});
    await syncNow(a);
    expect((await read(a.db, 'p1'))!['birthDate'], '1995-05-05');
    expect(await birthDates(a.db), isNot(contains('1994-04-04')));
  });

  test(
      'an order changed on two phones, drug on one and dose on the other: '
      'every store keeps the later whole order', () async {
    final a = await newPhone();
    final b = await newPhone([_okot]);
    await enrol(a);
    await enrol(b);
    Future<void> saveOrder(
      FhirAntDb db,
      PhonePerson by,
      Map<String, dynamic> fields,
    ) async {
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await runZoned(
        () => db.saveResource(
          fhir.MedicationRequest.fromJson({
            'resourceType': 'MedicationRequest',
            'id': 'm1',
            'status': 'active',
            'intent': 'order',
            'subject': {'reference': 'Patient/p1'},
            ...fields,
          }),
        ),
        zoneValues: {savedByZoneKey: by.id},
      );
    }

    const amoxicillin = {'text': 'amoxicillin 500 mg capsule'};
    const once = [
      {'text': '1 capsule three times a day'},
    ];
    await saveOrder(a.db, _amina, {
      'medicationCodeableConcept': amoxicillin,
      'dosageInstruction': once,
    });
    await syncNow(a);
    await syncNow(b);
    await saveOrder(a.db, _amina, {
      'medicationCodeableConcept': {'text': 'azithromycin 250 mg tablet'},
      'dosageInstruction': once,
    });
    await saveOrder(b.db, _okot, {
      'medicationCodeableConcept': amoxicillin,
      'dosageInstruction': [
        {'text': '2 capsules three times a day'},
      ],
    });
    await syncNow(a);
    await syncNow(b);
    await syncNow(a);
    for (final db in [mainServerDb, a.db, b.db]) {
      final m =
          (await db.getResource(fhir.R4ResourceType.MedicationRequest, 'm1'))!
              .toJson();
      expect(m['medicationCodeableConcept'], amoxicillin);
      expect(m['dosageInstruction'], [
        {'text': '2 capsules three times a day'},
      ]);
    }
  });

  test('a phone the main server has not registered cannot sync', () async {
    final a = await newPhone();
    await expectLater(
      startSync(a),
      throwsA(
        isA<PersonSignInFailure>().having(
          (e) => e.reason,
          'reason',
          PersonSignInReason.unknownPhone,
        ),
      ),
    );
    expect(await mainServerDb.personPhones(), isEmpty);
  });

  test(
      "the phone's own sign-in, for its access log, may not send records up "
      'or take them down', () async {
    final a = await newPhone();
    await enrol(a);
    await save(mainServerDb, {'id': 'p1', 'gender': 'female'});
    final token = await deviceSignIn(
      toMainServer,
      Uri.parse('$mainServerBase/'),
      await DeviceIdentity.load(a.db),
      scopes: const [auditForwardScope],
    );
    for (final op in [r'$sync-up', r'$sync-down']) {
      final r = await toMainServer.post(
        Uri.parse('$mainServerBase/$op'),
        headers: {
          'Authorization': 'Bearer $token',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'key', 'valueString': 'Patient/p1'},
          ],
        }),
      );
      // Refused outright: `$sync-up` and `$sync-down` ask for a read of
      // some type, and the phone's own sign-in may only create AuditEvents.
      expect(r.statusCode, 403, reason: '$op: ${r.body}');
      expect(r.body, isNot(contains('female')), reason: op);
    }
    expect((await read(mainServerDb, 'p1'))!['gender'], 'female');
  });

  test('a phone removed at the main server syncs as nobody', () async {
    final a = await newPhone();
    await enrol(a);
    final identity = await DeviceIdentity.load(a.db);
    final r = await toMainServer.delete(
      Uri.parse(
        '$mainServerBase/admin/clients/'
        '${Uri.encodeComponent(identity.clientId)}',
      ),
      headers: {'Authorization': 'Bearer $mainServerAdmin'},
    );
    expect(r.statusCode, anyOf(200, 204));
    await save(a.db, {'id': 'p1'});
    await expectLater(startSync(a), throwsA(isA<PersonSignInFailure>()));
    expect(await read(mainServerDb, 'p1'), isNull);
  });

  test('only an https main server', () async {
    final a = await newPhone();
    await expectLater(
      a.sync.startAsPeople(
        mainServer: 'http://127.0.0.1:${mainServer.port}',
        people: a.people,
      ),
      throwsArgumentError,
    );
  });

  test('a sync names at least one person', () async {
    final a = await newPhone();
    await expectLater(
      a.sync.startAsPeople(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        people: const [],
      ),
      throwsArgumentError,
    );
  });
  group('sign-ins kept between syncs', () {
    // The main server takes 10 sign-ins a minute from one address
    // (FhirAntServer.authMaxRequests); a phone signing each person in at
    // every sync was refused at its 5th or 6th sync in a minute with two
    // people (Scarab sync runner, 2026-12-17). A token lasts five minutes
    // (person_grant.dart); it is kept in memory and used again, as Simple
    // keeps its access token (simple-android LoggedInUserHttpInterceptor)
    // and DHIS2 its session (dhis2-android-sdk
    // PasswordAndCookieAuthenticator).
    // Each sync makes its own HTTP client: the count is the phone's.
    var signIns = 0;
    late DateTime clock;
    Future<_Phone> countedPhone(List<PhonePerson> people) {
      clock = DateTime.now();
      return newPhone(
        people,
        (c) => _Counting(c, () => signIns++),
        null,
        () => clock,
      );
    }

    test("the main server's access log never comes down to a phone", () async {
      // Measured 2026-12-19 before the fix: an idle run's whole-server
      // history carried 104 of the main server's AuditEvents, written by
      // the run before (111 of 112 KB). Grey 2026-12-19: "We shouldn't be
      // downloading the servers logs onto other phones".
      var logEntries = 0;
      var histories = 0;
      final a = await newPhone(
        [_amina],
        (c) => _Watching(c, (request, body) {
          if (!request.url.path.endsWith('_history')) return;
          histories++;
          logEntries +=
              RegExp('"resourceType":"AuditEvent"').allMatches(body).length;
        }),
      );
      await enrol(a);
      for (var i = 0; i < 20; i++) {
        await save(mainServerDb, {'id': 's$i'});
      }
      await save(a.db, {'id': 'mine'});
      for (var run = 0; run < 3; run++) {
        final job = await syncNow(a);
        expect(job.error, isNull);
      }
      expect(histories, greaterThanOrEqualTo(3));
      expect(logEntries, 0);
      // The main server did keep its log: the runs were audited. Its log
      // is written in batches (AuditQueue.tick); drain it before reading,
      // or a fast run reads before the batch is written (CI 2026-12-25,
      // fhirant #211: 1 run of 1 found none).
      await mainServer.auditQueue.drain();
      final kept = await mainServerDb.search(
        resourceType: fhir.R4ResourceType.AuditEvent,
      );
      expect(kept, isNotEmpty);
    });

    test('six syncs in a row sign each person in once', () async {
      final a = await countedPhone([_amina, _okot]);
      await enrol(a);
      signIns = 0;
      for (var i = 0; i < 6; i++) {
        await save(a.db, {'id': 'p$i'}, by: i.isEven ? _amina : _okot);
        final job = await syncNow(a);
        expect(job.error, isNull);
        expect(job.report.failures, isEmpty);
        expect(job.report.waiting, isEmpty);
      }
      expect(signIns, 2);
      for (var i = 0; i < 6; i++) {
        expect(await read(mainServerDb, 'p$i'), isNotNull);
      }
    });

    test('a sign-in near its end is not used again', () async {
      final a = await countedPhone([_amina]);
      await enrol(a);
      signIns = 0;
      await syncNow(a);
      clock = clock.add(const Duration(minutes: 4, seconds: 31));
      await syncNow(a);
      expect(signIns, 2);
      clock = clock.add(const Duration(minutes: 4));
      await syncNow(a);
      expect(signIns, 2);
    });

    test('a person left out of a sync loses their kept sign-in', () async {
      final a = await countedPhone([_amina, _okot]);
      await enrol(a);
      signIns = 0;
      await syncNow(a);
      expect(signIns, 2);
      await syncNow(a, people: [_amina]);
      expect(signIns, 2);
      await syncNow(a);
      expect(signIns, 3);
    });

    test('forget drops one kept sign-in, or all', () async {
      final a = await countedPhone([_amina, _okot]);
      await enrol(a);
      signIns = 0;
      await syncNow(a);
      a.sync.forget(_okot.id);
      await syncNow(a);
      expect(signIns, 3);
      a.sync.forget();
      await syncNow(a);
      expect(signIns, 5);
    });

    test('a kept sign-in the main server no longer takes is dropped', () async {
      final a = await countedPhone([_amina]);
      await enrol(a);
      await syncNow(a);
      final identity = await DeviceIdentity.load(a.db);
      final r = await toMainServer.delete(
        Uri.parse(
          '$mainServerBase/admin/clients/'
          '${Uri.encodeComponent(identity.clientId)}',
        ),
        headers: {'Authorization': 'Bearer $mainServerAdmin'},
      );
      expect(r.statusCode, anyOf(200, 204));
      await save(a.db, {'id': 'p1'});
      // The kept token is refused (token_bound.dart), and signing in again
      // is too: the run stops.
      final job = await syncNow(a);
      expect(job.error, isNotNull);
      expect(await read(mainServerDb, 'p1'), isNull);
      // Nothing kept: the next sync signs in first, and is refused there.
      await expectLater(startSync(a), throwsA(isA<PersonSignInFailure>()));
    });
  });

  group('a kept sign-in that stops working', () {
    Future<void> endSessions(PhonePerson p, {String? scopes}) async {
      final account = (await mainServerDb.getUserByPersonId(p.id))!;
      if (scopes != null) {
        await mainServerDb.updateUserScopes(account.id, scopes);
      }
      // As the account handlers do on every role, scope or activation
      // change (token_bound.dart).
      await mainServerDb.bumpTokenGeneration(account.id);
    }

    test(
      "one person's refused renewal holds their saves; the others' sync "
      'goes on',
      () async {
        final a = await newPhone([_amina, _okot]);
        await enrol(a);
        await syncNow(a);
        final okot = (await mainServerDb.getUserByPersonId(_okot.id))!;
        await mainServerDb.deactivateUser(okot.id);
        await mainServerDb.bumpTokenGeneration(okot.id);
        await save(a.db, {'id': 'p1'});
        await save(a.db, {'id': 'p2'}, by: _okot);
        final job = await syncNow(a);
        expect(job.error, isNull);
        expect(job.report.failures, isEmpty);
        expect(await read(mainServerDb, 'p1'), isNotNull);
        expect(await read(mainServerDb, 'p2'), isNull);
        expect(job.report.waiting, [
          allOf(contains('Patient/p2'), contains('Okot Ojok')),
        ]);
        expect(job.report.people[_okot.id]!.signedIn, isFalse);
        expect(job.report.people[_okot.id]!.why, contains('deactivated'));
        expect(job.report.people[_amina.id]!.signedIn, isTrue);
      },
    );

    test(
        'a person whose role now reads everything takes down at once what '
        'they could not read before', () async {
      final a = await newPhone([_okot]);
      await enrol(a);
      await save(mainServerDb, {'id': 'p1'});
      await endSessions(_okot, scopes: jsonEncode(['user/Observation.cruds']));
      final first = await syncNow(a);
      expect(first.error, isNull);
      expect(await read(a.db, 'p1'), isNull);
      // Kept with what it granted then; the role back to its defaults.
      final account = (await mainServerDb.getUserByPersonId(_okot.id))!;
      await mainServerDb.updateUserScopes(account.id, null);
      await mainServerDb.bumpTokenGeneration(account.id);
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.failures, isEmpty);
      // Saved before the last sync's place: it comes down all the same.
      expect(await read(a.db, 'p1'), isNotNull);
    });

    test(
      'a reader whose role no longer reads everything: the same sync goes on '
      'with what they may read now',
      () async {
        final a = await newPhone([_amina, _okot]);
        await enrol(a);
        await syncNow(a);
        await endSessions(_amina, scopes: jsonEncode(['user/Patient.cruds']));
        await save(a.db, {'id': 'p1'}, by: _okot);
        await save(mainServerDb, {'id': 'p2'});
        // This run starts from what Amina's kept sign-in said; on the 401
        // she is signed in again, and her history is read with what her
        // new role reads. It used to fail once and go on at the next run.
        final once = await syncNow(a);
        expect(once.error, isNull);
        expect(once.report.failures, isEmpty);
        expect(await read(mainServerDb, 'p1'), isNotNull);
        expect(await read(a.db, 'p2'), isNotNull);
      },
    );

    test(
      'a person signed out during a sync is not synced as them any more',
      () async {
        var signIns = 0;
        final clock = DateTime.now();
        final a = await newPhone(
          [_amina, _okot],
          (c) => _Counting(c, () => signIns++),
          null,
          () => clock,
        );
        await enrol(a);
        await syncNow(a);
        // Her kept sign-in ended at the main server: the run would sign
        // her in again on its 401.
        await endSessions(_amina);
        await save(a.db, {'id': 'p1'});
        await save(a.db, {'id': 'p2'}, by: _okot);
        signIns = 0;
        // Signed out before the first write.
        final job = await startSync(
          a,
          shouldStop: () {
            a.sync.forget(_amina.id);
            return false;
          },
        );
        await job!.done;
        expect(signIns, 0);
        expect(await read(mainServerDb, 'p1'), isNull);
        expect(job.report.waiting, [contains('Patient/p1')]);
        expect(job.report.people[_amina.id]!.signedIn, isFalse);
        expect(job.report.people[_amina.id]!.why, contains('signed out'));
        // The phone held it back; the main server refused nothing.
        expect(
          await a.sync.refusedChanges(mainServer: mainServerBase),
          isEmpty,
        );
        // Okot's sync goes on.
        expect(await read(mainServerDb, 'p2'), isNotNull);
        // Signed in again (a later sync names her): she is signed in anew.
        final next = await syncNow(a);
        expect(next.error, isNull);
        expect(signIns, 1);
        expect(await read(mainServerDb, 'p1'), isNotNull);
      },
    );

    test('a sign-in is kept for one main server certificate only', () async {
      var signIns = 0;
      final a = await newPhone(
        [_amina],
        // Every client trusts the real main server, whatever pin the sync
        // names: the count shows whether the kept token was used.
        (_) => _Counting(
          AuditForwarder.pinnedClient(mainServerCertificate),
          () => signIns++,
        ),
      );
      await enrol(a);
      signIns = 0;
      await syncNow(a);
      expect(signIns, 1);
      final other = await a.sync.startAsPeople(
        mainServer: mainServerBase,
        certificate: List.filled(32, 'ab').join(':'),
        people: a.people,
      );
      await other!.done;
      expect(signIns, 2);
    });
  });

  test('a reply with no expires_in is not kept', () async {
    var signIns = 0;
    final a = await newPhone(
      [_amina],
      (c) => _Counting(c, () => signIns++, dropExpiresIn: true),
    );
    await enrol(a);
    signIns = 0;
    await syncNow(a);
    await syncNow(a);
    expect(signIns, 2);
  });

  test('the waiting list leaves out what a sync leaves alone', () async {
    final a = await newPhone();
    await save(a.db, {'id': 'p1'});
    await a.db.saveResource(
      fhir.SearchParameter.fromJson({
        'resourceType': 'SearchParameter',
        'id': 'sp1',
        'url': 'http://example.org/sp1',
        'name': 'sp1',
        'status': 'active',
        'description': 'x',
        'code': 'sp1',
        'base': ['Patient'],
        'type': 'token',
        'expression': 'Patient.id',
      }),
    );
    expect(
      [
        for (final c in await a.sync.waitingToSend(mainServer: mainServerBase))
          c.key,
      ],
      ['Patient/p1'],
    );
  });

  test(
    'the report says, for each person, whether they signed in and why not',
    () async {
      final a = await newPhone([_amina, _akello]);
      await enrol(a, approved: [_amina]);
      final job = await syncNow(a);
      expect(job.report.people.keys, unorderedEquals([_amina.id, _akello.id]));
      expect(job.report.people[_amina.id]!.signedIn, isTrue);
      expect(job.report.people[_amina.id]!.why, isNull);
      expect(job.report.people[_amina.id]!.name, _amina.name);
      expect(job.report.people[_akello.id]!.signedIn, isFalse);
      expect(job.report.people[_akello.id]!.why, contains('waiting'));
    },
  );

  test(
      'changes waiting to go up, each with who saved it and when, '
      'without a sync', () async {
    final a = await newPhone([_amina, _akello]);
    Future<Map<String?, int>> bySaver(String server) async {
      final out = <String?, int>{};
      for (final c in await a.sync.waitingToSend(mainServer: server)) {
        out[c.savedBy] = (out[c.savedBy] ?? 0) + 1;
      }
      return out;
    }

    final before = DateTime.now().subtract(const Duration(seconds: 1));
    await save(a.db, {'id': 'p1', 'gender': 'female'});
    await save(a.db, {'id': 'p1', 'gender': 'male'});
    await save(a.db, {'id': 'p2', 'gender': 'male'}, by: _akello);
    await save(a.db, {'id': 'p3'}, by: null);
    // Nothing sent yet, and no main server asked: it is counted here.
    final all = await a.sync.waitingToSend(
      mainServer: 'https://nowhere.invalid',
    );
    expect(
      [for (final c in all) '${c.key} ${c.versionId} ${c.savedBy}'],
      [
        'Patient/p1 1 ${_amina.id}',
        'Patient/p1 2 ${_amina.id}',
        'Patient/p2 1 ${_akello.id}',
        'Patient/p3 1 null',
      ],
    );
    for (final c in all) {
      expect(c.savedAt.isAfter(before), isTrue, reason: c.key);
      expect(c.savedAt.isBefore(DateTime.now()), isTrue, reason: c.key);
    }
    await enrol(a, approved: [_amina]);
    await syncNow(a);
    expect(await bySaver(mainServerBase), {_akello.id: 1, null: 1});
    // Saved again with nothing changed: nothing to send.
    await save(a.db, {'id': 'p1', 'gender': 'male'});
    expect(await bySaver(mainServerBase), {_akello.id: 1, null: 1});
    await approve(a, _akello);
    await syncNow(a);
    expect(await bySaver(mainServerBase), {null: 1});
  });

  test(
    'a sync the caller stops writes nothing more, and the next sends it',
    () async {
      final a = await newPhone();
      await enrol(a);
      await save(a.db, {'id': 'p1'});
      final job = await startSync(a, shouldStop: () => true);
      await job!.done;
      expect(job.error, contains('stopped'));
      expect(job.report.writtenToPeer, 0);
      expect(await read(mainServerDb, 'p1'), isNull);
      final next = await syncNow(a);
      expect(next.error, isNull);
      expect(await read(mainServerDb, 'p1'), isNotNull);
    },
  );

  test('a sync stopped part way keeps what went through', () async {
    final a = await newPhone([_amina, _okot]);
    await enrol(a);
    await save(a.db, {'id': 'p1'});
    await save(a.db, {'id': 'p2'}, by: _okot);
    var writes = 0;
    // Each person's saves go up in a call of their own: the first goes
    // through, and the sync stops before the second.
    final job = await startSync(a, shouldStop: () => writes++ > 0);
    await job!.done;
    expect(job.error, contains('stopped'));
    expect(await read(mainServerDb, 'p1'), isNotNull);
    expect(await read(mainServerDb, 'p2'), isNull);
    expect(
      [
        for (final c in await a.sync.waitingToSend(mainServer: mainServerBase))
          c.key,
      ],
      ['Patient/p2'],
    );
    final next = await syncNow(a);
    expect(next.error, isNull);
    expect(await read(mainServerDb, 'p2'), isNotNull);
    expect(await a.sync.waitingToSend(mainServer: mainServerBase), isEmpty);
  });

  // A person who may not read every record syncs what they may (Grey
  // 2026-12-26): what goes up is what they saved, checked against what they
  // may write; what comes down is what they may read. FHIR Bulk Data STU2
  // export.html (read 2026-12-26): "The FHIR server SHALL limit the data
  // returned to only those FHIR resources for which the client is
  // authorized."
  group('a person who may not read every record', () {
    /// [person]'s own Practitioner, the one carrying their person id.
    fhir.Practitioner staffOf(PhonePerson person, String id) =>
        fhir.Practitioner.fromJson({
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            {'system': personIdSystem, 'value': person.id},
          ],
          'name': [
            {'text': person.name},
          ],
        });
    fhir.PractitionerRole roleOf(String id, String practitioner) =>
        fhir.PractitionerRole.fromJson({
          'resourceType': 'PractitionerRole',
          'id': id,
          'practitioner': {'reference': 'Practitioner/$practitioner'},
          'code': [
            {'text': 'Registration clerk'},
          ],
        });
    Future<void> saveAs(FhirAntDb db, fhir.Resource r, PhonePerson? by) =>
        by == null || identical(db, mainServerDb)
            ? db.saveResource(r)
            : runZoned(
                () => db.saveResource(r),
                zoneValues: {savedByZoneKey: by.id},
              );
    fhir.Observation observation(String id) => fhir.Observation.fromJson({
          'resourceType': 'Observation',
          'id': id,
          'status': 'final',
          'code': {'text': 'Weight'},
          'subject': {'reference': 'Patient/p2'},
        });
    Future<fhir.Resource?> held(FhirAntDb db, String type, String id) =>
        db.getResource(fhir.R4ResourceType.fromString(type)!, id);

    /// Sets [person]'s role on the main server, as its administrator does.
    Future<void> setRole(PhonePerson person, String role) async {
      final user = await mainServerDb.getUserByPersonId(person.id);
      final r = await toMainServer.put(
        Uri.parse('$mainServerBase/admin/users/${user!.id}/role'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'role': role}),
      );
      expect(r.statusCode, 200, reason: r.body);
    }

    test(
        "a registration clerk's patient goes up, and only what they may read "
        'comes down', () async {
      await save(mainServerDb, {'id': 'p2'}, by: null);
      await saveAs(mainServerDb, observation('o1'), null);
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await save(a.db, {'id': 'p1'});
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.failures, isEmpty);
      expect(job.report.waiting, isEmpty);
      expect(await read(mainServerDb, 'p1'), isNotNull);
      expect(await saversAbove('p1'), {'1': _amina.id});
      expect(await read(a.db, 'p2'), isNotNull);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNull);
    });

    test("a clerk's own staff records go up, and come down when changed",
        () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await saveAs(a.db, staffOf(_amina, _aminaId), _amina);
      await saveAs(a.db, roleOf('amina-role', _aminaId), _amina);
      final up = await syncNow(a);
      expect(up.error, isNull);
      expect(up.report.failures, isEmpty);
      expect(up.report.waiting, isEmpty);
      expect(await held(mainServerDb, 'Practitioner', _aminaId), isNotNull);
      expect(
        await held(mainServerDb, 'PractitionerRole', 'amina-role'),
        isNotNull,
      );
      // The main server's administrator corrects the clerk's name.
      await saveAs(
        mainServerDb,
        fhir.Practitioner.fromJson({
          ...staffOf(_amina, _aminaId).toJson(),
          'name': [
            {'text': 'Amina N. Okello'},
          ],
        }),
        null,
      );
      final down = await syncNow(a);
      expect(down.error, isNull);
      expect(down.report.failures, isEmpty);
      expect(
        (await held(a.db, 'Practitioner', _aminaId))!.toJson()['name'],
        [
          {'text': 'Amina N. Okello'},
        ],
      );
    });

    test('a clerk who may add people takes every staff record down', () async {
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      await saveAs(mainServerDb, roleOf('okot-role', _okotId), null);
      await saveAs(mainServerDb, observation('o1'), null);
      final a = await newPhone();
      await enrol(a, role: 'registration', canAddPeople: true);
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.failures, isEmpty);
      expect(await held(a.db, 'Practitioner', _okotId), isNotNull);
      expect(await held(a.db, 'PractitionerRole', 'okot-role'), isNotNull);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
    });

    test('two clerks on one phone each take their own staff record down',
        () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      await saveAs(mainServerDb, staffOf(_akello, _akelloId), null);
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.failures, isEmpty);
      expect(await held(a.db, 'Practitioner', _aminaId), isNotNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNotNull);
      expect(await held(a.db, 'Practitioner', _akelloId), isNull);
    });

    test(
        'when a clerk becomes a clinician, records older than the last sync '
        'come down', () async {
      await saveAs(mainServerDb, observation('o1'), null);
      final a = await newPhone();
      await enrol(a, role: 'registration');
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      await setRole(_amina, 'clinician');
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.failures, isEmpty);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
    });

    test(
        'when a clinician becomes a clerk, the records they may no longer '
        'read leave the phone; patients and unsent saves stay', () async {
      await saveAs(mainServerDb, observation('o1'), null);
      await save(mainServerDb, {'id': 'p2'}, by: null);
      final a = await newPhone();
      await enrol(a);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      // Saved on the phone and not yet sent when the role changes.
      await saveAs(a.db, observation('o2'), _amina);
      // An entry of the phone's own access log, which never syncs.
      await a.db.saveResource(
        fhir.AuditEvent.fromJson({
          'resourceType': 'AuditEvent',
          'id': 'log1',
          'type': {
            'system': 'http://terminology.hl7.org/CodeSystem/audit-event-type',
            'code': 'rest',
          },
          'recorded': '2026-12-26T10:00:00Z',
          'agent': [
            {'requestor': true},
          ],
          'source': {
            'observer': {'display': 'phone'},
          },
        }),
      );
      await setRole(_amina, 'registration');
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      expect(await read(a.db, 'p2'), isNotNull);
      expect(await held(a.db, 'Observation', 'o2'), isNotNull);
      expect(
        job.report.waiting,
        contains(startsWith('Observation/o2')),
      );
      // Its own access log is the phone's, not the main server's: it stays.
      expect(await held(a.db, 'AuditEvent', 'log1'), isNotNull);
    });

    test(
        "when a clinician becomes a clerk, others' staff records leave the "
        'phone and their own stays', () async {
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      await saveAs(mainServerDb, roleOf('okot-role', _okotId), null);
      final a = await newPhone();
      await enrol(a);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNotNull);
      await setRole(_amina, 'registration');
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.failures, isEmpty);
      expect(await held(a.db, 'Practitioner', _aminaId), isNotNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNull);
      expect(await held(a.db, 'PractitionerRole', 'okot-role'), isNull);
    });

    test(
        'people taking turns on one phone each go on from their own place, '
        'and what one of them may read stays', () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a, approved: [_amina], role: 'registration');
      await approve(a, _okot);
      await saveAs(mainServerDb, observation('o1'), null);
      expect((await syncNow(a, people: [_okot])).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      // Amina, a clerk, signed in alone: Okot's observation stays.
      final asAmina = await syncNow(a, people: [_amina]);
      expect(asAmina.error, isNull);
      expect(asAmina.report.failures, isEmpty);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      // Saved while Amina syncs: not hers to take; Okot's next sync takes
      // it, though the phone's own cursor passed it.
      await saveAs(mainServerDb, observation('o3'), null);
      await save(mainServerDb, {'id': 'p3'}, by: null);
      expect((await syncNow(a, people: [_amina])).error, isNull);
      expect(await held(a.db, 'Observation', 'o3'), isNull);
      expect(await read(a.db, 'p3'), isNotNull);
      final asOkot = await syncNow(a, people: [_okot]);
      expect(asOkot.error, isNull);
      expect(asOkot.report.failures, isEmpty);
      expect(await held(a.db, 'Observation', 'o3'), isNotNull);
    });

    test(
        'a person who leaves the phone takes off it what only they could '
        'read; their unsent saves stay', () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a, approved: [_amina], role: 'registration');
      await approve(a, _okot);
      await saveAs(mainServerDb, observation('o1'), null);
      await save(mainServerDb, {'id': 'p2'}, by: null);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      await saveAs(a.db, observation('o2'), _okot);
      await a.sync.personLeftPhone(_okot.id);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      expect(await held(a.db, 'Observation', 'o2'), isNotNull);
      expect(await read(a.db, 'p2'), isNotNull);
      // Nothing of o1 is left to go up: the main server keeps it.
      final job = await syncNow(a, people: [_amina]);
      expect(job.error, isNull);
      expect(
        await held(mainServerDb, 'Observation', 'o1'),
        isNotNull,
      );
      expect(await held(a.db, 'Observation', 'o1'), isNull);
    });

    test(
        "two clerks taking turns on one phone keep each one's own staff "
        'record', () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      await save(mainServerDb, {'id': 'p8'}, by: null);
      expect((await syncNow(a, people: [_okot])).error, isNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNotNull);
      // The main server refuses Amina Okot's record; it is his, and he is
      // on this phone: it stays.
      expect((await syncNow(a, people: [_amina])).error, isNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNotNull);
      expect(await held(a.db, 'Practitioner', _aminaId), isNotNull);
      await save(mainServerDb, {'id': 'p9'}, by: null);
      expect((await syncNow(a, people: [_okot])).error, isNull);
      expect(await held(a.db, 'Practitioner', _okotId), isNotNull);
    });

    test(
        "a clerk cannot take over a deleted staff record's id, nor read its "
        'history or its roles', () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      await saveAs(mainServerDb, roleOf('okot-role', _okotId), null);
      final del = await toMainServer.delete(
        Uri.parse('$mainServerBase/Practitioner/$_okotId'),
        headers: {'Authorization': 'Bearer $mainServerAdmin'},
      );
      expect(del.statusCode, anyOf(200, 204), reason: del.body);
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      final h = {'Authorization': 'Bearer ${grant.token}'};
      final put = await toMainServer.put(
        Uri.parse('$mainServerBase/Practitioner/$_okotId'),
        headers: {...h, 'Content-Type': 'application/fhir+json'},
        body: jsonEncode(staffOf(_amina, _okotId).toJson()),
      );
      expect(put.statusCode, 403, reason: put.body);
      for (final path in [
        'Practitioner/$_okotId',
        'Practitioner/$_okotId/_history',
        'PractitionerRole/okot-role',
      ]) {
        final r = await toMainServer.get(
          Uri.parse('$mainServerBase/$path'),
          headers: h,
        );
        expect(r.statusCode, 404, reason: '$path: ${r.body}');
        expect(r.body, isNot(contains(_okot.id)), reason: path);
      }
      final all = await toMainServer.get(
        Uri.parse('$mainServerBase/_history?_count=100'),
        headers: h,
      );
      expect(all.statusCode, 200, reason: all.body);
      expect(all.body, isNot(contains(_okot.id)));
      expect(all.body, isNot(contains('okot-role')));
    });

    test('a role saved before its Practitioner was theirs is not their own',
        () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, roleOf('early-role', _aminaId), null);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(await held(a.db, 'Practitioner', _aminaId), isNotNull);
      expect(await held(a.db, 'PractitionerRole', 'early-role'), isNull);
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      final r = await toMainServer.get(
        Uri.parse('$mainServerBase/PractitionerRole/early-role'),
        headers: {'Authorization': 'Bearer ${grant.token}'},
      );
      expect(r.statusCode, 404, reason: r.body);
    });

    test(
        'a role widened while records come down: the next sync takes what '
        'they may now read, older included', () async {
      var arm = false;
      final a = await newPhone(
        [_amina],
        (c) => _BeforeEach(c, (request) async {
          if (arm && request.url.path.endsWith(r'$sync-down')) {
            arm = false;
            final account = (await mainServerDb.getUserByPersonId(_amina.id))!;
            await mainServerDb.updateUserScopes(account.id, null);
            await mainServerDb.updateUserRole(account.id, 'clinician');
            await mainServerDb.bumpTokenGeneration(account.id);
          }
        }),
      );
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, observation('o1'), null);
      await save(mainServerDb, {'id': 'p2'}, by: null);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      await save(mainServerDb, {'id': 'p3'}, by: null);
      arm = true;
      expect((await syncNow(a)).error, isNull);
      expect(arm, isFalse);
      await save(mainServerDb, {'id': 'p4'}, by: null);
      final three = await syncNow(a);
      expect(three.error, isNull);
      expect(three.report.failures, isEmpty);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
    });

    test(
        'a person deactivated at the main server no longer keeps what they '
        'could read on the phone', () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a, approved: [_amina], role: 'registration');
      await approve(a, _okot);
      await saveAs(mainServerDb, observation('o1'), null);
      await save(mainServerDb, {'id': 'p2'}, by: null);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      final okot = (await mainServerDb.getUserByPersonId(_okot.id))!;
      await mainServerDb.deactivateUser(okot.id);
      await mainServerDb.bumpTokenGeneration(okot.id);
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(job.report.people[_okot.id]!.signedIn, isFalse);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      expect(await read(a.db, 'p2'), isNotNull);
      expect(await a.db.peopleReach(mainServerBase), {
        _amina.id: isNotEmpty,
      });
    });

    test(
        'a person alone on a phone, deactivated: nothing they could read '
        'stays, though nobody can sync', () async {
      final a = await newPhone([_okot]);
      await enrol(a);
      await saveAs(mainServerDb, observation('o1'), null);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      await saveAs(a.db, observation('o2'), _okot);
      final okot = (await mainServerDb.getUserByPersonId(_okot.id))!;
      await mainServerDb.deactivateUser(okot.id);
      await mainServerDb.bumpTokenGeneration(okot.id);
      // The run starts on his kept sign-in, learns at its first call that
      // he is deactivated, and fails; what he could read is taken off at
      // its end all the same.
      final job = await syncNow(a);
      expect(job.error, isNotNull);
      expect(job.report.people[_okot.id]!.signedIn, isFalse);
      expect(await held(a.db, 'Observation', 'o1'), isNull);
      expect(await held(a.db, 'Observation', 'o2'), isNotNull);
      // The next is refused before it starts.
      await expectLater(
        startSync(a),
        throwsA(
          isA<PersonSignInFailure>().having(
            (e) => e.reason,
            'reason',
            PersonSignInReason.deactivated,
          ),
        ),
      );
      // Not yet sent: it stays.
      expect(await held(a.db, 'Observation', 'o2'), isNotNull);
    });

    test(
        'a role widened between pages of a first read of the history: what '
        'they may now read comes down, older included', () async {
      var armed = false;
      var pages = 0;
      final a = await newPhone(
        [_amina],
        (c) => _BeforeEach(c, (request) async {
          final path = request.url.path;
          if (armed &&
              request.method == 'GET' &&
              RegExp(r'(^|/)_history$').hasMatch(path) &&
              !RegExp(r'[A-Z][a-zA-Z]+/[^/]+/_history$').hasMatch(path) &&
              ++pages == 2) {
            armed = false;
            final account = (await mainServerDb.getUserByPersonId(_amina.id))!;
            await mainServerDb.updateUserScopes(account.id, null);
            await mainServerDb.updateUserRole(account.id, 'clinician');
            await mainServerDb.bumpTokenGeneration(account.id);
          }
        }),
      );
      await enrol(a, role: 'registration');
      for (var i = 0; i < 500; i++) {
        await save(mainServerDb, {'id': 'old$i'}, by: null);
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await saveAs(mainServerDb, observation('o1'), null);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await save(mainServerDb, {'id': 'pnew'}, by: null);
      armed = true;
      final one = await syncNow(a);
      expect(one.error, isNull);
      expect(pages, greaterThanOrEqualTo(2));
      expect(armed, isFalse);
      final two = await syncNow(a);
      expect(two.error, isNull);
      expect(two.report.failures, isEmpty);
      expect(await held(a.db, 'Observation', 'o1'), isNotNull);
      expect(await read(a.db, 'old0'), isNotNull);
    });

    test("a clerk's write answers alike for a staff id held and one not held",
        () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      final h = {
        'Authorization': 'Bearer ${grant.token}',
        'Content-Type': 'application/fhir+json',
      };
      final answers = <String>[];
      for (final id in [_okotId, 'nosuch']) {
        final r = await toMainServer.put(
          Uri.parse('$mainServerBase/Practitioner/$id'),
          headers: h,
          body: jsonEncode(staffOf(_amina, id).toJson()),
        );
        expect(r.statusCode, 403, reason: r.body);
        answers.add(
          (jsonDecode(r.body)['issue'] as List).first['diagnostics'] as String,
        );
        final g = await toMainServer.get(
          Uri.parse('$mainServerBase/Practitioner/$id'),
          headers: h,
        );
        expect(g.statusCode, 404, reason: g.body);
      }
      expect(answers.toSet(), hasLength(1));
    });

    test(
        "a clerk's own staff record the main server no longer holds stays on "
        'the phone', () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await saveAs(a.db, staffOf(_amina, _aminaId), _amina);
      expect((await syncNow(a)).error, isNull);
      expect(await held(mainServerDb, 'Practitioner', _aminaId), isNotNull);
      // The main server restored from a backup made before it arrived.
      await mainServerDb.removeLocally(['Practitioner/$_aminaId']);
      final again = await syncNow(a);
      expect(again.error, isNull);
      expect(again.report.failures, isEmpty);
      expect(await held(a.db, 'Practitioner', _aminaId), isNotNull);
    });

    test(
        'an administrator adding another URI identifier leaves a staff record '
        "its person's own", () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      // Okot has an account at the main server.
      await enrol(await newPhone([_okot]));
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      expect((await syncNow(a)).error, isNull);
      expect(await held(a.db, 'Practitioner', _aminaId), isNotNull);
      await saveAs(
        mainServerDb,
        fhir.Practitioner.fromJson({
          ...staffOf(_amina, _aminaId).toJson(),
          'identifier': [
            {'system': personIdSystem, 'value': _amina.id},
            {'system': personIdSystem, 'value': 'https://example.org/staff/7'},
          ],
        }),
        null,
      );
      final job = await syncNow(a);
      expect(job.error, isNull);
      expect(
        (await held(a.db, 'Practitioner', _aminaId))!.toJson()['identifier'],
        hasLength(2),
      );
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      final r = await toMainServer.get(
        Uri.parse('$mainServerBase/Practitioner/$_aminaId/_history'),
        headers: {'Authorization': 'Bearer ${grant.token}'},
      );
      expect(r.statusCode, 200, reason: r.body);
      // Another person's id on it ends it being hers.
      await saveAs(
        mainServerDb,
        fhir.Practitioner.fromJson({
          ...staffOf(_amina, _aminaId).toJson(),
          'identifier': [
            {'system': personIdSystem, 'value': _amina.id},
            {'system': personIdSystem, 'value': _okot.id},
          ],
        }),
        null,
      );
      final r2 = await toMainServer.get(
        Uri.parse('$mainServerBase/Practitioner/$_aminaId'),
        headers: {'Authorization': 'Bearer ${grant.token}'},
      );
      expect(r2.statusCode, 404, reason: r2.body);
    });

    test(
        'a person who leaves while another process syncs the phone: what the '
        'one syncing may read stays', () async {
      await saveAs(mainServerDb, observation('o1'), null);
      final a = await newPhone([_amina, _okot]);
      await enrol(a);
      await saveAs(mainServerDb, observation('o0'), null);
      expect((await syncNow(a, people: [_amina])).error, isNull);
      expect(await held(a.db, 'Observation', 'o0'), isNotNull);
      await saveAs(mainServerDb, observation('o2'), null);
      var fired = false;
      final inner = a.server.createRouter().call;
      // Amina leaves, through this process, while the other process's
      // sync as Okot is writing.
      Future<Response> wrapped(Request r) async {
        final res = await inner(r);
        if (!fired && await held(a.db, 'Observation', 'o2') != null) {
          fired = true;
          await a.sync.personLeftPhone(_amina.id);
        }
        return res;
      }

      final other = MainServerSync(
        a.db,
        router: wrapped,
        localBase: Uri.parse('http://127.0.0.1'),
        client: AuditForwarder.pinnedClient,
      );
      Future<SyncJob> run() async {
        final job = await other.startAsPeople(
          mainServer: mainServerBase,
          certificate: mainServerCertificate,
          people: [_okot],
        );
        await job!.done;
        return job;
      }

      expect((await run()).error, isNull);
      expect(fired, isTrue);
      for (final id in ['o0', 'o1', 'o2']) {
        expect(await held(a.db, 'Observation', id), isNotNull, reason: id);
      }
      expect(await a.db.peopleReach(mainServerBase), {_okot.id: isNotEmpty});
    });

    test(
        "a clerk's first sync that fails after sending keeps on the phone "
        'what it sent', () async {
      var fail = false;
      final a = await newPhone(
        [_amina],
        (c) => _BeforeEach(c, (request) async {
          if (fail &&
              request.method == 'GET' &&
              RegExp(r'(^|/)_history$').hasMatch(request.url.path)) {
            throw const SocketException('dropped');
          }
        }),
      );
      await enrol(a, role: 'registration');
      await save(a.db, {'id': 'p1'});
      expect(await a.db.peopleReach(mainServerBase), isEmpty);
      fail = true;
      final job = await syncNow(a);
      expect(job.error ?? job.report.failures, isNotEmpty);
      expect(await read(mainServerDb, 'p1'), isNotNull);
      expect(await read(a.db, 'p1'), isNotNull);
    });

    test(
        'a person who leaves while another process syncs the phone as them is '
        'not recorded again', () async {
      final a = await newPhone([_amina, _okot]);
      await enrol(a);
      expect((await syncNow(a)).error, isNull);
      await save(mainServerDb, {'id': 'p7'}, by: null);
      var fired = false;
      final inner = a.server.createRouter().call;
      Future<Response> wrapped(Request r) async {
        final res = await inner(r);
        if (!fired && await read(a.db, 'p7') != null) {
          fired = true;
          await a.sync.personLeftPhone(_amina.id);
        }
        return res;
      }

      final other = MainServerSync(
        a.db,
        router: wrapped,
        localBase: Uri.parse('http://127.0.0.1'),
        client: AuditForwarder.pinnedClient,
      );
      final job = await other.startAsPeople(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        people: [_amina, _okot],
      );
      await job!.done;
      expect(fired, isTrue);
      expect(
        (await a.db.peopleReach(mainServerBase)).keys,
        isNot(contains(_amina.id)),
      );
    });

    test(
        "a clerk cannot put another person's id on their own staff record, "
        'whether or not that person has an account yet', () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      expect(await mainServerDb.getUserByPersonId(_okot.id), isNull);
      Future<http.Response> put(String id, List<String> ids) =>
          toMainServer.put(
            Uri.parse('$mainServerBase/Practitioner/$id'),
            headers: {
              'Authorization': 'Bearer ${grant.token}',
              'Content-Type': 'application/fhir+json',
            },
            body: jsonEncode({
              'resourceType': 'Practitioner',
              'id': id,
              'identifier': [
                for (final v in ids) {'system': personIdSystem, 'value': v},
              ],
            }),
          );
      expect((await put(_aminaId, [_amina.id, _okot.id])).statusCode, 403);
      expect((await put('amina-2', [_amina.id, _okot.id])).statusCode, 403);
      expect(
        (await put(_aminaId, [_amina.id, 'https://example.org/x'])).statusCode,
        403,
      );
      // Their own record unchanged stays theirs to write.
      expect((await put(_aminaId, [_amina.id])).statusCode, 200);
    });

    test(
        'one who may add people edits a staff record carrying an '
        "administrator's URI identifier, and cannot take it off", () async {
      final a = await newPhone();
      await enrol(a, role: 'registration', canAddPeople: true);
      await enrol(await newPhone([_okot]));
      await saveAs(
        mainServerDb,
        fhir.Practitioner.fromJson({
          'resourceType': 'Practitioner',
          'id': _okotId,
          'identifier': [
            {'system': personIdSystem, 'value': _okot.id},
            {'system': personIdSystem, 'value': 'https://example.org/staff/7'},
          ],
        }),
        null,
      );
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      Future<http.Response> put(String id, List<String> ids) =>
          toMainServer.put(
            Uri.parse('$mainServerBase/Practitioner/$id'),
            headers: {
              'Authorization': 'Bearer ${grant.token}',
              'Content-Type': 'application/fhir+json',
            },
            body: jsonEncode({
              'resourceType': 'Practitioner',
              'id': id,
              'identifier': [
                for (final v in ids) {'system': personIdSystem, 'value': v},
              ],
              'name': [
                {'text': 'Okot Ojok'},
              ],
            }),
          );
      expect(
        (await put(_okotId, [_okot.id, 'https://example.org/staff/7']))
            .statusCode,
        200,
      );
      expect((await put(_okotId, [_okot.id])).statusCode, 403);
      // A record that is no one's yet gets one person id, not two.
      expect(
        (await put(_akelloId, [_akello.id, 'https://example.org/y']))
            .statusCode,
        403,
      );
      expect((await put(_akelloId, [_akello.id])).statusCode, 201);
      // Nor a second one later, whether or not the first has an account:
      // Akello has none here.
      expect(await mainServerDb.getUserByPersonId(_akello.id), isNull);
      expect(
        (await put(_akelloId, [_akello.id, _okot.id])).statusCode,
        403,
      );
      // A copy of an existing person id in capitals (RFC 9562 §4: the
      // same UUID) is refused.
      expect(
        (await put('new-3', [_okot.id.toUpperCase()])).statusCode,
        403,
      );
      const another = 'urn:uuid:00000000-0000-4000-8000-000000000000';
      expect((await put(_akelloId, [_akello.id, another])).statusCode, 403);
    });

    test(
        'a take-off the lease blocks is made once the lease is free, and not '
        'once cancelled', () async {
      Future<(_Phone, MainServerSync)> phoneWithShortLease() async {
        final a = await newPhone([_amina, _okot]);
        await enrol(a);
        await saveAs(mainServerDb, observation('o1'), null);
        expect((await syncNow(a, people: [_amina])).error, isNull);
        expect(await held(a.db, 'Observation', 'o1'), isNotNull);
        // Okot, the one left, reads only patients.
        await a.db.setPersonScopes(
          mainServerBase,
          _okot.id,
          scopes: ['user/Patient.crus'],
          since: await a.db.leftMark(),
        );
        final short = MainServerSync(
          a.db,
          router: a.server.createRouter().call,
          localBase: Uri.parse('http://127.0.0.1'),
          jobs: SyncJobs(staleAfter: const Duration(milliseconds: 300)),
          client: AuditForwarder.pinnedClient,
        );
        // Another process's sync holds the lease, and stops beating.
        expect(
          await a.db.claimSyncLease(
            'other',
            mainServerBase,
            staleAfter: const Duration(milliseconds: 300),
          ),
          isTrue,
        );
        await short.personLeftPhone(_amina.id);
        expect(await held(a.db, 'Observation', 'o1'), isNotNull);
        return (a, short);
      }

      // Made once the lease goes stale: looked for until then, however
      // slow the machine.
      final (a, _) = await phoneWithShortLease();
      final until = DateTime.now().add(const Duration(seconds: 20));
      while (await held(a.db, 'Observation', 'o1') != null &&
          DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await held(a.db, 'Observation', 'o1'), isNull);

      // Cancelled: still there well after the lease went stale, the
      // first phone's take-off having been made in that time.
      final (b, short) = await phoneWithShortLease();
      short.cancelWaitingTakeOffs();
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(await held(b.db, 'Observation', 'o1'), isNotNull);
    });

    test(
        "the main server's history and reads give a clerk only what they may "
        'read, and their own staff record', () async {
      final a = await newPhone();
      await enrol(a, role: 'registration');
      await save(mainServerDb, {'id': 'p2'}, by: null);
      await saveAs(mainServerDb, observation('o1'), null);
      await saveAs(mainServerDb, staffOf(_amina, _aminaId), null);
      await saveAs(mainServerDb, staffOf(_okot, _okotId), null);
      final grant = await personGrantAt(
        toMainServer,
        Uri.parse('$mainServerBase/'),
        await DeviceIdentity.load(a.db),
        _amina,
      );
      Future<http.Response> get(String path) => toMainServer.get(
            Uri.parse('$mainServerBase/$path'),
            headers: {'Authorization': 'Bearer ${grant.token}'},
          );
      final history = await get('_history?_count=100');
      expect(history.statusCode, 200, reason: history.body);
      final keys = {
        for (final e in (jsonDecode(history.body)['entry'] as List? ?? []))
          '${e['resource']?['resourceType']}/${e['resource']?['id']}',
      };
      expect(keys, containsAll(['Patient/p2', 'Practitioner/$_aminaId']));
      expect(
        keys.where(
          (k) =>
              !k.startsWith('Patient/') &&
              !k.startsWith('RelatedPerson/') &&
              !k.startsWith('List/') &&
              k != 'Practitioner/$_aminaId',
        ),
        isEmpty,
      );
      expect((await get('Practitioner/$_aminaId')).statusCode, 200);
      expect((await get('Practitioner/$_aminaId/_history')).statusCode, 200);
      // Someone else's staff record reads as one not held (R4B
      // security.html, read 2026-12-26).
      expect((await get('Practitioner/$_okotId')).statusCode, 404);
      expect((await get('Observation/o1')).statusCode, 403);
      expect((await get('Practitioner?_id=okot')).statusCode, 403);
    });
  });
  group(
      'a note saved on two phones ends the same everywhere '
      '(Grey 2026-12-30)', () {
    // Measured 2026-12-30 on 8436e5b: in 7 of 10 of these runs a phone
    // ended holding another note than the main server, refused at every
    // later sync.
    Map<String, dynamic> shared(
      String docStatus,
      String words, {
      PhonePerson? signer,
      String? reason,
      String status = 'current',
    }) =>
        {
          'resourceType': 'DocumentReference',
          'id': 'sh',
          if (reason != null)
            'extension': [
              {
                'url': noteReasonUrl,
                'valueCodeableConcept': {'text': reason},
              },
            ],
          'status': status,
          'docStatus': docStatus,
          'subject': {'reference': 'Patient/p1'},
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
            {'reference': 'Practitioner/$_okotId'},
          ],
          if (signer != null)
            'authenticator': {
              'reference': 'Practitioner/${signer.id.substring(9)}',
            },
          'content': [
            {
              'attachment': {
                'contentType': 'text/plain',
                'data': base64Encode(utf8.encode(words)),
              },
            },
          ],
        };

    // `docStatus words`, or `withdrawn words`; null for none.
    String? told(fhir.Resource? r) {
      if (r is! fhir.DocumentReference) return null;
      final words = utf8.decode(
        base64Decode(r.content.first.attachment.data!.valueString!),
      );
      return r.status.valueString == 'entered-in-error'
          ? 'withdrawn $words'
          : '${r.docStatus?.valueString} $words';
    }

    Future<String?> heldBy(FhirAntDb db) async => told(
          await db.getResource(fhir.R4ResourceType.DocumentReference, 'sh'),
        );

    Future<void> saveOn(
      _Phone p,
      PhonePerson by,
      Map<String, dynamic> json,
    ) async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await runZoned(
        () => p.db.saveResource(fhir.Resource.fromJson(json)),
        zoneValues: {savedByZoneKey: by.id},
      );
    }

    Future<void> deleteOn(_Phone p, PhonePerson by) async {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await runZoned(
        () => p.db.deleteResource(fhir.R4ResourceType.DocumentReference, 'sh'),
        zoneValues: {savedByZoneKey: by.id},
      );
    }

    // One sync in which nothing is refused, held back or left for later.
    Future<SyncJob> clean(_Phone p, String why) async {
      final j = await syncNow(p);
      expect(j.error, isNull, reason: why);
      expect(j.report.failures, isEmpty, reason: why);
      expect(j.report.waiting, isEmpty, reason: why);
      expect(j.report.retryLater, isEmpty, reason: why);
      return j;
    }

    Future<void> staff(_Phone p, PhonePerson who) => saveOn(p, who, {
          'resourceType': 'Practitioner',
          'id': who.id.substring(9),
          'identifier': [
            {'system': personIdSystem, 'value': who.id},
          ],
        });

    // Phones a (Amina), b (Okot) and c (Amina again), each holding the
    // draft W1 that Amina and Okot both wrote.
    Future<Map<String, _Phone>> threePhones() async {
      final a = await newPhone();
      final b = await newPhone([_okot]);
      final c = await newPhone();
      await enrol(a);
      await enrol(b);
      await enrol(c);
      await staff(a, _amina);
      await staff(b, _okot);
      await saveOn(a, _amina, {'resourceType': 'Patient', 'id': 'p1'});
      await clean(b, 'setup b');
      await clean(a, 'setup a');
      await saveOn(a, _amina, shared('preliminary', 'W1'));
      await clean(a, 'draft up');
      await clean(b, 'draft to b');
      await clean(c, 'draft to c');
      expect(await heldBy(c.db), 'preliminary W1');
      return {'a': a, 'b': b, 'c': c};
    }

    // The main server's administrator marks the note entered in error.
    Future<void> withdrawOnMain() async {
      final held = (await mainServerDb.getResource(
        fhir.R4ResourceType.DocumentReference,
        'sh',
      ))!
          .toJson()
        ..remove('meta');
      held['status'] = 'entered-in-error';
      held['docStatus'] = 'entered-in-error';
      held['extension'] = [
        {
          'url': noteReasonUrl,
          'valueCodeableConcept': {'text': 'wrong patient'},
        },
      ];
      final r = await toMainServer.put(
        Uri.parse('$mainServerBase/DocumentReference/sh'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(held),
      );
      expect(r.statusCode, 200, reason: r.body);
    }

    // The words of every version of the note the main server keeps, and
    // `deleted` for each delete.
    Future<List<String?>> keptAbove() async => [
          for (final v in await mainServerDb.getHistory(
            fhir.R4ResourceType.DocumentReference,
            'sh',
          ))
            v.resource == null ? 'deleted' : told(v.resource),
        ];

    // Every phone syncs twice more: nothing is refused or held back, the
    // second round moves nothing, and the main server and every phone
    // hold [note]. The main server's history holds each of [kept].
    Future<void> endsAs(
      Map<String, _Phone> phones,
      String note, {
      List<String> kept = const [],
      bool listed = true,
    }) async {
      for (final round in [1, 2]) {
        for (final e in phones.entries) {
          final j = await clean(e.value, 'round $round, phone ${e.key}');
          if (round == 2) {
            expect(
              [
                j.report.writtenToPeer,
                j.report.writtenHere,
                j.report.deletedOnPeer,
                j.report.deletedHere,
              ],
              [0, 0, 0, 0],
              reason: 'phone ${e.key} still moves the note',
            );
          }
        }
      }
      expect(await heldBy(mainServerDb), note, reason: 'main server');
      for (final e in phones.entries) {
        expect(await heldBy(e.value.db), note, reason: 'phone ${e.key}');
      }
      expect(await keptAbove(), containsAll(kept));
      final rows = [
        for (final c in await mainServerDb.syncClashes())
          if (c.key == 'DocumentReference/sh') c,
      ];
      expect(rows, listed ? isNotEmpty : isEmpty);
    }

    for (final first in ['a', 'b']) {
      for (final later in ['edit', 'signature']) {
        test(
            'signed on one phone, edited by its other author on another '
            '(phone $first syncs first, the $later saved later)', () async {
          final ps = await threePhones();
          Future<void> sign() => saveOn(
                ps['a']!,
                _amina,
                shared('final', 'W1', signer: _amina),
              );
          Future<void> edit() =>
              saveOn(ps['b']!, _okot, shared('preliminary', 'W2'));
          if (later == 'edit') {
            await sign();
            await edit();
          } else {
            await edit();
            await sign();
          }
          for (final n in first == 'a' ? ['a', 'b'] : ['b', 'a']) {
            await clean(ps[n]!, 'phone $n');
          }
          await endsAs(ps, 'final W1', kept: ['preliminary W2']);
        });
      }
    }

    for (final first in ['a', 'c']) {
      test('one person signs on two phones (phone $first syncs first)',
          () async {
        final ps = await threePhones();
        await saveOn(ps['a']!, _amina, shared('final', 'Wa', signer: _amina));
        await saveOn(ps['c']!, _amina, shared('final', 'Wc', signer: _amina));
        for (final n in first == 'a' ? ['a', 'c'] : ['c', 'a']) {
          await clean(ps[n]!, 'phone $n');
        }
        await endsAs(
          ps,
          first == 'a' ? 'final Wa' : 'final Wc',
          kept: ['final Wa', 'final Wc'],
        );
      });
    }

    // Signed W1 and held by every phone.
    Future<Map<String, _Phone>> signedEverywhere() async {
      final ps = await threePhones();
      await saveOn(ps['a']!, _amina, shared('final', 'W1', signer: _amina));
      for (final n in ['a', 'b', 'c']) {
        await clean(ps[n]!, 'signed to $n');
      }
      expect(await heldBy(ps['b']!.db), 'final W1');
      return ps;
    }

    for (final sameReason in [true, false]) {
      for (final later in ['a', 'c']) {
        test(
            'one signer amends on two phones '
            '(${sameReason ? 'the same reason' : 'different reasons'}, '
            "phone $later's saved later, phone a syncs first)", () async {
          final ps = await signedEverywhere();
          Future<void> onA() => saveOn(
                ps['a']!,
                _amina,
                shared('amended', 'Wa', signer: _amina, reason: 'typo'),
              );
          Future<void> onC() => saveOn(
                ps['c']!,
                _amina,
                shared(
                  'amended',
                  'Wc',
                  signer: _amina,
                  reason: sameReason ? 'typo' : 'dose',
                ),
              );
          if (later == 'a') {
            await onC();
            await onA();
          } else {
            await onA();
            await onC();
          }
          await clean(ps['a']!, 'phone a');
          await clean(ps['c']!, 'phone c');
          // The later amendment stands; the earlier is in the history.
          await endsAs(
            ps,
            later == 'a' ? 'amended Wa' : 'amended Wc',
            kept: ['amended Wa', 'amended Wc', 'final W1'],
          );
        });
      }
    }

    test(
        'signed with other words on a second phone, then amended there, '
        'both sent in one sync', () async {
      final ps = await threePhones();
      await saveOn(ps['a']!, _amina, shared('final', 'Wa', signer: _amina));
      await clean(ps['a']!, 'phone a');
      await saveOn(ps['c']!, _amina, shared('final', 'Wc', signer: _amina));
      await saveOn(
        ps['c']!,
        _amina,
        shared('amended', 'Wc2', signer: _amina, reason: 'dose'),
      );
      await clean(ps['c']!, 'phone c');
      // The second signing lost and is history; her amendment amends the
      // note that stands.
      await endsAs(ps, 'amended Wc2', kept: ['final Wa', 'final Wc']);
      final copies = [
        for (final v in await mainServerDb.getHistory(
          fhir.R4ResourceType.DocumentReference,
          'sh',
        ))
          if (v.resource != null && isSentCopy(v.resource!.toJson()))
            told(v.resource),
      ];
      expect(copies, ['final Wc']);
    });

    test('a phone that missed an amendment takes the withdrawal', () async {
      final ps = await signedEverywhere();
      await saveOn(
        ps['a']!,
        _amina,
        shared('amended', 'W3', signer: _amina, reason: 'typo'),
      );
      await clean(ps['a']!, 'amendment up');
      await withdrawOnMain();
      await endsAs(ps, 'withdrawn W3', listed: false);
    });

    test(
        'a phone that missed two amendments takes a third that gives the '
        "first one's reason again", () async {
      final ps = await signedEverywhere();
      for (final (words, reason) in [
        ('W2', 'typo'),
        ('W3', 'dose'),
        ('W4', 'typo'),
      ]) {
        await saveOn(
          ps['a']!,
          _amina,
          shared('amended', words, signer: _amina, reason: reason),
        );
        await clean(ps['a']!, '$words up');
        if (words == 'W2') await clean(ps['b']!, 'W2 to b');
      }
      await endsAs(ps, 'amended W4', listed: false);
    });

    test('withdrawn on the main server, amended on a phone meanwhile',
        () async {
      final ps = await signedEverywhere();
      await withdrawOnMain();
      await saveOn(
        ps['a']!,
        _amina,
        shared('amended', 'W3', signer: _amina, reason: 'typo'),
      );
      await clean(ps['a']!, 'amendment up');
      // The withdrawal stands, whichever was saved later; the amendment
      // is kept.
      await endsAs(ps, 'withdrawn W1', kept: ['amended W3']);
    });

    for (final first in ['a', 'c']) {
      test(
          'withdrawn by its signer on one phone, amended on another '
          '(phone $first syncs first)', () async {
        final ps = await signedEverywhere();
        await saveOn(
          ps['c']!,
          _amina,
          shared('amended', 'Wc', signer: _amina, reason: 'typo'),
        );
        await saveOn(
          ps['a']!,
          _amina,
          shared(
            'entered-in-error',
            'W1',
            signer: _amina,
            reason: 'wrong patient',
            status: 'entered-in-error',
          ),
        );
        for (final n in first == 'a' ? ['a', 'c'] : ['c', 'a']) {
          await clean(ps[n]!, 'phone $n');
        }
        // The withdrawal that reaches the main server after the
        // amendment withdraws the note as amended: its words stay as
        // they stand, and the withdrawal as sent is kept as history.
        await endsAs(
          ps,
          first == 'a' ? 'withdrawn W1' : 'withdrawn Wc',
          kept: first == 'a' ? ['amended Wc'] : ['amended Wc', 'withdrawn W1'],
        );
      });
    }

    for (final first in ['a', 'b']) {
      for (final later in ['delete', 'signature']) {
        test(
            'a draft deleted on one phone and signed on another '
            '(phone $first syncs first, the $later saved later)', () async {
          final ps = await threePhones();
          Future<void> sign() => saveOn(
                ps['a']!,
                _amina,
                shared('final', 'W1', signer: _amina),
              );
          Future<void> delete() => deleteOn(ps['b']!, _okot);
          if (later == 'delete') {
            await sign();
            await delete();
          } else {
            await delete();
            await sign();
          }
          for (final n in first == 'a' ? ['a', 'b'] : ['b', 'a']) {
            await clean(ps[n]!, 'phone $n');
          }
          // A signed note is never deleted: not as the record, and, once
          // it stands signed, not for a moment in its history.
          await endsAs(ps, 'final W1');
          if (first == 'a') {
            expect(await keptAbove(), isNot(contains('deleted')));
          }
        });
      }
    }

    for (final first in ['a', 'b']) {
      test(
          'a draft withdrawn by one author and signed by the other '
          '(phone $first syncs first)', () async {
        final ps = await threePhones();
        await saveOn(ps['a']!, _amina, shared('final', 'W1', signer: _amina));
        await saveOn(
          ps['b']!,
          _okot,
          shared(
            'entered-in-error',
            'W1',
            reason: 'wrong patient',
            status: 'entered-in-error',
          ),
        );
        for (final n in first == 'a' ? ['a', 'b'] : ['b', 'a']) {
          await clean(ps[n]!, 'phone $n');
        }
        // Okot never signed it: his withdrawal of the draft does not
        // withdraw the note Amina signed. When it reached the main server
        // first, the draft was withdrawn, and stays so.
        await endsAs(
          ps,
          first == 'a' ? 'final W1' : 'withdrawn W1',
          kept: ['final W1', 'withdrawn W1'],
        );
      });
    }

    // Review 2026-12-30: a phone that still held the draft sent the
    // signer's withdrawal with the words and the patient it had, and
    // they replaced the signed note's.
    test(
        'a withdrawal made on a phone that never took the signed note '
        'withdraws the note as signed: its words and its patient stay',
        () async {
      final ps = await threePhones();
      await saveOn(ps['a']!, _amina, shared('final', 'Wa', signer: _amina));
      await clean(ps['a']!, 'signed');
      await saveOn(ps['c']!, _amina, {
        ...shared(
          'entered-in-error',
          'Other words',
          signer: _amina,
          reason: 'wrong patient',
          status: 'entered-in-error',
        ),
        'subject': {'reference': 'Patient/p2'},
      });
      await clean(ps['c']!, 'withdrawn');
      await endsAs(ps, 'withdrawn Wa', kept: ['withdrawn Other words']);
      final held = (await mainServerDb.getResource(
        fhir.R4ResourceType.DocumentReference,
        'sh',
      ))!
          .toJson();
      expect((held['subject'] as Map)['reference'], 'Patient/p1');
    });

    // Review 2026-12-30: made from the draft, the amendment was asked
    // about as a change to the draft, and the reason was compared with
    // nothing.
    for (final (reason, holds) in [
      ('typo', 'the draft'),
      ('dose', 'the draft'),
      ('typo', 'nothing'),
    ]) {
      test(
          'an amendment made on a phone that never took the signed note '
          'is asked about as an amendment of the note as it stands '
          '(its reason: $reason; the phone held $holds)', () async {
        final ps = await threePhones();
        if (holds == 'nothing') {
          // A phone of the signer's that never took the note at all: its
          // version names no version it was made from.
          final e = await newPhone();
          await enrol(e);
          ps['c'] = e;
        }
        await saveOn(ps['a']!, _amina, shared('final', 'Wa', signer: _amina));
        await clean(ps['a']!, 'signed');
        await saveOn(
          ps['a']!,
          _amina,
          shared('amended', 'Wa2', signer: _amina, reason: 'typo'),
        );
        await clean(ps['a']!, 'amended');
        await saveOn(
          ps['c']!,
          _amina,
          shared('amended', 'Wz', signer: _amina, reason: reason),
        );
        if (reason == 'typo') {
          // The reason the note gives already: refused, as the same save
          // is refused sent to the main server directly.
          final j = await syncNow(ps['c']!);
          expect(
            j.report.waiting.single,
            contains('with a reason of its own'),
          );
          expect(await heldBy(mainServerDb), 'amended Wa2');
        } else {
          // Its signer's amendment, with a reason of its own: taken.
          await clean(ps['c']!, 'amended on c');
          await endsAs(ps, 'amended Wz', kept: ['amended Wa2']);
        }
      });
    }

    test(
        "an administrator's withdrawal made on a phone stands over the "
        "signer's amendment made meanwhile", () async {
      final ps = await threePhones();
      final d = await newPhone([_akello]);
      await enrol(d, role: 'admin');
      await staff(d, _akello);
      await saveOn(ps['a']!, _amina, shared('final', 'W1', signer: _amina));
      await clean(ps['a']!, 'signed');
      await clean(d, 'signed to d');
      await saveOn(
        ps['a']!,
        _amina,
        shared('amended', 'W2', signer: _amina, reason: 'typo'),
      );
      await saveOn(
        d,
        _akello,
        shared(
          'entered-in-error',
          'W1',
          signer: _amina,
          reason: 'wrong patient',
          status: 'entered-in-error',
        ),
      );
      await clean(ps['a']!, 'amended');
      await clean(d, 'withdrawn');
      // It withdraws the note as it stands, amended.
      await endsAs(
        {...ps, 'd': d},
        'withdrawn W2',
        kept: ['amended W2', 'withdrawn W1'],
      );
    });

    // Review 2026-12-30: the withdrawal is put on the amended note, and
    // its reason was compared with the amendment's, which its sender had
    // not seen; the sender's phone was refused at every sync.
    for (final by in ['its signer', 'an administrator']) {
      test(
          'a withdrawal by $by that gives the reason an amendment made '
          'on another phone gave is taken', () async {
        final ps = await threePhones();
        final d = await newPhone([_akello]);
        await enrol(d, role: 'admin');
        await staff(d, _akello);
        await saveOn(ps['a']!, _amina, shared('final', 'W1', signer: _amina));
        await clean(ps['a']!, 'signed');
        await clean(ps['c']!, 'signed to c');
        await clean(d, 'signed to d');
        await saveOn(
          ps['c']!,
          _amina,
          shared('amended', 'W2', signer: _amina, reason: 'error in the note'),
        );
        await clean(ps['c']!, 'amended');
        final sender = by == 'its signer' ? ps['a']! : d;
        await saveOn(
          sender,
          by == 'its signer' ? _amina : _akello,
          shared(
            'entered-in-error',
            'W1',
            signer: _amina,
            reason: 'error in the note',
            status: 'entered-in-error',
          ),
        );
        await clean(sender, 'withdrawn');
        await endsAs(
          {...ps, 'd': d},
          'withdrawn W2',
          kept: ['amended W2', 'withdrawn W1'],
        );
      });
    }

    // Review 2026-12-30: a withdrawal is asked for a reason of its own
    // against the note its sender made it from, and against the note
    // held when it names no signed version it was made from.
    for (final holds in ['the amended note', 'the draft', 'nothing']) {
      test(
          'a withdrawal repeating the reason of the amended note, sent '
          'from a phone that held $holds, waits', () async {
        final ps = await threePhones();
        await saveOn(ps['a']!, _amina, shared('final', 'W1', signer: _amina));
        await clean(ps['a']!, 'signed');
        await saveOn(
          ps['a']!,
          _amina,
          shared('amended', 'W2', signer: _amina, reason: 'typo'),
        );
        await clean(ps['a']!, 'amended');
        var sender = ps['a']!;
        if (holds == 'nothing') {
          sender = await newPhone();
          await enrol(sender);
        }
        // Phone c still holds the draft both phones began with.
        if (holds == 'the draft') {
          sender = ps['c']!;
          expect(await heldBy(sender.db), 'preliminary W1');
        }
        await saveOn(
          sender,
          _amina,
          shared(
            'entered-in-error',
            holds == 'the amended note' ? 'W2' : 'Other words',
            signer: _amina,
            reason: 'typo',
            status: 'entered-in-error',
          ),
        );
        final j = await syncNow(sender);
        expect(j.report.waiting.single, contains('with a reason of its own'));
        expect(await heldBy(mainServerDb), 'amended W2');
      });
    }

    // Review 2026-12-30: the main server reads what it holds as the
    // sender, and a staff record the sender may not read reads as not
    // held; marked as not held, the write answered 412 at every sync.
    test(
        "a registration clerk's own staff record, made by the "
        'administrator before she joined, goes up; a colleague\'s is '
        'refused and kept waiting', () async {
      const rita = PhonePerson(
        id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
        name: 'Rita Clerk',
      );
      final ritaId = rita.id.substring(9);
      final r = await newPhone([rita]);
      await enrol(r, role: 'registration');
      for (final (id, name) in [(ritaId, 'Rita'), (_okotId, 'Okot')]) {
        await mainServerDb.saveResource(
          fhir.Resource.fromJson({
            'resourceType': 'Practitioner',
            'id': id,
            'name': [
              {'text': '$name, made by the administrator'},
            ],
            'telecom': [
              {'system': 'phone', 'value': '0700 000 000'},
            ],
          }),
        );
      }
      await staff(r, rita);
      await clean(r, 'her own staff record');
      // Nothing is read for her as the main server itself: she reads
      // her own record (review 2026-12-31: a read made as the server was
      // logged under no account, and for a record not held).
      await mainServer.auditQueue.drain();
      expect(
        [
          for (final e in await mainServerDb.getResourcesByType(
            fhir.R4ResourceType.AuditEvent,
          ))
            if (jsonEncode(e.toJson()).contains('fhirant-sync-up')) e.id,
        ],
        isEmpty,
      );
      // Her id is put on the record the administrator made: what the
      // administrator entered stays (review 2026-12-30: her version
      // replaced the record whole, and nothing was listed).
      for (final db in [mainServerDb, r.db]) {
        await clean(r, 'her own staff record, down');
        final hers = (await db.getResource(
          fhir.R4ResourceType.Practitioner,
          ritaId,
        ))!
            .toJson();
        expect(
          ((hers['identifier'] as List).single as Map)['value'],
          rita.id,
        );
        expect(
          ((hers['name'] as List).single as Map)['text'],
          'Rita, made by the administrator',
        );
        expect(
          ((hers['telecom'] as List).single as Map)['value'],
          '0700 000 000',
        );
      }
      await staff(r, _okot);
      final j = await syncNow(r);
      expect(j.report.retryLater, isEmpty);
      expect(j.report.waiting.single, contains('Practitioner/$_okotId'));
      expect(
        await mainServerDb.getResourceHistory(
          fhir.R4ResourceType.Practitioner,
          _okotId,
        ),
        hasLength(1),
      );
    });

    // Second review of 2026-12-30: settled again after the record
    // changed during the call, it was read as the clerk alone, as not
    // held, and her save was left for the next sync.
    test(
        "a clerk's own staff record, made by the administrator and "
        'changed on the main server while her first save goes up, is '
        'merged in that sync', () async {
      const rita = PhonePerson(
        id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
        name: 'Rita Clerk',
      );
      final ritaId = rita.id.substring(9);
      final r = await newPhone([rita]);
      await enrol(r, role: 'registration');
      Map<String, dynamic> made(String phone) => {
            'resourceType': 'Practitioner',
            'id': ritaId,
            'name': [
              {'text': 'Rita, made by the administrator'},
            ],
            'telecom': [
              {'system': 'phone', 'value': phone},
            ],
          };
      await mainServerDb.saveResource(fhir.Resource.fromJson(made('0700 1')));
      await staff(r, rita);
      atMainClock = () => unawaited(
            mainServerDb.saveResource(fhir.Resource.fromJson(made('0700 2'))),
          );
      final j = await clean(r, 'her own staff record');
      expect(atMainClock, isNull);
      expect(j.report.retryLater, isEmpty);
      final hers = (await mainServerDb.getResource(
        fhir.R4ResourceType.Practitioner,
        ritaId,
      ))!
          .toJson();
      expect(((hers['identifier'] as List).single as Map)['value'], rita.id);
      expect(((hers['telecom'] as List).single as Map)['value'], '0700 2');
      expect(
        ((hers['name'] as List).single as Map)['text'],
        'Rita, made by the administrator',
      );
    });

    // Her PractitionerRole too: one the administrator made, naming her
    // Practitioner, is hers by that, and is not replaced unseen.
    // However it names her Practitioner (review 2026-12-31: one naming it
    // by a full or a versioned reference was replaced whole, with nothing
    // listed).
    for (final (form, reference) in [
      ('its id', (String id) => 'Practitioner/$id'),
      (
        'a full address',
        (String id) => 'https://example.org/fhir/Practitioner/$id'
      ),
      ('one version', (String id) => 'Practitioner/$id/_history/1'),
    ]) {
      test(
          "a clerk's own PractitionerRole, made by the administrator and "
          'naming her record by $form, is settled against what the main '
          'server holds: the one that lost is kept and listed', () async {
        const rita = PhonePerson(
          id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
          name: 'Rita Clerk',
        );
        final ritaId = rita.id.substring(9);
        final r = await newPhone([rita]);
        await enrol(r, role: 'registration');
        Map<String, dynamic> role(String code, {bool above = false}) => {
              'resourceType': 'PractitionerRole',
              'id': 'rita-role',
              'practitioner': {
                'reference': above ? reference(ritaId) : 'Practitioner/$ritaId',
              },
              'code': [
                {'text': code},
              ],
            };
        await mainServerDb.saveResource(
          fhir.Resource.fromJson({
            'resourceType': 'Practitioner',
            'id': ritaId,
            'name': [
              {'text': 'Rita, made by the administrator'},
            ],
          }),
        );
        await mainServerDb.saveResource(
          fhir.Resource.fromJson(
            role('Clerk, as the administrator has it', above: true),
          ),
        );
        await staff(r, rita);
        await saveOn(r, rita, role('Clerk, as she has it'));
        await clean(r, 'her own staff records');
        final history = await mainServerDb.getResourceHistory(
          fhir.R4ResourceType.PractitionerRole,
          'rita-role',
        );
        expect(
          [
            for (final v in history)
              ((v.toJson()['code'] as List).single as Map)['text'],
          ],
          containsAll([
            'Clerk, as the administrator has it',
            'Clerk, as she has it',
          ]),
        );
        expect(
          [
            for (final c in await mainServerDb.syncClashes())
              if (c.key == 'PractitionerRole/rita-role') c.field,
          ],
          contains('code'),
        );
      });
    }

    // Second review of 2026-12-30: a staff record held deleted on the
    // main server was not read for a clerk, who reads it as never held,
    // and her version stood over a delete made after it with nothing
    // listed; a clinician, who reads it, ended otherwise.
    for (final role in ['registration', 'clinician']) {
      for (final deleted in ['before', 'after']) {
        test(
            "a $role's own staff record, made by the administrator and "
            'deleted on the main server $deleted she saved hers', () async {
          const rita = PhonePerson(
            id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
            name: 'Rita',
          );
          final ritaId = rita.id.substring(9);
          final r = await newPhone([rita]);
          await enrol(r, role: role);
          await mainServerDb.saveResource(
            fhir.Resource.fromJson({
              'resourceType': 'Practitioner',
              'id': ritaId,
              'name': [
                {'text': 'Rita, made by the administrator'},
              ],
            }),
          );
          Future<void> deleteAbove() async {
            await Future<void>.delayed(const Duration(milliseconds: 5));
            await mainServerDb.deleteResource(
              fhir.R4ResourceType.Practitioner,
              ritaId,
            );
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }

          if (deleted == 'before') await deleteAbove();
          await staff(r, rita);
          if (deleted == 'after') await deleteAbove();
          final j = await syncNow(r);
          final above = await mainServerDb.getResource(
            fhir.R4ResourceType.Practitioner,
            ritaId,
          );
          final rows = [
            for (final c in await mainServerDb.syncClashes())
              if (c.key == 'Practitioner/$ritaId')
                '${c.field} keptFromBelow=${c.keptFromBelow}',
          ];
          if (deleted == 'before') {
            // Saved after the delete: hers stands, and the delete it
            // undid is listed.
            expect(j.report.waiting, isEmpty);
            expect(above, isNotNull);
            expect(rows, ['(deleted) keptFromBelow=true']);
          } else {
            // The delete is the later act: it stands, on her phone too.
            // Her save is kept as history and listed, and nothing waits
            // (review 2026-12-31: the delete written again after her
            // save was refused her, who may not delete, at every sync).
            expect(j.report.waiting, isEmpty);
            expect(j.report.retryLater, isEmpty);
            expect(above, isNull);
            expect(rows, ['(deleted) keptFromBelow=false']);
            expect(
              [
                for (final v in await mainServerDb.getResourceHistory(
                  fhir.R4ResourceType.Practitioner,
                  ritaId,
                ))
                  jsonEncode(v.toJson()).contains(rita.id),
              ],
              contains(true),
            );
            expect(
              await r.db.getResource(fhir.R4ResourceType.Practitioner, ritaId),
              isNull,
            );
          }
        });
      }
    }

    // Only the delete this server held is written again as its own: a
    // delete the person made is theirs, and they may not delete.
    test(
        "a clerk's own staff record, deleted on the main server, then "
        'saved and deleted by her: her delete is refused, and waits', () async {
      const rita = PhonePerson(
        id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
        name: 'Rita',
      );
      final ritaId = rita.id.substring(9);
      final r = await newPhone([rita]);
      await enrol(r, role: 'registration');
      await mainServerDb.saveResource(
        fhir.Resource.fromJson({'resourceType': 'Practitioner', 'id': ritaId}),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await mainServerDb.deleteResource(
        fhir.R4ResourceType.Practitioner,
        ritaId,
      );
      await staff(r, rita);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await runZoned(
        () => r.db.deleteResource(fhir.R4ResourceType.Practitioner, ritaId),
        zoneValues: {savedByZoneKey: rita.id},
      );
      final before = await mainServerDb.getResourceHistory(
        fhir.R4ResourceType.Practitioner,
        ritaId,
      );
      final j = await syncNow(r);
      expect(j.report.waiting.single, contains('Practitioner/$ritaId'));
      expect(
        await mainServerDb.getResourceHistory(
          fhir.R4ResourceType.Practitioner,
          ritaId,
        ),
        hasLength(before.length),
      );
    });

    // The record an administrator made for her comes down to her phone
    // and stays there, before she has put her id on it (the phone takes
    // off what its people may not read, by the same rule).
    test(
        "the staff record an administrator made at a clerk's id comes "
        'down to her phone and stays', () async {
      const rita = PhonePerson(
        id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
        name: 'Rita',
      );
      final ritaId = rita.id.substring(9);
      final r = await newPhone([rita]);
      await enrol(r, role: 'registration');
      await mainServerDb.saveResource(
        fhir.Resource.fromJson({
          'resourceType': 'Practitioner',
          'id': ritaId,
          'name': [
            {'text': 'Rita, made by the administrator'},
          ],
        }),
      );
      for (var i = 0; i < 3; i++) {
        await clean(r, 'sync $i');
        expect(
          await r.db.getResource(fhir.R4ResourceType.Practitioner, ritaId),
          isNotNull,
          reason: 'after sync $i',
        );
      }
    });

    // Second review of 2026-12-30: the main server read, as itself, the
    // history of any record its caller read as not held. Its answer then
    // told the caller which records they may not read exist, how many
    // versions each has and when it was saved, and confirmed a guess at
    // its content. It reads nothing as itself now.
    group(r'what $sync-up answers of a record its caller may not read', () {
      // `$sync-up` as [token] with [version]; the status and the answer,
      // with [id] taken out of it.
      Future<String> up(String token, KeyedUp version, String id) async {
        final r = await toMainServer.post(
          Uri.parse('$mainServerBase/\$sync-up'),
          headers: {
            'Authorization': token,
            'Content-Type': 'application/fhir+json',
          },
          body: jsonEncode(upRequest([version])),
        );
        return '${r.statusCode} ${r.body.replaceAll(id, 'ID')}';
      }

      KeyedUp copy(Map<String, dynamic> json, {DateTime? at}) => (
            key: '${json['resourceType']}/${json['id']}',
            version: UpVersion(
              json: {
                ...json,
                'meta': {
                  'lastUpdated':
                      (at ?? DateTime.now()).toUtc().toIso8601String(),
                },
              },
              changed: const {},
            ),
          );

      KeyedUp delete(String key) => (
            key: key,
            version: UpVersion(
              json: null,
              changed: const {},
              deletedAt: DateTime.now().toUtc().millisecondsSinceEpoch,
              base: 'zz9',
            ),
          );

      // What each send of [make]'s record at [id] is answered, by the
      // send's name. The record is saved on the main server first when
      // [held], and is found unchanged after, with nothing listed for
      // review and nothing of it in an answer.
      Future<Map<String, String>> answers(
        String token,
        List<Map<String, dynamic>> Function(String id) make,
        String id, {
        required bool held,
      }) async {
        final type = fhir.R4ResourceType.fromString(
          make(id).last['resourceType'] as String,
        )!;
        if (held) {
          for (final v in make(id)) {
            await mainServerDb.saveResource(fhir.Resource.fromJson(v));
          }
        }
        final before = await mainServerDb.getResourceHistory(type, id);
        Map<String, dynamic> other(Map<String, dynamic> json) => {
              ...json,
              'language': 'fr',
            };
        final out = <String, String>{
          'an exact copy': await up(token, copy(make(id).last), id),
          'an older, other version': await up(
            token,
            copy(other(make(id).last), at: DateTime.utc(2001)),
            id,
          ),
          'a newer, other version':
              await up(token, copy(other(make(id).last)), id),
          'a delete': await up(token, delete('${type.name}/$id'), id),
        };
        final after = await mainServerDb.getResourceHistory(type, id);
        expect(after, hasLength(before.length), reason: id);
        if (held) expect(after.first.toJson(), before.first.toJson());
        expect(await mainServerDb.syncClashes(), isEmpty, reason: id);
        for (final a in out.values) {
          expect(a, isNot(contains('versionId')), reason: id);
          expect(a, isNot(contains('sentAs')), reason: id);
          expect(a, isNot(contains('clash')), reason: id);
        }
        return out;
      }

      test(
          'a clerk, of a staff record that is not hers: the same whether '
          'the main server holds it', () async {
        const rita = PhonePerson(
          id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
          name: 'Rita Clerk',
        );
        String? token;
        final r = await newPhone(
          [rita],
          (c) => _Watching(c, (request, _) {
            if (request.url.path.endsWith(r'$sync-up')) {
              token = request.headers['authorization'] ??
                  request.headers['Authorization'];
            }
          }),
        );
        await enrol(r, role: 'registration');
        await staff(r, rita);
        await clean(r, 'her own staff record');
        expect(token, isNotNull);
        await mainServerDb.saveResource(
          fhir.Resource.fromJson({
            'resourceType': 'Practitioner',
            'id': _okotId,
            'identifier': [
              {'system': personIdSystem, 'value': _okot.id},
            ],
          }),
        );
        const ids = '6f1c2c1e-0f0a-4c3b-9d0e-70000000000';
        for (final (what, make, held, absent) in <(
          String,
          List<Map<String, dynamic>> Function(String),
          String,
          String,
        )>[
          (
            "a colleague's Practitioner",
            (id) => [
                  {
                    'resourceType': 'Practitioner',
                    'id': id,
                    'identifier': [
                      {'system': personIdSystem, 'value': 'urn:uuid:$id'},
                    ],
                    'name': [
                      {'text': 'A colleague'},
                    ],
                  },
                ],
            '${ids}1',
            '${ids}2',
          ),
          (
            "no one's Practitioner",
            (id) => [
                  {
                    'resourceType': 'Practitioner',
                    'id': id,
                    'name': [
                      {'text': 'No one yet'},
                    ],
                  },
                ],
            '${ids}3',
            '${ids}4',
          ),
          (
            "a colleague's PractitionerRole",
            (id) => [
                  {
                    'resourceType': 'PractitionerRole',
                    'id': id,
                    'practitioner': {'reference': 'Practitioner/$_okotId'},
                    'code': [
                      {'text': 'Nurse'},
                    ],
                  },
                ],
            'role-held',
            'role-absent',
          ),
        ]) {
          expect(
            await answers(token!, make, held, held: true),
            await answers(token!, make, absent, held: false),
            reason: what,
          );
        }
        // A role that names her record now and named a colleague's
        // before was never hers to read or write: nothing of it is
        // answered, an exact copy of either version included (review
        // 2026-12-31: a copy was confirmed with the role's version id).
        final ritaId = rita.id.substring(9);
        List<Map<String, dynamic>> once(String id) => [
              for (final staff in [_okotId, ritaId])
                {
                  'resourceType': 'PractitionerRole',
                  'id': id,
                  'practitioner': {'reference': 'Practitioner/$staff'},
                  'code': [
                    {'text': 'Nurse'},
                  ],
                },
            ];
        final sends = await answers(token!, once, 'role-once', held: true);
        const refused = '"name":"status","valueInteger":403';
        expect(
          [
            for (final MapEntry(:key, :value) in sends.entries)
              if (!value.contains(refused)) key,
          ],
          ['a delete'],
        );
        expect(
          await up(
            token!,
            (
              key: 'PractitionerRole/role-once',
              version: UpVersion(
                json: {
                  ...once('role-once').first,
                  'meta': {
                    'lastUpdated': DateTime.now().toUtc().toIso8601String(),
                  },
                },
                changed: const {},
                base: '1',
              ),
            ),
            'role-once',
          ),
          allOf(contains(refused), isNot(contains('versionId'))),
        );
      });

      // The store is read again each time a record is settled again:
      // one deleted during the call is answered as one deleted before it.
      test(
          "a patient's app, of another patient's record deleted while it "
          'sends: answered as one deleted before', () async {
        for (final id in ['p1', 'p2']) {
          await mainServerDb.saveResource(
            fhir.Resource.fromJson({'resourceType': 'Patient', 'id': id}),
          );
        }
        final token = 'Bearer ${await issueTestToken(
          mainServerDb,
          username: 'patient-app',
          role: 'patient',
          scopes: ['patient/Observation.cruds', 'patient/Patient.crus'],
          patientId: 'p1',
        )}';
        Map<String, dynamic> reading(String id, String patient) => {
              'resourceType': 'Observation',
              'id': id,
              'status': 'final',
              'code': {'text': 'Weight'},
              'subject': {'reference': 'Patient/$patient'},
            };
        for (final id in ['gone-before', 'gone-meanwhile']) {
          await mainServerDb.saveResource(
            fhir.Resource.fromJson(reading(id, 'p2')),
          );
        }
        await mainServerDb.deleteResource(
          fhir.R4ResourceType.Observation,
          'gone-before',
        );
        final before =
            await up(token, copy(reading('gone-before', 'p1')), 'gone-before');
        atMainClock = () => unawaited(
              mainServerDb.deleteResource(
                fhir.R4ResourceType.Observation,
                'gone-meanwhile',
              ),
            );
        final meanwhile = await up(
          token,
          copy(reading('gone-meanwhile', 'p1')),
          'gone-meanwhile',
        );
        expect(atMainClock, isNull);
        String shape(String answer) => answer.replaceAll(
              RegExp('"(versionId|sentAs)","valueString":"[^"]*"'),
              '"V"',
            );
        expect(shape(meanwhile), shape(before));
      });

      // Review 2026-12-31: written with no guard, it was replaced whole,
      // by a version dated 2001, with nothing merged or listed.
      test(
          "a patient's app, of another patient's record moved to its own "
          'patient while it sends: read and settled again, not written '
          'over', () async {
        for (final id in ['p1', 'p2']) {
          await mainServerDb.saveResource(
            fhir.Resource.fromJson({'resourceType': 'Patient', 'id': id}),
          );
        }
        final token = 'Bearer ${await issueTestToken(
          mainServerDb,
          username: 'patient-app',
          role: 'patient',
          scopes: ['patient/Observation.cruds', 'patient/Patient.crus'],
          patientId: 'p1',
        )}';
        Map<String, dynamic> reading(String patient, String value) => {
              'resourceType': 'Observation',
              'id': 'obs-moved',
              'status': 'final',
              'code': {'text': 'Weight'},
              'subject': {'reference': 'Patient/$patient'},
              'valueString': value,
            };
        await mainServerDb.saveResource(
          fhir.Resource.fromJson(reading('p2', 'as first held')),
        );
        atMainClock = () => unawaited(
              mainServerDb.saveResource(
                fhir.Resource.fromJson(reading('p1', 'moved meanwhile')),
              ),
            );
        final answer = await up(
          token,
          copy(reading('p1', 'sent'), at: DateTime.utc(2001)),
          'obs-moved',
        );
        expect(atMainClock, isNull);
        expect(answer, startsWith('200 '));
        expect(
          (await mainServerDb.getResource(
            fhir.R4ResourceType.Observation,
            'obs-moved',
          ))!
              .toJson()['valueString'],
          'moved meanwhile',
        );
        expect(
          [
            for (final c in await mainServerDb.syncClashes())
              if (c.key == 'Observation/obs-moved') c.field,
          ],
          isNotEmpty,
        );
      });

      test(
          "a patient's app, of another patient's notes: a signed note, an "
          'amended one, one entered in error and a draft answer alike, '
          'and nothing is listed for review', () async {
        for (final id in ['p1', 'p2']) {
          await mainServerDb.saveResource(
            fhir.Resource.fromJson({'resourceType': 'Patient', 'id': id}),
          );
        }
        final token = 'Bearer ${await issueTestToken(
          mainServerDb,
          username: 'patient-app',
          role: 'patient',
          scopes: [
            'patient/Observation.cruds',
            'patient/Patient.crus',
            'patient/DocumentReference.cruds',
          ],
          patientId: 'p1',
        )}';
        Map<String, dynamic> note(
          String id,
          String docStatus,
          String words, {
          PhonePerson? signer,
          String? reason,
          String status = 'current',
        }) =>
            {
              ...shared(
                docStatus,
                words,
                signer: signer,
                reason: reason,
                status: status,
              ),
              'id': id,
              'subject': {'reference': 'Patient/p2'},
            };
        // A write of another patient's record is refused in other words
        // than one of a record not held, as a PUT is (a PUT of an id not
        // held creates it: utils/patient_scope.dart). Beyond held or not,
        // the answer says nothing of the note; a delete answers as for a
        // note not held.
        List<Map<String, dynamic>> draftOf(String id) =>
            [note(id, 'preliminary', 'Draft words')];
        final draft = await answers(token, draftOf, 'draft-held', held: true);
        final absent =
            await answers(token, draftOf, 'draft-absent', held: false);
        expect(draft['a delete'], absent['a delete']);
        for (final (what, make) in <(
          String,
          List<Map<String, dynamic>> Function(String),
        )>[
          (
            'a signed note',
            (id) => [
                  note(id, 'preliminary', 'D0'),
                  note(id, 'final', 'Signed words', signer: _amina),
                ],
          ),
          (
            'an amended note',
            (id) => [
                  note(id, 'final', 'Signed words', signer: _amina),
                  note(
                    id,
                    'amended',
                    'Amended words',
                    signer: _amina,
                    reason: 'typo',
                  ),
                ],
          ),
          (
            'a note entered in error',
            (id) => [
                  note(id, 'final', 'Signed words', signer: _amina),
                  note(
                    id,
                    'final',
                    'Signed words',
                    signer: _amina,
                    reason: 'wrong patient',
                    status: 'entered-in-error',
                  ),
                ],
          ),
        ]) {
          expect(
            await answers(
              token,
              make,
              '${what.replaceAll(' ', '-')}-held',
              held: true,
            ),
            draft,
            reason: what,
          );
        }
      });
    });

    test(
        "a clerk's own staff record, made on a shared phone by the "
        'administrator, comes down to that phone once she put her id on '
        'it from another phone', () async {
      const rita = PhonePerson(
        id: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-777777777777',
        name: 'Rita Clerk',
      );
      final ritaId = rita.id.substring(9);
      final shared = await newPhone([_akello, rita]);
      await enrol(shared, approved: [_akello], role: 'admin');
      await approve(shared, rita, role: 'registration');
      await staff(shared, _akello);
      await saveOn(shared, _akello, {
        'resourceType': 'Practitioner',
        'id': ritaId,
        'name': [
          {'text': 'Rita, made by the administrator'},
        ],
      });
      final up = await syncNow(shared, people: [_akello]);
      expect(up.error, isNull);
      expect(up.report.waiting, isEmpty);
      final own = await newPhone([rita]);
      await enrol(own, role: 'registration', saysYes: true);
      await staff(own, rita);
      await clean(own, 'her id put on it');
      for (var i = 0; i < 2; i++) {
        final j = await syncNow(shared, people: [rita]);
        expect(j.error, isNull);
        expect(j.report.failures, isEmpty);
        expect(j.report.retryLater, isEmpty, reason: 'sync ${i + 1}');
      }
      final here = (await shared.db.getResource(
        fhir.R4ResourceType.Practitioner,
        ritaId,
      ))!
          .toJson();
      expect(((here['identifier'] as List).single as Map)['value'], rita.id);
    });

    test(
        "an administrator's withdrawal of a draft, made on a phone from "
        "an older version, stands over the author's later edit", () async {
      final ps = await threePhones();
      final d = await newPhone([_akello]);
      await enrol(d, role: 'admin');
      await staff(d, _akello);
      await clean(d, 'draft to d');
      await saveOn(ps['a']!, _amina, shared('preliminary', 'W2'));
      await clean(ps['a']!, 'edited');
      await saveOn(
        d,
        _akello,
        shared(
          'entered-in-error',
          'W1',
          reason: 'wrong patient',
          status: 'entered-in-error',
        ),
      );
      await clean(d, 'withdrawn');
      await endsAs({...ps, 'd': d}, 'withdrawn W1', kept: ['preliminary W2']);
    });

    test(
        'a save that lost to a withdrawn draft does not make the draft a '
        'signed note: its author still labels it', () async {
      final ps = await threePhones();
      final withdrawn = shared(
        'entered-in-error',
        'W1',
        reason: 'wrong patient',
        status: 'entered-in-error',
      );
      await saveOn(ps['a']!, _amina, withdrawn);
      await clean(ps['a']!, 'withdrawn');
      await saveOn(ps['b']!, _okot, shared('final', 'W1', signer: _okot));
      await clean(ps['b']!, 'signed, and lost');
      await clean(ps['a']!, 'nothing to take');
      await saveOn(ps['a']!, _amina, {
        ...withdrawn,
        'meta': {
          'tag': [
            {'system': 'http://example.org/tags', 'code': 'reviewed'},
          ],
        },
      });
      await endsAs(ps, 'withdrawn W1', kept: ['final W1']);
      final held = await mainServerDb.getResource(
        fhir.R4ResourceType.DocumentReference,
        'sh',
      );
      expect(held!.meta?.tag?.single.code?.valueString, 'reviewed');
    });

    test(
        'the id of a deleted draft is its author\'s to use again, whatever '
        'a save that lost to the delete named as its authors', () async {
      final ps = await threePhones();
      await saveOn(ps['b']!, _okot, {
        ...shared('preliminary', 'W2'),
        'author': [
          {'reference': 'Practitioner/$_okotId'},
        ],
      });
      await deleteOn(ps['a']!, _amina);
      await clean(ps['a']!, 'deleted');
      await clean(ps['b']!, 'edit lost');
      await clean(ps['a']!, 'nothing to take');
      await saveOn(ps['a']!, _amina, shared('preliminary', 'W3'));
      await endsAs(ps, 'preliminary W3', kept: ['preliminary W2']);
    });

    group('a save that was never its sender\'s to make still waits', () {
      // Akello, on a fourth phone, is not one of the note's authors.
      Future<_Phone> akellos(Map<String, _Phone> ps) async {
        final d = await newPhone([_akello]);
        await enrol(d);
        await staff(d, _akello);
        await clean(d, 'setup d');
        expect(await heldBy(d.db), isNotNull);
        return d;
      }

      test('with nothing changed above', () async {
        final ps = await threePhones();
        final d = await akellos(ps);
        await saveOn(d, _akello, shared('preliminary', 'Wd'));
        final j = await syncNow(d);
        expect(j.report.waiting.single, contains('only by its author'));
        expect(await heldBy(mainServerDb), 'preliminary W1');
        expect(await keptAbove(), isNot(contains('preliminary Wd')));
      });

      // Review 2026-12-30: made from the version that still named him,
      // it was taken once the draft was deleted.
      test(
          'signed by an author the other author had taken off the draft, '
          'which she then deleted', () async {
        final ps = await threePhones();
        await saveOn(ps['a']!, _amina, {
          ...shared('preliminary', 'W2'),
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
          ],
        });
        await clean(ps['a']!, 'Okot taken off');
        await deleteOn(ps['a']!, _amina);
        await clean(ps['a']!, 'deleted');
        await saveOn(ps['b']!, _okot, shared('final', 'Wk', signer: _okot));
        final j = await syncNow(ps['b']!);
        expect(
            j.report.waiting.single, contains("only by that draft's author"));
        expect(await heldBy(mainServerDb), isNull);
        expect(await keptAbove(), isNot(contains('final Wk')));
      });

      test('deleted by an author the other author had taken off the draft',
          () async {
        final ps = await threePhones();
        await saveOn(ps['b']!, _okot, {
          ...shared('preliminary', 'W2'),
          'author': [
            {'reference': 'Practitioner/$_okotId'},
          ],
        });
        await clean(ps['b']!, 'Amina taken off');
        await deleteOn(ps['a']!, _amina);
        final j = await syncNow(ps['a']!);
        expect(j.report.waiting.single, contains('deleted only by its author'));
        expect(await heldBy(mainServerDb), 'preliminary W2');
      });

      test('deleted by someone made its author only after they deleted it',
          () async {
        final ps = await threePhones();
        final d = await akellos(ps);
        await saveOn(ps['a']!, _amina, {
          ...shared('preliminary', 'W2'),
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
            {'reference': 'Practitioner/$_okotId'},
            {'reference': 'Practitioner/$_akelloId'},
          ],
        });
        await clean(ps['a']!, 'Akello made an author');
        await deleteOn(d, _akello);
        final j = await syncNow(d);
        expect(j.report.waiting.single, contains('deleted only by its author'));
        expect(await heldBy(mainServerDb), 'preliminary W2');
      });

      // Review 2026-12-30: with the version it was made from as the only
      // one asked about, this was taken, and the draft he was taken off
      // stood signed in his name.
      test('signed by an author the other author had taken off the draft',
          () async {
        final ps = await threePhones();
        await saveOn(ps['a']!, _amina, {
          ...shared('preliminary', 'W2'),
          'author': [
            {'reference': 'Practitioner/$_aminaId'},
          ],
        });
        await clean(ps['a']!, 'Okot taken off');
        await saveOn(ps['b']!, _okot, shared('final', 'Wk', signer: _okot));
        final j = await syncNow(ps['b']!);
        expect(j.report.waiting.single, contains('only by its writer'));
        expect(await heldBy(mainServerDb), 'preliminary W2');
        expect(await keptAbove(), isNot(contains('final Wk')));
      });

      test('with the note signed above meanwhile', () async {
        final ps = await threePhones();
        final d = await akellos(ps);
        await saveOn(d, _akello, shared('preliminary', 'Wd'));
        await saveOn(ps['a']!, _amina, shared('final', 'W1', signer: _amina));
        await clean(ps['a']!, 'signature up');
        final j = await syncNow(d);
        expect(j.report.waiting.single, contains('only by its author'));
        expect(await heldBy(mainServerDb), 'final W1');
        // Not kept in the note's history either: it was no save of the
        // note's by anyone who could make one.
        expect(await keptAbove(), isNot(contains('preliminary Wd')));
      });
    });
  });
}

/// Calls [onSignIn] at each sign-in (a post to the token endpoint)
/// through it; with [dropExpiresIn], takes `expires_in` out of the reply.
class _Counting extends http.BaseClient {
  _Counting(this.inner, this.onSignIn, {this.dropExpiresIn = false});
  final http.Client inner;
  final void Function() onSignIn;
  final bool dropExpiresIn;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final signIn =
        request.method == 'POST' && request.url.path.endsWith('/auth/token');
    if (signIn) onSignIn();
    final reply = await inner.send(request);
    if (!signIn || !dropExpiresIn || reply.statusCode != 200) return reply;
    final body = jsonDecode(await reply.stream.bytesToString())
        as Map<String, dynamic>
      ..remove('expires_in');
    return http.StreamedResponse(
      Stream.value(utf8.encode(jsonEncode(body))),
      200,
      headers: reply.headers,
    );
  }

  @override
  void close() => inner.close();
}

/// Hands each reply's body to [onReply], then passes the reply on.
class _Watching extends http.BaseClient {
  _Watching(this.inner, this.onReply);
  final http.Client inner;
  final void Function(http.BaseRequest request, String body) onReply;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final reply = await inner.send(request);
    final body = await reply.stream.toBytes();
    onReply(request, utf8.decode(body, allowMalformed: true));
    return http.StreamedResponse(
      Stream.value(body),
      reply.statusCode,
      headers: reply.headers,
    );
  }

  @override
  void close() => inner.close();
}

/// Runs [before] ahead of each request sent through it.
class _BeforeEach extends http.BaseClient {
  _BeforeEach(this.inner, this.before);
  final http.Client inner;
  final Future<void> Function(http.BaseRequest request) before;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await before(request);
    return inner.send(request);
  }

  @override
  void close() => inner.close();
}
