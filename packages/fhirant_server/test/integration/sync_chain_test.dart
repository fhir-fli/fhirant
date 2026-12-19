@Timeout(Duration(minutes: 4))
library;

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show TlsIdentity, certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'test_helpers.dart';

/// The whole sync chain (Grey 2026-12-15): phones below one ground server,
/// the ground server below one cloud server. At each level the lower side
/// sends up what it saved, the level above settles any clash, and the
/// result comes back down. Three fhirant stores over HTTPS with their own
/// pinned certificates, two phones with no port open.

/// An HTTP client that runs its phone's [_Phone.beforeDown] once, just
/// before the first `$sync-down` it sends: a save made on the phone between
/// the two halves of a sync.
class _Hooked extends http.BaseClient {
  _Hooked(this._inner, this._phone);
  final http.Client _inner;
  final _Phone _phone;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final hook = _phone.beforeDown;
    if (hook != null && request.url.path.endsWith(r'$sync-down')) {
      _phone.beforeDown = null;
      await hook();
    }
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}

class _Phone {
  _Phone(this.name, this.db, this.person);
  final String name;
  final FhirAntDb db;

  /// The one person on it; its saves are theirs.
  final PhonePerson person;
  late final MainServerSync sync;
  Future<void> Function()? beforeDown;
}

void main() {
  late FhirAntDb cloudDb;
  late FhirAntServer cloud;
  late TlsIdentity cloudTls;
  late String cloudBase;
  late String cloudCertificate;
  late int cloudPort;
  late String cloudAdmin;
  late FhirAntDb groundDb;
  late FhirAntServer ground;
  late String groundBase;
  late String groundCertificate;
  late String groundAdmin;
  final phones = <_Phone>[];

  String fingerprint(TlsIdentity tls) => sha256
      .convert(certificateDer(tls.certificatePem))
      .bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join(':');

  Future<void> startCloud([int port = 0]) async {
    cloud = FhirAntServer(
      cloudDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
    );
    await cloud.startHttps(
      port,
      cloudTls.privateKeyPem,
      cloudTls.certificatePem,
    );
    cloudPort = cloud.port!;
    cloudBase = 'https://127.0.0.1:$cloudPort';
    cloud.baseUrl = cloudBase;
  }

  Future<void> registerAt(
    String base,
    String certificate,
    String admin,
    FhirAntDb lower,
    String name, {
    List<String> scopes = const [auditForwardScope, deviceRecordsScope],
  }) async {
    final identity = await DeviceIdentity.load(lower);
    final client = AuditForwarder.pinnedClient(certificate);
    try {
      final r = await client.put(
        Uri.parse(
          '$base/admin/clients/${Uri.encodeComponent(identity.clientId)}',
        ),
        headers: {
          'Authorization': 'Bearer $admin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'name': name,
          'jwks': identity.publicJwks,
          'system_scopes': scopes,
          'device': true,
          'audit_forwarder': true,
        }),
      );
      expect(r.statusCode, anyOf(200, 201), reason: r.body);
    } finally {
      client.close();
    }
  }

  setUp(() async {
    cloudDb = FhirAntDb(NativeDatabase.memory());
    await cloudDb.initialize();
    cloudTls = generateTlsIdentity();
    cloudCertificate = fingerprint(cloudTls);
    await startCloud();
    cloudAdmin = await issueTestToken(
      cloudDb,
      username: 'cloud-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );

    groundDb = FhirAntDb(NativeDatabase.memory());
    await groundDb.initialize();
    await groundDb.setAuditForwardingReceiver(
      cloudBase,
      certificate: cloudCertificate,
    );
    ground = FhirAntServer(
      groundDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
      // The tests run the upload themselves.
      uploadEvery: const Duration(hours: 1),
    );
    final groundTls = generateTlsIdentity();
    groundCertificate = fingerprint(groundTls);
    await ground.startHttps(
      0,
      groundTls.privateKeyPem,
      groundTls.certificatePem,
    );
    groundBase = 'https://127.0.0.1:${ground.port}';
    ground.baseUrl = groundBase;
    await ground.recordsUpload.idle;
    groundAdmin = await issueTestToken(
      groundDb,
      username: 'ground-admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
    await registerAt(
      cloudBase,
      cloudCertificate,
      cloudAdmin,
      groundDb,
      'Ground server',
    );
  });

  tearDown(() async {
    for (final p in phones) {
      await p.db.close();
    }
    phones.clear();
    await ground.stop();
    await cloud.stop();
    await groundDb.close();
    await cloudDb.close();
  });

  Future<SyncJob?> startPhone(_Phone phone) => phone.sync.startAsPeople(
        mainServer: groundBase,
        certificate: groundCertificate,
        people: [phone.person],
      );

  Future<_Phone> newPhone(String name) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    final n = (phones.length + 1).toString().padLeft(12, '0');
    final phone = _Phone(
      name,
      db,
      PhonePerson(
        id: 'urn:uuid:00000000-0000-4000-8000-$n',
        name: 'Person on $name',
      ),
    );
    phone.sync = MainServerSync(
      db,
      router: server.createRouter().call,
      localBase: Uri.parse('http://127.0.0.1'),
      client: (certificate) =>
          _Hooked(AuditForwarder.pinnedClient(certificate), phone),
    );
    phones.add(phone);
    // As the QR code registers a phone: for its access log alone. Its
    // records go up as the person on it, once the ground server's
    // administrator approves them.
    await registerAt(
      groundBase,
      groundCertificate,
      groundAdmin,
      db,
      name,
      scopes: const [auditForwardScope],
    );
    await expectLater(
      startPhone(phone),
      throwsA(isA<PersonSignInFailure>()),
    );
    final client = AuditForwarder.pinnedClient(groundCertificate);
    try {
      final r = await client.post(
        Uri.parse('$groundBase/admin/phone-people/approve'),
        headers: {
          'Authorization': 'Bearer $groundAdmin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'person_id': phone.person.id,
          'client_id': (await DeviceIdentity.load(db)).clientId,
        }),
      );
      expect(r.statusCode, 200, reason: r.body);
    } finally {
      client.close();
    }
    return phone;
  }

  /// One sync of [phone] with the ground server, to its end.
  Future<SyncJob> syncPhone(_Phone phone) async {
    final job = await startPhone(phone);
    expect(job, isNotNull);
    await job!.done;
    expect(job.error, isNull, reason: '${phone.name}: ${job.error}');
    expect(job.report.failures, isEmpty, reason: phone.name);
    return job;
  }

  /// One sync of the ground server with the cloud server, as its automatic
  /// upload runs it; returns its error, null when it went through.
  Future<String?> syncGround() async {
    final r = await ground.recordsUpload.run();
    return r.error;
  }

  /// Saves on [db]: on a phone, as the person on it (the phone's screens
  /// save so); on a server, as the server itself.
  Future<void> save(FhirAntDb db, Map<String, dynamic> json) async {
    // Saves a few milliseconds apart, so "later" is unambiguous.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    Future<void> write() => db.saveResource(fhir.Resource.fromJson(json));
    final on = phones.where((p) => identical(p.db, db));
    if (on.isEmpty) {
      await write();
    } else {
      await runZoned(
        write,
        zoneValues: {savedByZoneKey: on.single.person.id},
      );
    }
  }

  Future<void> savePatient(FhirAntDb db, Map<String, dynamic> fields) =>
      save(db, {'resourceType': 'Patient', 'id': 'p1', ...fields});

  Future<Map<String, dynamic>?> patient(FhirAntDb db) async =>
      (await db.getResource(fhir.R4ResourceType.Patient, 'p1'))?.toJson();

  Future<List<Object?>> historyOf(FhirAntDb db, String field) async => [
        for (final v in await db.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'p1',
        ))
          v.toJson()[field],
      ];

  /// Every store: the cloud, the ground and each phone.
  List<FhirAntDb> everyStore() =>
      [cloudDb, groundDb, for (final p in phones) p.db];

  test(
      'a record saved on a phone reaches the ground, the cloud and the '
      'other phone', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await syncPhone(b);
    for (final db in everyStore()) {
      expect((await patient(db))?['gender'], 'female');
    }
  });

  test(
      'different fields changed on two phones and the cloud: all kept '
      'everywhere', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    // Offline from each other: a nurse the phone number on A, a clerk the
    // address on B, a consultant the birth date on the cloud.
    await savePatient(a.db, {
      'gender': 'female',
      'telecom': [
        {'system': 'phone', 'value': '0772 000 111'},
      ],
    });
    await savePatient(b.db, {
      'gender': 'female',
      'address': [
        {'city': 'Gulu'},
      ],
    });
    await savePatient(cloudDb, {'gender': 'female', 'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    await syncPhone(b);
    for (final db in everyStore()) {
      final p = (await patient(db))!;
      expect(p['telecom'], [
        {'system': 'phone', 'value': '0772 000 111'},
      ]);
      expect(p['address'], [
        {'city': 'Gulu'},
      ]);
      expect(p['birthDate'], '1990-01-01');
    }
  });

  for (final cloudLater in [true, false]) {
    test(
        'the same field on a phone and on the cloud, the '
        '${cloudLater ? 'cloud' : 'phone'} saving later: the later save '
        'everywhere, the other in the cloud history', () async {
      final a = await newPhone('A');
      await savePatient(a.db, {'birthDate': '1990-01-01'});
      await syncPhone(a);
      expect(await syncGround(), isNull);
      if (cloudLater) {
        await savePatient(a.db, {'birthDate': '1991-01-01'});
        await savePatient(cloudDb, {'birthDate': '1992-02-02'});
      } else {
        await savePatient(cloudDb, {'birthDate': '1992-02-02'});
        await savePatient(a.db, {'birthDate': '1991-01-01'});
      }
      // The phone reaches the ground first: the ground takes its value,
      // then the cloud settles.
      await syncPhone(a);
      expect((await patient(groundDb))!['birthDate'], '1991-01-01');
      expect(await syncGround(), isNull);
      await syncPhone(a);
      final kept = cloudLater ? '1992-02-02' : '1991-01-01';
      for (final db in everyStore()) {
        expect((await patient(db))!['birthDate'], kept);
      }
      expect(await historyOf(cloudDb, 'birthDate'), contains('1991-01-01'));
      expect(await historyOf(cloudDb, 'birthDate'), contains('1992-02-02'));
    });
  }

  test(
      'the same field on two phones: the later save wins at the ground and '
      'at the cloud, whichever phone syncs first', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    await savePatient(a.db, {'birthDate': '1991-01-01'});
    await savePatient(b.db, {'birthDate': '1992-02-02'});
    // The later phone first, then the earlier: the ground keeps the later.
    await syncPhone(b);
    final job = await syncPhone(a);
    expect(job.report.conflicts, isNotEmpty);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    await syncPhone(b);
    for (final db in everyStore()) {
      expect((await patient(db))!['birthDate'], '1992-02-02');
    }
    // The value that lost is in the history above each phone.
    expect(await historyOf(groundDb, 'birthDate'), contains('1991-01-01'));
    expect(await historyOf(cloudDb, 'birthDate'), contains('1991-01-01'));
  });

  test(
      'a record decided whole: the save that lost is still in the history '
      'at the ground and the cloud', () async {
    // Every type but Patient, Practitioner, Organization and Location is
    // decided whole (decide.dart fieldByFieldTypes): the later save keeps
    // its whole record, and the earlier one goes into the history first
    // (decide.dart, HIPAA risk R18).
    final a = await newPhone('A');
    final b = await newPhone('B');
    Future<void> saveCondition(FhirAntDb db, String status) => save(db, {
          'resourceType': 'Condition',
          'id': 'c1',
          'subject': {'reference': 'Patient/p1'},
          'clinicalStatus': {
            'coding': [
              {
                'system':
                    'http://terminology.hl7.org/CodeSystem/condition-clinical',
                'code': status,
              },
            ],
          },
          'note': [
            {'text': 'saved on ${identical(db, a.db) ? 'A' : 'B'}'},
          ],
        });
    Future<List<String>> statuses(FhirAntDb db) async => [
          for (final v in await db.getResourceHistory(
            fhir.R4ResourceType.Condition,
            'c1',
          ))
            jsonEncode(v.toJson()['note']),
        ];
    await saveCondition(a.db, 'active');
    await syncPhone(a);
    await syncPhone(b);
    await saveCondition(a.db, 'remission');
    await saveCondition(b.db, 'resolved');
    // The later save syncs first; the earlier one then loses whole.
    await syncPhone(b);
    final job = await syncPhone(a);
    expect(job.report.conflicts, isNotEmpty);
    expect(await syncGround(), isNull);
    for (final db in [groundDb, cloudDb]) {
      final c =
          (await db.getResource(fhir.R4ResourceType.Condition, 'c1'))!.toJson();
      expect(
        (c['clinicalStatus'] as Map)['coding'],
        [
          {
            'system':
                'http://terminology.hl7.org/CodeSystem/condition-clinical',
            'code': 'resolved',
          },
        ],
      );
      // A's losing save, whole, is a version there.
      final history = await db.getResourceHistory(
        fhir.R4ResourceType.Condition,
        'c1',
      );
      expect(
        history.map((v) => jsonEncode(v.toJson()['clinicalStatus'])),
        contains(contains('remission')),
        reason: identical(db, groundDb) ? 'ground' : 'cloud',
      );
      expect(await statuses(db), contains(contains('saved on A')));
    }
  });

  test(
      'a field the cloud settled: its time reaches the ground, so an older '
      'save from a phone loses there too', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    // B saves first, offline; the consultant later, on the cloud.
    await savePatient(b.db, {'birthDate': '1991-01-01'});
    await savePatient(cloudDb, {'birthDate': '1992-02-02'});
    expect(await syncGround(), isNull);
    expect((await patient(groundDb))!['birthDate'], '1992-02-02');
    // B's older save reaches the ground only now: the ground holds the
    // consultant's time, and keeps the consultant's value.
    await syncPhone(b);
    expect((await patient(groundDb))!['birthDate'], '1992-02-02');
    expect((await patient(b.db))!['birthDate'], '1992-02-02');
  });

  test(
      'an order changed on a phone and on the cloud: the later whole order '
      'everywhere, never a mix', () async {
    final a = await newPhone('A');
    Future<void> saveOrder(FhirAntDb db, Map<String, dynamic> fields) => save(
          db,
          {
            'resourceType': 'MedicationRequest',
            'id': 'm1',
            'status': 'active',
            'intent': 'order',
            'subject': {'reference': 'Patient/p1'},
            ...fields,
          },
        );
    const amoxicillin = {'text': 'amoxicillin 500 mg capsule'};
    const azithromycin = {'text': 'azithromycin 250 mg tablet'};
    const once = [
      {'text': '1 capsule three times a day'},
    ];
    const twice = [
      {'text': '2 capsules three times a day'},
    ];
    await saveOrder(a.db, {
      'medicationCodeableConcept': amoxicillin,
      'dosageInstruction': once,
    });
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await saveOrder(cloudDb, {
      'medicationCodeableConcept': azithromycin,
      'dosageInstruction': once,
    });
    await saveOrder(a.db, {
      'medicationCodeableConcept': amoxicillin,
      'dosageInstruction': twice,
    });
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    for (final db in everyStore()) {
      final m =
          (await db.getResource(fhir.R4ResourceType.MedicationRequest, 'm1'))!
              .toJson();
      expect(m['medicationCodeableConcept'], amoxicillin);
      expect(m['dosageInstruction'], twice);
    }
  });

  test(
      'a delete on a phone later than an edit on the cloud: deleted '
      'everywhere', () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await savePatient(cloudDb, {'gender': 'male'});
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await runZoned(
      () => a.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
      zoneValues: {savedByZoneKey: a.person.id},
    );
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    for (final db in everyStore()) {
      expect(await patient(db), isNull);
    }
  });

  test(
      'an edit on the cloud later than a delete on a phone: kept '
      'everywhere', () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await runZoned(
      () => a.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
      zoneValues: {savedByZoneKey: a.person.id},
    );
    await savePatient(cloudDb, {'gender': 'male'});
    await syncPhone(a);
    expect(await patient(groundDb), isNull);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    for (final db in everyStore()) {
      expect((await patient(db))?['gender'], 'male');
    }
  });

  test(
      'the cloud out of reach: the ground keeps settling for its phones, and '
      'the cloud settles once it is back', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    await savePatient(a.db, {'birthDate': '1991-01-01'});
    // The consultant's later save, then the cloud goes away.
    await savePatient(cloudDb, {'birthDate': '1992-02-02'});
    await cloud.stop();
    await syncPhone(a);
    await syncPhone(b);
    expect((await patient(b.db))!['birthDate'], '1991-01-01');
    expect(await syncGround(), contains('Could not reach'));
    await startCloud(cloudPort);
    expect(await syncGround(), isNull);
    expect((await patient(groundDb))!['birthDate'], '1992-02-02');
    await syncPhone(a);
    await syncPhone(b);
    for (final db in everyStore()) {
      expect((await patient(db))!['birthDate'], '1992-02-02');
    }
  });

  test('a phone that saves during its own sync loses nothing', () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    await savePatient(a.db, {'gender': 'male'});
    // Between the phone's upload and its download, another save there.
    a.beforeDown = () => savePatient(a.db, {
          'gender': 'male',
          'birthDate': '1990-01-01',
        });
    final first = await syncPhone(a);
    expect(first.report.retryLater, isNotEmpty);
    expect(await patient(a.db), {
      ...?await patient(a.db),
      'gender': 'male',
      'birthDate': '1990-01-01',
    });
    expect((await patient(groundDb))!['gender'], 'male');
    await syncPhone(a);
    for (final db in [groundDb, a.db]) {
      final p = (await patient(db))!;
      expect(p['gender'], 'male');
      expect(p['birthDate'], '1990-01-01');
    }
  });

  test(
      'a phone that saves a record again, unchanged, during its own sync '
      'still gets the change made above', () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    await savePatient(
      groundDb,
      {'gender': 'female', 'birthDate': '1990-01-01'},
    );
    // A later save of another record there, so the phone's next read of
    // the ground's history starts after the change to p1.
    await save(groundDb, {'resourceType': 'Patient', 'id': 'p2'});
    // The same content saved again on the phone just before the ground's
    // change comes down: the phone keeps its copy this time.
    a.beforeDown = () => savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    expect((await patient(a.db))!.containsKey('birthDate'), isFalse);
    await syncPhone(a);
    expect((await patient(a.db))!['birthDate'], '1990-01-01');
  });

  test('a second sync with nothing changed writes nothing at any level',
      () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    final again = await syncPhone(a);
    expect(again.report.writtenToPeer, 0);
    expect(again.report.writtenHere, 0);
    final groundVersions = (await historyOf(groundDb, 'gender')).length;
    final cloudVersions = (await historyOf(cloudDb, 'gender')).length;
    expect(await syncGround(), isNull);
    expect(await syncGround(), isNull);
    expect((await historyOf(groundDb, 'gender')).length, groundVersions);
    expect((await historyOf(cloudDb, 'gender')).length, cloudVersions);
  });

  test(
      'no record carries sync bookkeeping: what a clinician saved is what '
      'every store holds', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    await syncPhone(b);
    await savePatient(b.db, {'gender': 'male'});
    await syncPhone(b);
    expect(await syncGround(), isNull);
    await syncPhone(a);
    for (final db in everyStore()) {
      final p = (await patient(db))!;
      expect((p['meta'] as Map?)?['extension'], isNull);
      expect(p.keys.toSet(), {'resourceType', 'id', 'meta', 'gender'});
    }
  });
}
