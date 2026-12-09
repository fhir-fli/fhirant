import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

import 'test_helpers.dart';

/// Phones that keep the main server's records sync with it (Scarab
/// SYNC-PLAN.md): a main server over HTTPS with its own certificate, pinned,
/// and two phones, each a fhirant store with no port open, signed in at the
/// main server as themselves and registered there as devices.

/// One phone: its store, its in-process request handling and its sync.
class _Phone {
  _Phone(this.db, this.server, this.sync);
  final FhirAntDb db;
  final FhirAntServer server;
  final MainServerSync sync;
}

void main() {
  late FhirAntDb mainServerDb;
  late FhirAntServer mainServer;
  late String mainServerBase;
  late String mainServerCertificate;
  late http.Client toMainServer;
  late String mainServerAdmin;
  final phones = <_Phone>[];

  setUp(() async {
    mainServerDb = FhirAntDb(NativeDatabase.memory());
    await mainServerDb.initialize();
    mainServer = FhirAntServer(
      mainServerDb,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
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

  Future<_Phone> newPhone() async {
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
        router: server.createRouter().call,
        localBase: Uri.parse('http://127.0.0.1'),
      ),
    );
    phones.add(phone);
    return phone;
  }

  /// Registers [phone] at the main server as a device with [scopes].
  Future<void> register(
    _Phone phone, {
    List<String> scopes = MainServerSync.scopes,
  }) async {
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
        'system_scopes': scopes,
        'device': true,
      }),
    );
    expect(r.statusCode, 201, reason: r.body);
  }

  /// Runs one sync of [phone] with the main server to its end.
  Future<SyncJob> syncNow(_Phone phone) async {
    final job = await phone.sync.start(
      mainServer: mainServerBase,
      certificate: mainServerCertificate,
    );
    expect(job, isNotNull);
    await job!.done;
    return job;
  }

  Future<void> save(FhirAntDb db, Map<String, dynamic> fields) async {
    // Saves a few milliseconds apart, so "later" is unambiguous.
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await db.saveResource(
      fhir.Patient.fromJson({'resourceType': 'Patient', ...fields}),
    );
  }

  Future<Map<String, dynamic>?> read(FhirAntDb db, String id) async =>
      (await db.getResource(fhir.R4ResourceType.Patient, id))?.toJson();

  test(
      'a record saved on one phone reaches the main server and the other phone',
      () async {
    final a = await newPhone();
    final b = await newPhone();
    await register(a);
    await register(b);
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

  test('two phones changing different fields of one record keep both',
      () async {
    final a = await newPhone();
    final b = await newPhone();
    await register(a);
    await register(b);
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
    await save(b.db, {
      'id': 'p1',
      'gender': 'female',
      'address': [
        {'city': 'Gulu'},
      ],
    });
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

  test('the same field changed on two phones: the later save is kept',
      () async {
    final a = await newPhone();
    final b = await newPhone();
    await register(a);
    await register(b);
    await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
    await syncNow(a);
    await syncNow(b);
    await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'});
    await save(b.db, {'id': 'p1', 'birthDate': '1992-02-02'});
    // A syncs first, B's later save still wins.
    await syncNow(a);
    final job = await syncNow(b);
    expect(job.report.conflicts, isNotEmpty);
    await syncNow(a);
    for (final db in [mainServerDb, a.db, b.db]) {
      expect((await read(db, 'p1'))!['birthDate'], '1992-02-02');
    }
  });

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
      final b = await newPhone();
      await register(a);
      await register(b);
      await save(a.db, {'id': 'p1', 'birthDate': '1990-01-01'});
      await syncNow(a);
      await syncNow(b);
      await save(a.db, {'id': 'p1', 'birthDate': '1991-01-01'});
      await save(b.db, {'id': 'p1', 'birthDate': '1992-02-02'});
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
    await register(a);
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
    await register(a);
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
    await register(a);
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
    final b = await newPhone();
    await register(a);
    await register(b);
    Future<void> saveOrder(FhirAntDb db, Map<String, dynamic> fields) async {
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await db.saveResource(
        fhir.MedicationRequest.fromJson({
          'resourceType': 'MedicationRequest',
          'id': 'm1',
          'status': 'active',
          'intent': 'order',
          'subject': {'reference': 'Patient/p1'},
          ...fields,
        }),
      );
    }

    const amoxicillin = {'text': 'amoxicillin 500 mg capsule'};
    const once = [
      {'text': '1 capsule three times a day'},
    ];
    await saveOrder(a.db, {
      'medicationCodeableConcept': amoxicillin,
      'dosageInstruction': once,
    });
    await syncNow(a);
    await syncNow(b);
    await saveOrder(a.db, {
      'medicationCodeableConcept': {'text': 'azithromycin 250 mg tablet'},
      'dosageInstruction': once,
    });
    await saveOrder(b.db, {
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
      a.sync.start(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
      ),
      throwsA(isA<DeviceSignInFailure>()),
    );
  });

  test('a phone registered only to send its access log reads no records',
      () async {
    final a = await newPhone();
    await register(a, scopes: const [auditForwardScope]);
    await save(mainServerDb, {'id': 'p1'});
    // Stopped at the sign-in, before any sync starts, saying what the
    // main server's administrator changes.
    await expectLater(
      a.sync.start(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
      ),
      throwsA(
        isA<DeviceSignInFailure>().having(
          (e) => e.message,
          'message',
          contains("Keeps this server's records"),
        ),
      ),
    );
    expect(await read(a.db, 'p1'), isNull);
    expect(a.sync.jobs.current, isNull);
  });

  test('only an https main server', () async {
    final a = await newPhone();
    await expectLater(
      a.sync.start(mainServer: 'http://127.0.0.1:${mainServer.port}'),
      throwsArgumentError,
    );
  });
}
