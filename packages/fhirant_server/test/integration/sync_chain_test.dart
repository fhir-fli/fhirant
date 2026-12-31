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
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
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
/// the two halves of a sync. With [_Phone.failDown], it answers that
/// `$sync-down` 503 instead: the ground server out of reach between the
/// halves.
class _Hooked extends http.BaseClient {
  _Hooked(this._inner, this._phone);
  final http.Client _inner;
  final _Phone _phone;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_phone.failDown && request.url.path.endsWith(r'$sync-down')) {
      _phone.failDown = false;
      return http.StreamedResponse(Stream.value(utf8.encode('down')), 503);
    }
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

  /// Run once, just before the next history Bundle the phone's sync
  /// writes on the phone: after it read what the phone holds.
  Future<void> Function()? beforeWrite;
  bool failDown = false;
}

void main() {
  late FhirAntDb cloudDb;

  /// Run once, the next time the cloud's `$sync-up` reads its clock:
  /// after it read what the cloud holds, before it writes.
  void Function()? atCloudClock;

  /// How far the cloud's `$sync-up` clock runs behind (a test sets it).
  var cloudBehind = Duration.zero;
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
      syncClock: () {
        final hook = atCloudClock;
        atCloudClock = null;
        hook?.call();
        return DateTime.now().subtract(cloudBehind);
      },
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
    cloudDb = FhirAntDb(NativeDatabase.memory())..savesSaverInVersion = true;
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

    groundDb = FhirAntDb(NativeDatabase.memory())..savesSaverInVersion = true;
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
      uploadsByItself: false,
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

  /// A phone with one person on it, approved at the ground server as
  /// [role]. A phone that deletes a patient's record is an
  /// administrator's: a clinician deletes no Patient (auth/role_scopes.dart,
  /// Grey 2026-12-26).
  Future<_Phone> newPhone(String name, {String role = 'clinician'}) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    final router = server.createRouter().call;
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
      router: (request) async {
        final hook = phone.beforeWrite;
        if (hook != null && request.context[syncWrittenHookKey] != null) {
          phone.beforeWrite = null;
          await hook();
        }
        return router(request);
      },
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
          'role': role,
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

  /// [db]'s history of Patient/p1, oldest first, with its tombstone metas.
  Future<(List<SyncVersion>, Map<String, Map<String, dynamic>?>)> versionsOf(
    FhirAntDb db,
  ) async {
    final h = (await db.getHistory(fhir.R4ResourceType.Patient, 'p1'))
        .toList()
        .reversed;
    return (
      [
        for (final e in h)
          SyncVersion(
            e.versionId,
            e.lastUpdated,
            e.deleted ? null : e.resource!.toJson(),
          ),
      ],
      {
        for (final e in h)
          if (e.deleted) e.versionId: e.meta,
      },
    );
  }

  /// Each version of [db]'s Patient/p1 as one version is told from another
  /// across servers: its content and when it was first saved.
  Future<List<(String, int)>> idsOf(FhirAntDb db) async {
    final (vs, tombs) = await versionsOf(db);
    return [
      for (final v in vs)
        (
          contentHash(v.json),
          savedAtOf(v, v.json == null ? tombs[v.versionId] : v.json!['meta']),
        ),
    ];
  }

  /// The field times [db] works out for Patient/p1 from its own history.
  Future<RecordTimes> timesOf(FhirAntDb db) async {
    final (vs, tombs) = await versionsOf(db);
    return timesThrough(vs, tombstones: tombs).last;
  }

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

  // Grey 2026-12-19: both servers keep, on their history, when and by
  // whom each version was saved on the phone; the phones never carry it.
  test('the cloud keeps when and by whom a phone saved each version', () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    final savedAt = ((await patient(a.db))!['meta'] as Map)['lastUpdated'];
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await syncPhone(a);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await syncGround(), isNull);
    for (final db in [groundDb, cloudDb]) {
      final meta = (await patient(db))!['meta'] as Map<String, dynamic>;
      final ext = {
        for (final e in meta['extension'] as List? ?? const [])
          (e as Map)['url']: e['valueInstant'] ?? e['valueUri'],
      };
      expect(ext['${localSaveExtensionBase}saved-at'], savedAt);
      expect(ext['${localSaveExtensionBase}saved-by'], a.person.id);
      expect(meta['lastUpdated'], isNot(savedAt));
    }
  });

  group('who saved it, across both servers', () {
    const here = 'urn:uuid:00000000-0000-4000-8000-0000000000aa';
    Future<HistoryEntry> tombstone(FhirAntDb db) async =>
        (await db.getHistory(fhir.R4ResourceType.Patient, 'p1')).first;

    test('a phone\'s delete reaches the cloud with who deleted it', () async {
      final a = await newPhone('A', role: 'admin');
      await savePatient(a.db, {'gender': 'female'});
      await syncPhone(a);
      await runZoned(
        () => a.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
        zoneValues: {savedByZoneKey: a.person.id},
      );
      final deletedAt = (await tombstone(a.db)).lastUpdated;
      await syncPhone(a);
      expect(await syncGround(), isNull);
      for (final db in [groundDb, cloudDb]) {
        final t = await tombstone(db);
        expect(t.deleted, isTrue);
        final s = localSaveOf({'meta': t.meta})!;
        // To the millisecond a delete's time goes up in
        // (`UpVersion.deletedAt`).
        expect(
          DateTime.parse(s.savedAt),
          DateTime.fromMillisecondsSinceEpoch(
            deletedAt.millisecondsSinceEpoch,
            isUtc: true,
          ),
        );
        expect(s.savedBy, a.person.id);
      }
    });

    test('a save made on the main server reaches the cloud with its saver',
        () async {
      await runZoned(
        () => savePatient(groundDb, {'gender': 'female'}),
        zoneValues: {savedByZoneKey: here},
      );
      final savedAt =
          ((await patient(groundDb))!['meta'] as Map)['lastUpdated'];
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(await syncGround(), isNull);
      expect(
        localSaveOf(await patient(cloudDb)),
        (savedAt: savedAt, savedBy: here, clockAhead: false),
      );
    });

    test(
        "a consultant's save on the cloud reaches the main server with "
        'its saver and its time there', () async {
      await savePatient(cloudDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      await runZoned(
        () => savePatient(cloudDb, {'gender': 'female'}),
        zoneValues: {savedByZoneKey: here},
      );
      final savedAt = ((await patient(cloudDb))!['meta'] as Map)['lastUpdated'];
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(await syncGround(), isNull);
      expect(
        localSaveOf(await patient(groundDb)),
        (savedAt: savedAt, savedBy: here, clockAhead: false),
      );
    });

    test(
        'a delete made on the cloud reaches the main server with who '
        'deleted it', () async {
      await savePatient(cloudDb, {'gender': 'female'});
      expect(await syncGround(), isNull);
      await runZoned(
        () => cloudDb.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
        zoneValues: {savedByZoneKey: here},
      );
      expect(await syncGround(), isNull);
      final t = await tombstone(groundDb);
      expect(t.deleted, isTrue);
      expect(localSaveOf({'meta': t.meta})?.savedBy, here);
    });
  });

  test('the ground keeps when the cloud saved what comes down from it',
      () async {
    final a = await newPhone('A');
    await savePatient(a.db, {'gender': 'female'});
    await syncPhone(a);
    expect(await syncGround(), isNull);
    // Saved on the cloud itself, then deleted there.
    await savePatient(cloudDb, {'gender': 'male'});
    final savedAt = ((await patient(cloudDb))!['meta'] as Map)['lastUpdated'];
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await syncGround(), isNull);
    final onGround = (await patient(groundDb))!;
    expect(onGround['gender'], 'male');
    expect(
      localSaveOf(onGround)?.savedAt,
      savedAt,
    );
    expect((onGround['meta'] as Map)['lastUpdated'], isNot(savedAt));
    await cloudDb.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    final deletedAt =
        (await cloudDb.getHistory(fhir.R4ResourceType.Patient, 'p1'))
            .first
            .lastUpdated;
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(await syncGround(), isNull);
    final tomb =
        (await groundDb.getHistory(fhir.R4ResourceType.Patient, 'p1')).first;
    expect(tomb.deleted, isTrue);
    expect(
      DateTime.parse(localSaveOf({'meta': tomb.meta})!.savedAt),
      deletedAt,
    );
    // The phone takes the delete down with no extension.
    await syncPhone(a);
    expect(await patient(a.db), isNull);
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
    // Nothing was lost, so nothing waits for review.
    expect(await groundDb.syncClashes(), isEmpty);
    expect(await cloudDb.syncClashes(), isEmpty);
    // B's version as B sent it (the address, not the phone number A sent
    // first) is in both servers' history, as a copy; neither server's
    // record is one (Grey 2026-12-19: both servers keep every version).
    for (final db in [groundDb, cloudDb]) {
      final history = [
        for (final v in await db.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'p1',
        ))
          v.toJson(),
      ];
      final asSent = history.where(
        (v) => v['address'] != null && v['telecom'] == null,
      );
      expect(asSent, isNotEmpty);
      expect(asSent.every(isSentCopy), isTrue);
      expect(isSentCopy((await patient(db))!), isFalse);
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
      // The cloud settled it: the cloud keeps it for review, and so does
      // the ground, from the cloud's answer, with the person who saved the
      // value it sent.
      final atCloud = (await cloudDb.syncClashes()).single;
      expect(atCloud.key, 'Patient/p1');
      expect(atCloud.field, 'birthDate');
      expect(atCloud.keptFromBelow, !cloudLater);
      expect((atCloud.below, atCloud.above), ('"1991-01-01"', '"1992-02-02"'));
      expect(atCloud.settledAt, isNull);
      expect(atCloud.sentBy, isNotNull);
      final atGround = (await groundDb.syncClashes()).single;
      expect(atGround.settledAt, cloudBase);
      expect(atGround.keptFromBelow, !cloudLater);
      expect(
        (atGround.below, atGround.above),
        ('"1991-01-01"', '"1992-02-02"'),
      );
      expect(atGround.belowBy, 'Person on A');
      expect(atGround.belowAt, isNotNull);
      expect(atGround.aboveAt, isNotNull);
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
    // The ground settled it and keeps it for review: A's value lost to B's.
    final c = (await groundDb.syncClashes()).single;
    expect(c.field, 'birthDate');
    expect(c.keptFromBelow, isFalse);
    expect((c.below, c.above), ('"1991-01-01"', '"1992-02-02"'));
    expect((c.belowBy, c.aboveBy), ('Person on A', 'Person on B'));
    expect(c.settledAt, isNull);
    expect(c.sentBy, isNotNull);
    expect(c.belowAt! < c.aboveAt!, isTrue);
    // The cloud took the ground's versions in order: no clash there.
    expect(await cloudDb.syncClashes(), isEmpty);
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
    // Decided whole: each field A changed that differs is listed. A's note
    // was the same in both its saves: A did not change it, so it is not.
    final status = (await groundDb.syncClashes()).single;
    expect(status.field, 'clinicalStatus');
    expect(status.keptFromBelow, isFalse);
    expect(status.below, contains('remission'));
    expect(status.above, contains('resolved'));
  });

  test(
      'two phones lose in turn, the ground then the cloud: each lost value '
      'listed once, with the person who saved it', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    await savePatient(a.db, {'birthDate': '1991-01-01'});
    await savePatient(b.db, {'birthDate': '1992-02-02'});
    await savePatient(cloudDb, {'birthDate': '1993-03-03'});
    await syncPhone(b);
    await syncPhone(a);
    expect(await syncGround(), isNull);
    // The ground: A's value lost to B's there; B's lost to the cloud's.
    final ground = await groundDb.syncClashes();
    expect(
      {
        for (final c in ground)
          (c.below, c.above, c.belowBy, c.aboveBy, c.settledAt),
      },
      {
        ('"1991-01-01"', '"1992-02-02"', 'Person on A', 'Person on B', null),
        ('"1992-02-02"', '"1993-03-03"', 'Person on B', null, cloudBase),
      },
    );
    expect(ground, hasLength(2));
    // The cloud: B's value, once. A's lost at the ground already.
    final cloud = (await cloudDb.syncClashes()).single;
    expect((cloud.below, cloud.above), ('"1992-02-02"', '"1993-03-03"'));
    // The cloud knows only that the ground server sent it.
    expect(cloud.belowBy, isNull);
    // Phones keep none: the ground server lists them.
    for (final p in phones) {
      expect(await p.db.syncClashes(), isEmpty);
    }
  });

  test(
      'a value the cloud had and a consultant replaced is no clash; the '
      "ground's own settled loser is not listed again", () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    await savePatient(a.db, {'birthDate': '1991-01-01'});
    await savePatient(b.db, {'birthDate': '1992-02-02'});
    await syncPhone(b);
    expect(await syncGround(), isNull);
    // The consultant sees B's 1992 on the cloud and corrects it.
    await savePatient(cloudDb, {'birthDate': '1993-03-03'});
    await syncPhone(a);
    expect(await syncGround(), isNull);
    expect((await patient(groundDb))!['birthDate'], '1993-03-03');
    expect(await cloudDb.syncClashes(), isEmpty);
    final row = (await groundDb.syncClashes()).single;
    expect((row.below, row.above), ('"1991-01-01"', '"1992-02-02"'));
    expect((row.belowBy, row.aboveBy), ('Person on A', 'Person on B'));
    expect(row.settledAt, isNull);
  });

  test(
      'a delete on one phone that removes a correction it never saw keeps '
      'the correction for review', () async {
    final a = await newPhone('A');
    final d = await newPhone('D', role: 'admin');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(d);
    await savePatient(a.db, {'birthDate': '1995-05-05'});
    await syncPhone(a);
    await runZoned(
      () => d.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
      zoneValues: {savedByZoneKey: d.person.id},
    );
    await syncPhone(d);
    expect(await patient(groundDb), isNull);
    final row = (await groundDb.syncClashes()).single;
    expect(row.field, '(deleted)');
    expect(row.keptFromBelow, isTrue);
    expect(row.above, contains('1995-05-05'));
    expect((row.belowBy, row.aboveBy), ('Person on D', 'Person on A'));
  });

  test('a phone that deletes what it had seen leaves no row', () async {
    final a = await newPhone('A');
    final d = await newPhone('D', role: 'admin');
    await savePatient(a.db, {'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(d);
    await runZoned(
      () => d.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
      zoneValues: {savedByZoneKey: d.person.id},
    );
    await syncPhone(d);
    expect(await patient(groundDb), isNull);
    expect(await groundDb.syncClashes(), isEmpty);
  });

  test('who saved the value that won, not who saved the record last', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    final c = await newPhone('C');
    await savePatient(a.db, {'gender': 'female', 'birthDate': '1990-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    await syncPhone(c);
    await savePatient(b.db, {'gender': 'female', 'birthDate': '1991-01-01'});
    await savePatient(a.db, {'gender': 'female', 'birthDate': '1992-02-02'});
    await syncPhone(a);
    await syncPhone(c);
    await savePatient(c.db, {'gender': 'male', 'birthDate': '1992-02-02'});
    await syncPhone(c);
    await syncPhone(b);
    final row = (await groundDb.syncClashes()).single;
    expect(row.field, 'birthDate');
    expect((row.below, row.above), ('"1991-01-01"', '"1992-02-02"'));
    expect((row.belowBy, row.aboveBy), ('Person on B', 'Person on A'));
  });

  test(
      'a record decided whole: a note changed on one phone, lost to a later '
      'status change on another, is listed', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    Future<void> saveCondition(FhirAntDb db, String status, String note) =>
        save(db, {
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
            {'text': note},
          ],
        });
    await saveCondition(a.db, 'active', 'first note');
    await syncPhone(a);
    await syncPhone(b);
    await saveCondition(b.db, 'active', 'B: allergic to penicillin');
    await saveCondition(a.db, 'remission', 'first note');
    await syncPhone(b);
    await syncPhone(a);
    final row = (await groundDb.syncClashes()).single;
    expect(row.field, 'note');
    expect(row.keptFromBelow, isTrue);
    expect(row.above, contains('allergic to penicillin'));
    expect(row.below, contains('first note'));
    expect((row.belowBy, row.aboveBy), ('Person on A', 'Person on B'));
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
    final a = await newPhone('A', role: 'admin');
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
    final a = await newPhone('A', role: 'admin');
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

  // Review 2026-12-30: the ground server sends up the versions that lost
  // there as history. The newest of them was taken as what the ground
  // server last sent, so the value that stood there, and lost to the
  // cloud's, was listed nowhere.
  test(
      'a value that stood at the ground server and lost to the cloud is '
      'listed, when a save that lost below was saved later than it', () async {
    final a = await newPhone('A');
    final b = await newPhone('B');
    await savePatient(a.db, {'gender': 'unknown', 'birthDate': '2000-01-01'});
    await syncPhone(a);
    await syncPhone(b);
    expect(await syncGround(), isNull);
    await savePatient(b.db, {'gender': 'female', 'birthDate': '2000-01-01'});
    await savePatient(a.db, {'gender': 'male', 'birthDate': '2000-01-01'});
    await syncPhone(a);
    await savePatient(cloudDb, {'gender': 'other', 'birthDate': '2000-01-01'});
    // B's gender loses below to A's later save; its birth date stands.
    await savePatient(b.db, {'gender': 'female', 'birthDate': '2001-02-02'});
    await syncPhone(b);
    for (var round = 0; round < 3; round++) {
      expect(await syncGround(), isNull);
      await syncPhone(a);
      await syncPhone(b);
    }
    for (final db in everyStore()) {
      final p = (await patient(db))!;
      expect((p['gender'], p['birthDate']), ('other', '2001-02-02'));
    }
    final atCloud = (await cloudDb.syncClashes()).single;
    expect(
      (atCloud.field, atCloud.keptFromBelow, atCloud.below, atCloud.above),
      ('gender', false, '"male"', '"other"'),
    );
    expect(
      {
        for (final c in await groundDb.syncClashes())
          (c.field, c.keptFromBelow, c.below, c.above),
      },
      {
        ('gender', false, '"female"', '"male"'),
        ('gender', false, '"male"', '"other"'),
      },
    );
  });

  // Review 2026-12-30: a record a sync read as not held has no version
  // for `If-Match` to name, so one made in between was written over.
  test(
      'a record made on a phone while its sync brings the same record '
      'down is not written over', () async {
    await savePatient(groundDb, {'gender': 'male'});
    final a = await newPhone('A');
    a.beforeWrite = () => savePatient(a.db, {'birthDate': '1990-01-01'});
    final job = await startPhone(a);
    await job!.done;
    expect((await patient(a.db))!['birthDate'], '1990-01-01');
    await syncPhone(a);
    await syncPhone(a);
    for (final db in [groundDb, a.db]) {
      final p = (await patient(db))!;
      expect(p['gender'], 'male');
      expect(p['birthDate'], '1990-01-01');
    }
  });

  test(
      'a record made on the cloud while the ground server sends the same '
      'record up is not written over', () async {
    await savePatient(groundDb, {'gender': 'male'});
    atCloudClock = () => unawaited(
          cloudDb.saveResource(
            fhir.Resource.fromJson({
              'resourceType': 'Patient',
              'id': 'p1',
              'birthDate': '1990-01-01',
            }),
          ),
        );
    await syncGround();
    expect(atCloudClock, isNull);
    expect(await syncGround(), isNull);
    for (final db in [cloudDb, groundDb]) {
      final p = (await patient(db))!;
      expect(p['gender'], 'male');
      expect(p['birthDate'], '1990-01-01');
    }
  });

  test(
      'a record deleted on a phone and made there again while its sync '
      'brings it down made again above is not written over', () async {
    final a = await newPhone('A');
    await savePatient(groundDb, {'gender': 'male'});
    await syncPhone(a);
    await groundDb.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    await syncPhone(a);
    expect(await patient(a.db), isNull);
    await savePatient(groundDb, {'gender': 'female'});
    a.beforeWrite = () => savePatient(a.db, {'birthDate': '1990-01-01'});
    final job = await startPhone(a);
    await job!.done;
    expect(a.beforeWrite, isNull);
    expect((await patient(a.db))!['birthDate'], '1990-01-01');
    await syncPhone(a);
    await syncPhone(a);
    for (final db in [groundDb, a.db]) {
      final p = (await patient(db))!;
      expect((p['gender'], p['birthDate']), ('female', '1990-01-01'));
    }
  });

  test(
      'a record deleted on the cloud and made there again while the '
      'ground server sends it up changed is not written over', () async {
    await savePatient(groundDb, {'gender': 'male'});
    expect(await syncGround(), isNull);
    await cloudDb.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    await savePatient(groundDb, {'gender': 'male', 'birthDate': '1990-01-01'});
    atCloudClock = () => unawaited(
          cloudDb.saveResource(
            fhir.Resource.fromJson({
              'resourceType': 'Patient',
              'id': 'p1',
              'deceasedBoolean': false,
            }),
          ),
        );
    await syncGround();
    expect(atCloudClock, isNull);
    expect(await syncGround(), isNull);
    expect(await syncGround(), isNull);
    for (final db in [cloudDb, groundDb]) {
      final p = (await patient(db))!;
      expect(
        (p['birthDate'], p['deceasedBoolean']),
        ('1990-01-01', false),
      );
    }
  });

  // Review 2026-12-30: after one 412 the second settling was written
  // with what the first read had found.
  test(
      'a record deleted on the cloud, then made there again, both while '
      'the ground server sends it up changed, is not written over', () async {
    await savePatient(groundDb, {'gender': 'male'});
    expect(await syncGround(), isNull);
    await savePatient(groundDb, {'gender': 'male', 'birthDate': '1990-01-01'});
    atCloudClock = () {
      unawaited(cloudDb.deleteResource(fhir.R4ResourceType.Patient, 'p1'));
      atCloudClock = () => unawaited(
            cloudDb.saveResource(
              fhir.Resource.fromJson({
                'resourceType': 'Patient',
                'id': 'p1',
                'deceasedBoolean': false,
              }),
            ),
          );
    };
    await syncGround();
    expect(atCloudClock, isNull);
    expect(await syncGround(), isNull);
    expect(await syncGround(), isNull);
    for (final db in [cloudDb, groundDb]) {
      final p = (await patient(db))!;
      expect(
        (p['birthDate'], p['deceasedBoolean']),
        ('1990-01-01', false),
      );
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
    // Grey 2026-12-19: the servers keep, on what they store, when and by
    // whom it was saved on the phone, in the local-save extensions and
    // nothing else; a phone carries none.
    for (final p in phones) {
      final r = (await patient(p.db))!;
      expect((r['meta'] as Map?)?['extension'], isNull, reason: p.name);
      expect(r.keys.toSet(), {'resourceType', 'id', 'meta', 'gender'});
    }
    for (final db in [groundDb, cloudDb]) {
      final r = (await patient(db))!;
      expect(
        [
          for (final e in (r['meta'] as Map)['extension'] as List)
            (e as Map)['url'],
        ],
        [localSavedAtUrl, localSavedByUrl],
      );
      expect(r.keys.toSet(), {'resourceType', 'id', 'meta', 'gender'});
    }
  });

  group('the cloud server sends the ground every version (PR 2b)', () {
    test(
        'a cloud save made before the ground sent its own reaches the '
        "ground's history, and both work out the same field times", () async {
      await savePatient(groundDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      // Both set gender female: the cloud first, with a phone number, then
      // the ground, before it sends. The cloud keeps the ground's version
      // as sent, then its own again (gender was the cloud's first).
      await savePatient(cloudDb, {
        'gender': 'female',
        'telecom': [
          {'system': 'phone', 'value': '0772 000 111'},
        ],
      });
      await savePatient(groundDb, {'gender': 'female'});
      expect(await syncGround(), isNull);
      final cloudIds = await idsOf(cloudDb);
      final groundIds = await idsOf(groundDb);
      for (final id in cloudIds) {
        expect(groundIds, contains(id));
      }
      expect((await patient(groundDb))?['telecom'], isNotNull);
      expect((await timesOf(groundDb)).fields, (await timesOf(cloudDb)).fields);
      expect(
        (await timesOf(groundDb)).deletedAt,
        (await timesOf(cloudDb)).deletedAt,
      );
    });

    test(
        "the ground's own versions, kept above as they were, are not written "
        'here again', () async {
      await savePatient(groundDb, {'gender': 'male'});
      await savePatient(groundDb, {'gender': 'male', 'birthDate': '1990'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      expect(await historyOf(groundDb, 'birthDate'), ['1990', null]);
      expect(await idsOf(cloudDb), await idsOf(groundDb));
    });

    test(
        "a ground server that sends a phone delete up holds the cloud's "
        'later edit after it, with the same times', () async {
      final d = await newPhone('D', role: 'admin');
      await savePatient(groundDb, {'birthDate': '1990-01-01'});
      expect(await syncGround(), isNull);
      await syncPhone(d);
      await runZoned(
        () => d.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
        zoneValues: {savedByZoneKey: d.person.id},
      );
      await syncPhone(d);
      await savePatient(cloudDb, {'birthDate': '1995-05-05'});
      expect(await syncGround(), isNull);
      for (final id in await idsOf(cloudDb)) {
        expect(await idsOf(groundDb), contains(id));
      }
      expect((await timesOf(groundDb)).fields, (await timesOf(cloudDb)).fields);
      expect(
        (await timesOf(groundDb)).deletedAt,
        (await timesOf(cloudDb)).deletedAt,
      );
    });
  });

  group(
      "the cloud's clock ten minutes behind: both servers date the ground's "
      'saves alike, and the cloud keeps their real save time with a '
      'clock-ahead mark (Grey 2026-12-20)', () {
    setUp(() => cloudBehind = const Duration(minutes: 10));
    tearDown(() => cloudBehind = Duration.zero);

    Map<String, dynamic>? values(Map<String, dynamic>? json) =>
        json == null ? null : ({...json}..remove('meta'));

    Future<void> agree() async {
      expect((await timesOf(groundDb)).fields, (await timesOf(cloudDb)).fields);
      expect(values(await patient(groundDb)), values(await patient(cloudDb)));
    }

    /// The cloud's newest version of the patient kept a real save time,
    /// marked as ahead of the cloud's clock; never 1970.
    Future<void> markedNot1970() async {
      final stamp = localSaveOf(await patient(cloudDb));
      expect(stamp, isNotNull);
      expect(stamp!.clockAhead, isTrue);
      expect(DateTime.parse(stamp.savedAt).year, greaterThan(1970));
    }

    test('a new record, then a new field', () async {
      await savePatient(groundDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
      await markedNot1970();
      await savePatient(groundDb, {'gender': 'male', 'birthDate': '1990'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      expect((await timesOf(cloudDb)).fields, {'gender': 0, 'birthDate': 0});
      await agree();
      await markedNot1970();
    });

    test('two saves before one sync', () async {
      await savePatient(groundDb, {'gender': 'male'});
      await savePatient(groundDb, {'gender': 'male', 'birthDate': '1990'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
    });

    test('the same content saved twice', () async {
      await savePatient(groundDb, {'gender': 'male'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await save(groundDb, {
        'resourceType': 'Patient',
        'id': 'p1',
        'gender': 'male',
        'meta': {'versionId': 'x'},
      });
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
    });

    test('a delete on the ground', () async {
      await savePatient(groundDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await groundDb.deleteResource(fhir.R4ResourceType.Patient, 'p1');
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      final ground = await timesOf(groundDb);
      final cloud = await timesOf(cloudDb);
      expect(ground.deletedAt, cloud.deletedAt);
      expect(ground.fields, cloud.fields);
      // Grey 2026-12-20: no clash, so the delete at 0 applies.
      expect(await patient(cloudDb), isNull);
      expect(await patient(groundDb), isNull);
    });

    test("a phone's two quick edits through the ground, both taken", () async {
      final a = await newPhone('A');
      await savePatient(a.db, {'gender': 'male'});
      await syncPhone(a);
      expect(await syncGround(), isNull);
      await savePatient(a.db, {'gender': 'female'});
      await syncPhone(a);
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
      expect((await patient(cloudDb))?['gender'], 'female');
    });

    test('a real clash: the ground edit at 0 loses to the cloud edit',
        () async {
      await savePatient(groundDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      await savePatient(cloudDb, {'gender': 'other'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await savePatient(groundDb, {'gender': 'female'});
      final report = await syncGround();
      expect(report, isNull);
      expect(await syncGround(), isNull);
      await agree();
      expect((await patient(cloudDb))?['gender'], 'other');
    });

    test(
        'a second ground edit after a lost reply to the first: the lower '
        "side's own versions above are not changes made above (review "
        '2026-12-20)', () async {
      await savePatient(groundDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      final before = await groundDb
          .customSelect(
            'SELECT peer, local_version, remote_version, took_version '
            'FROM sync_pairs',
          )
          .get();
      await savePatient(groundDb, {'gender': 'female'});
      expect(await syncGround(), isNull);
      // The state a lost $sync-up reply leaves: the cloud wrote it, the
      // ground's pair did not move.
      for (final r in before) {
        await groundDb.setSyncPair(
          r.read<String>('peer'),
          'Patient/p1',
          local: r.read<String?>('local_version'),
          remote: r.read<String?>('remote_version'),
          took: r.read<String?>('took_version'),
        );
      }
      await savePatient(groundDb, {'gender': 'other'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
      expect((await patient(cloudDb))?['gender'], 'other');
    });

    test('a second ground edit of the same field, taken', () async {
      await savePatient(groundDb, {'gender': 'male'});
      expect(await syncGround(), isNull);
      await savePatient(groundDb, {'gender': 'female'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
      expect((await patient(cloudDb))?['gender'], 'female');
    });

    test('a cloud edit, then a ground edit, then a sync', () async {
      await savePatient(groundDb, {'gender': 'male', 'birthDate': '1990'});
      expect(await syncGround(), isNull);
      await savePatient(cloudDb, {'gender': 'male', 'birthDate': '1991'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await savePatient(groundDb, {'gender': 'female', 'birthDate': '1990'});
      expect(await syncGround(), isNull);
      expect(await syncGround(), isNull);
      await agree();
      // Each side changed a different field: both kept (Grey 2026-12-20).
      expect((await patient(cloudDb))?['gender'], 'female');
      expect((await patient(cloudDb))?['birthDate'], '1991');
    });
  });

  group(
      'a record deleted on both servers: each keeps both deletes and dates '
      'the delete alike (review 2026-12-20)', () {
    Future<void> deleteOn(FhirAntDb db) async {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await db.deleteResource(fhir.R4ResourceType.Patient, 'p1');
    }

    for (final cloudFirst in [true, false]) {
      test(cloudFirst ? 'the cloud first' : 'the ground first', () async {
        await savePatient(groundDb, {'gender': 'male'});
        expect(await syncGround(), isNull);
        if (cloudFirst) {
          await deleteOn(cloudDb);
          await deleteOn(groundDb);
        } else {
          await deleteOn(groundDb);
          await deleteOn(cloudDb);
        }
        expect(await syncGround(), isNull);
        expect(await syncGround(), isNull);
        expect(await groundDb.syncRefused(cloudBase), isEmpty);
        final ground = await timesOf(groundDb);
        final cloud = await timesOf(cloudDb);
        expect(ground.deletedAt, isNotNull);
        expect(ground.deletedAt, cloud.deletedAt);
        // Each server holds both deletes: a tombstone saved at each
        // delete's time.
        Future<Set<int>> deletes(FhirAntDb db) async => {
              for (final (hash, at) in await idsOf(db))
                if (hash == contentHash(null)) at,
            };
        expect((await deletes(groundDb)).length, 2);
        expect(await deletes(cloudDb), await deletes(groundDb));
        for (final id in await idsOf(cloudDb)) {
          expect(await idsOf(groundDb), contains(id));
        }
        expect(await patient(groundDb), isNull);
        expect(await patient(cloudDb), isNull);
      });
    }
  });

  group('a phone delete that loses to a later edit (review 2026-12-20)', () {
    Future<void> deleteOn(_Phone p) => runZoned(
          () => p.db.deleteResource(fhir.R4ResourceType.Patient, 'p1'),
          zoneValues: {savedByZoneKey: p.person.id},
        );
    Future<List<(bool, bool)>> history(FhirAntDb db) async => [
          for (final e in await db.getHistory(
            fhir.R4ResourceType.Patient,
            'p1',
          ))
            (e.deleted, isSentCopyMeta(e.meta)),
        ];

    test(
        'its take-down failing, the phone still takes the record kept at the '
        'next sync', () async {
      final a = await newPhone('A');
      final d = await newPhone('D', role: 'admin');
      await savePatient(a.db, {'gender': 'female', 'birthDate': '1990-01-01'});
      await syncPhone(a);
      await syncPhone(d);
      await deleteOn(d);
      await savePatient(a.db, {'gender': 'female', 'birthDate': '1995-05-05'});
      await syncPhone(a);
      d.failDown = true;
      final job = await startPhone(d);
      await job!.done;
      // The delete is kept at the ground as sent, then the record.
      expect((await history(groundDb)).first, (false, false));
      expect((await history(groundDb))[1], (true, true));
      await syncPhone(d);
      expect((await patient(d.db))?['birthDate'], '1995-05-05');
    });

    test(
        "the ground's copy of the delete is history at the cloud, listed "
        'once, at the ground', () async {
      final a = await newPhone('A');
      final d = await newPhone('D', role: 'admin');
      await savePatient(a.db, {'gender': 'female', 'birthDate': '1990-01-01'});
      await syncPhone(a);
      expect(await syncGround(), isNull);
      await syncPhone(d);
      await deleteOn(d);
      await savePatient(a.db, {'gender': 'female', 'birthDate': '1995-05-05'});
      await syncPhone(a);
      await syncPhone(d);
      expect(await syncGround(), isNull);
      expect(
        [for (final c in await groundDb.syncClashes()) c.field],
        ['(deleted)'],
      );
      expect(await cloudDb.syncClashes(), isEmpty);
      expect((await patient(cloudDb))?['birthDate'], '1995-05-05');
      // The cloud keeps the delete as the ground sent it, as a copy.
      expect(await history(cloudDb), contains((true, true)));
    });

    test(
        "the ground's copy of the delete reaching a cloud that deleted it "
        'too: nothing refused, and the edit kept above', () async {
      final d = await newPhone('D', role: 'admin');
      await savePatient(groundDb, {'birthDate': '1990-01-01'});
      expect(await syncGround(), isNull);
      await syncPhone(d);
      await deleteOn(d);
      await savePatient(groundDb, {'birthDate': '1995-05-05'});
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await cloudDb.deleteResource(fhir.R4ResourceType.Patient, 'p1');
      await syncPhone(d);
      expect(await syncGround(), isNull);
      expect(await groundDb.syncRefused(cloudBase), isEmpty);
      expect(await historyOf(cloudDb, 'birthDate'), contains('1995-05-05'));
    });
  });

  // The ground server sends up as a device (role device, never system
  // authority): the records of who wrote them, staff records and a
  // clinician's copied-from Provenance included, reach the cloud as saved
  // (review of the copied-from change, 2026-12-27).
  test('staff records and Provenance reach the cloud from the ground',
      () async {
    await save(groundDb, {
      'resourceType': 'Practitioner',
      'id': '00000000-0000-4000-8000-00000000000a',
      'identifier': [
        {
          'system': 'urn:ietf:rfc:3986',
          'value': 'urn:uuid:00000000-0000-4000-8000-00000000000a',
        },
      ],
    });
    await save(groundDb, {
      'resourceType': 'PractitionerRole',
      'id': 'r1',
      'practitioner': {
        'reference': 'Practitioner/00000000-0000-4000-8000-00000000000a',
      },
    });
    await save(groundDb, {
      'resourceType': 'Provenance',
      'id': 'pv1',
      'target': [
        {'reference': 'Patient/p1'},
      ],
      'recorded': '2026-12-27T10:00:00Z',
      'agent': [
        {
          'who': {
            'reference': 'Practitioner/00000000-0000-4000-8000-00000000000a',
          },
        },
      ],
    });
    expect(await syncGround(), isNull);
    expect(await groundDb.syncRefused(cloudBase), isEmpty);
    expect(
      await cloudDb.getResource(
        fhir.R4ResourceType.Practitioner,
        '00000000-0000-4000-8000-00000000000a',
      ),
      isNotNull,
    );
    expect(
      await cloudDb.getResource(fhir.R4ResourceType.PractitionerRole, 'r1'),
      isNotNull,
    );
    expect(
      await cloudDb.getResource(fhir.R4ResourceType.Provenance, 'pv1'),
      isNotNull,
    );
  });

  // A clinician signs a note on a phone, with the record of the note they
  // copied from (request_authorization.dart, _copiedFromRefusal): the
  // phone sends both up as the person, in PUTs; the ground server sends
  // them on to the cloud (review of the copied-from change, 2026-12-27).
  test("a phone's copied-from record reaches the ground and the cloud",
      () async {
    final a = await newPhone('A');
    // Their staff record's id: their person id (staffRecordIdOf).
    final me = a.person.id.substring('urn:uuid:'.length);
    Map<String, dynamic> note(String id) => {
          'resourceType': 'DocumentReference',
          'id': id,
          'status': 'current',
          'docStatus': 'final',
          'subject': {'reference': 'Patient/p1'},
          'author': [
            {'reference': 'Practitioner/$me'},
          ],
          'authenticator': {'reference': 'Practitioner/$me'},
          'content': [
            {
              'attachment': {'contentType': 'text/plain', 'data': 'bm90ZQ=='},
            },
          ],
        };
    await save(a.db, {
      'resourceType': 'Practitioner',
      'id': me,
      'identifier': [
        {'system': 'urn:ietf:rfc:3986', 'value': a.person.id},
      ],
    });
    await savePatient(a.db, {'gender': 'female'});
    await save(a.db, note('src'));
    await save(a.db, note('signed'));
    await save(a.db, {
      'resourceType': 'Provenance',
      'id': 'copied',
      'target': [
        {'reference': 'DocumentReference/signed'},
      ],
      'recorded': '2026-12-27T10:00:00Z',
      'agent': [
        {
          'type': {
            'coding': [
              {
                'system': 'http://terminology.hl7.org/CodeSystem/'
                    'provenance-participant-type',
                'code': 'author',
              },
            ],
          },
          'who': {'reference': 'Practitioner/$me'},
        },
      ],
      'entity': [
        {
          'role': 'quotation',
          'what': {'reference': 'DocumentReference/src'},
        },
      ],
    });
    await syncPhone(a);
    expect(
      await groundDb.getResource(fhir.R4ResourceType.Provenance, 'copied'),
      isNotNull,
    );
    expect(await syncGround(), isNull);
    expect(await groundDb.syncRefused(cloudBase), isEmpty);
    expect(
      await cloudDb.getResource(fhir.R4ResourceType.Provenance, 'copied'),
      isNotNull,
    );
  });
}
