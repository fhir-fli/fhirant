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
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show noteReasonUrl;
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/decide.dart' show UpVersion;
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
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
  bool failDown = false;
}

void main() {
  late FhirAntDb cloudDb;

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
      syncClock: () => DateTime.now().subtract(cloudBehind),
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
    bool device = true,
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
          'device': device,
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
          'role': role,
        }),
      );
      expect(r.statusCode, 200, reason: r.body);
    } finally {
      client.close();
    }
    return phone;
  }

  /// One sync of the ground server with the cloud; its error, if any.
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

  const signer = '6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
  Map<String, dynamic> note(String docStatus, String words,
          {bool signed = true, String? reason, String status = 'current'}) =>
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
          {'reference': 'Practitioner/$signer'},
        ],
        if (signed) 'authenticator': {'reference': 'Practitioner/$signer'},
        'content': [
          {
            'attachment': {
              'contentType': 'text/plain',
              'data': base64Encode(utf8.encode(words)),
            },
          },
        ],
      };
  String? describe(fhir.Resource? r) {
    if (r == null) return null;
    final d = r as fhir.DocumentReference;
    final reason = (d.extension_ ?? [])
        .where((e) => e.url.valueString == noteReasonUrl)
        .map((e) => (e.valueX as fhir.CodeableConcept?)?.text?.valueString)
        .join(',');
    return '${d.status.valueString}/${d.docStatus?.valueString} '
        'reason=$reason copy=${isSentCopy(d.toJson())} '
        'words="${utf8.decode(base64Decode(d.content.first.attachment.data!.valueString!))}"';
  }

  Future<fhir.Resource?> held(FhirAntDb db) =>
      db.getResource(fhir.R4ResourceType.DocumentReference, 'sh');
  // The cloud, the ground server and every phone hold [as] (`describe`
  // without the copy mark), after the ground and each phone synced twice
  // more with nothing refused or held back.
  Future<void> endsAs(String as) async {
    for (var round = 0; round < 2; round++) {
      expect(await syncGround(), isNull);
      expect(await groundDb.syncRefused(cloudBase), isEmpty);
      expect(await groundDb.syncWaiting(cloudBase), isEmpty);
      for (final p in phones) {
        final job = await startPhone(p);
        await job!.done;
        expect(job.error, isNull);
        expect(job.report.failures, isEmpty);
        expect(job.report.waiting, isEmpty);
        expect(job.report.retryLater, isEmpty);
      }
    }
    for (final db in [cloudDb, groundDb, for (final p in phones) p.db]) {
      expect(
        describe(await held(db)),
        as.replaceFirst(' words=', ' copy=false words='),
      );
    }
  }

  Future<List<String?>> keptOn(FhirAntDb db) async => [
        for (final v in await db.getHistory(
          fhir.R4ResourceType.DocumentReference,
          'sh',
        ))
          v.resource == null ? 'deleted' : describe(v.resource),
      ];

  Future<void> phoneSync(_Phone p) async {
    final job = await startPhone(p);
    await job!.done;
    expect(job.error, isNull);
    expect(job.report.failures, isEmpty);
  }

  // Review 2026-12-30, each measured on 8436e5b as refused at every sync
  // of the ground server with the cloud.
  test(
      'a save that lost to a signed note at the ground server goes up to '
      'the cloud as history', () async {
    await save(groundDb, note('preliminary', 'W1', signed: false));
    expect(await syncGround(), isNull);
    await save(groundDb, note('final', 'W1'));
    final signedAt = ((await held(groundDb))!.toJson()['meta']
        as Map)['lastUpdated'] as String;
    // As the ground server's sync leaves it: the losing draft kept as
    // sent, marked a copy, then the signed note again.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await runZoned(
      () async {
        await groundDb.saveResource(
          fhir.Resource.fromJson(
            withLocalSave(
              note('preliminary', 'W2', signed: false),
              DateTime.now().toUtc().toIso8601String(),
              sentCopy: true,
            ),
          ),
        );
        await groundDb.saveResource(
          fhir.Resource.fromJson(withLocalSave(note('final', 'W1'), signedAt)),
        );
      },
      zoneValues: {keepLocalSaveZoneKey: true},
    );
    await endsAs('current/final reason= words="W1"');
    expect(
      await keptOn(cloudDb),
      contains('current/preliminary reason= copy=true words="W2"'),
    );
  });

  test(
      'withdrawn on the ground server, and on the cloud for another '
      'reason: the cloud\'s stands, on a phone that took the ground\'s too',
      () async {
    final a = await newPhone('A');
    await save(groundDb, note('final', 'W1'));
    expect(await syncGround(), isNull);
    await phoneSync(a);
    await save(
      groundDb,
      note('entered-in-error', 'W1',
          reason: 'wrong patient', status: 'entered-in-error'),
    );
    await phoneSync(a);
    await save(
      cloudDb,
      note('entered-in-error', 'W1',
          reason: 'wrong visit', status: 'entered-in-error'),
    );
    await endsAs(
      'entered-in-error/entered-in-error reason=wrong visit words="W1"',
    );
    expect(
      await keptOn(cloudDb),
      contains('entered-in-error/entered-in-error reason=wrong patient '
          'copy=true words="W1"'),
    );
    expect(
      [
        for (final c in await cloudDb.syncClashes())
          if (c.key == 'DocumentReference/sh') c,
      ],
      isNotEmpty,
    );
  });

  test('amended on the ground server, withdrawn on the cloud: withdrawn',
      () async {
    final a = await newPhone('A');
    await save(groundDb, note('final', 'W1'));
    expect(await syncGround(), isNull);
    await phoneSync(a);
    await save(groundDb, note('amended', 'W3', reason: 'typo'));
    await phoneSync(a);
    await save(
      cloudDb,
      note('entered-in-error', 'W1',
          reason: 'wrong patient', status: 'entered-in-error'),
    );
    await endsAs(
      'entered-in-error/entered-in-error reason=wrong patient words="W1"',
    );
    expect(
      await keptOn(cloudDb),
      contains('current/amended reason=typo copy=true words="W3"'),
    );
  });

  test(
      'a draft signed at the ground server and, with other words, on the '
      'cloud: the cloud\'s stands, on a phone that took the ground\'s too',
      () async {
    final a = await newPhone('A');
    await save(groundDb, note('preliminary', 'W1', signed: false));
    expect(await syncGround(), isNull);
    await save(groundDb, note('final', 'Wg'));
    await phoneSync(a);
    await save(cloudDb, note('final', 'Wc'));
    await endsAs('current/final reason= words="Wc"');
    expect(
      await keptOn(cloudDb),
      contains('current/final reason= copy=true words="Wg"'),
    );
  });

  // Review 2026-12-30, each measured on 8e3083a as refused at every sync
  // of the ground server with the cloud.
  for (final between in [false, true]) {
    test(
        'two amendments giving the same reason, each made on the signed '
        'note, go up to the cloud '
        '(${between ? 'one sync between them' : 'together'})', () async {
      await save(groundDb, note('final', 'W1'));
      expect(await syncGround(), isNull);
      // As two phones of the signer's leave the ground server: the second
      // was an amendment of the signed note, not of the first.
      await save(groundDb, note('amended', 'Wa', reason: 'typo'));
      if (between) expect(await syncGround(), isNull);
      await save(groundDb, note('amended', 'Wc', reason: 'typo'));
      await endsAs('current/amended reason=typo words="Wc"');
      expect(
        await keptOn(cloudDb),
        contains('current/amended reason=typo copy=false words="Wa"'),
      );
    });
  }

  for (final above in ['deleted', 'edited']) {
    test(
        'a draft signed below and $above on the cloud: the signed note '
        'stands, and what the cloud did comes down as history', () async {
      await save(groundDb, note('preliminary', 'W1', signed: false));
      expect(await syncGround(), isNull);
      await save(groundDb, note('final', 'Wa'));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (above == 'deleted') {
        await cloudDb.deleteResource(
          fhir.R4ResourceType.DocumentReference,
          'sh',
        );
      } else {
        await save(cloudDb, note('preliminary', 'Wd', signed: false));
      }
      await endsAs('current/final reason= words="Wa"');
      expect(
        await keptOn(groundDb),
        contains(
          above == 'deleted'
              ? 'deleted'
              : 'current/preliminary reason= copy=false words="Wd"',
        ),
      );
      // And the note still moves: withdrawn on the cloud, it is withdrawn
      // below.
      await save(
        cloudDb,
        note('entered-in-error', 'Wa',
            reason: 'wrong patient', status: 'entered-in-error'),
      );
      await endsAs(
        'entered-in-error/entered-in-error reason=wrong patient words="Wa"',
      );
    });
  }

  test(
      'a signed note made a draft above, in two saves, is not copied down '
      'to a server either', () async {
    await save(groundDb, note('final', 'W1'));
    expect(await syncGround(), isNull);
    await save(cloudDb, note('preliminary', 'D1', signed: false));
    await save(cloudDb, note('preliminary', 'D2', signed: false));
    await syncGround();
    expect(
      describe(await held(groundDb)),
      'current/final reason= copy=false words="W1"',
    );
    expect(await keptOn(groundDb), hasLength(1));
  });

  // Review 2026-12-30 (the second), each measured on acb99af as taken by
  // the level that should have refused it. A level that keeps the rule
  // does none of these; the level beside it refuses one that does.
  const other = '6f1c2c1e-0f0a-4c3b-9d0e-222222222222';
  final withdrawn = note(
    'entered-in-error',
    'W1',
    reason: 'wrong patient',
    status: 'entered-in-error',
  );
  const signedW1 = 'current/final reason= copy=false words="W1"';

  group('a ground server that sends up what no rule allows', () {
    Future<void> refusedAbove(String why) async {
      await syncGround();
      final refused = await groundDb.syncRefused(cloudBase);
      expect(refused, hasLength(1));
      expect(refused.single.answer, contains(why));
    }

    test('a note withdrawn on the cloud is not signed again from below',
        () async {
      await save(groundDb, note('final', 'W1'));
      expect(await syncGround(), isNull);
      await save(groundDb, withdrawn);
      expect(await syncGround(), isNull);
      await save(groundDb, note('final', 'W1'));
      await refusedAbove('entered in error is not changed again');
      expect(
        describe(await held(cloudDb)),
        'entered-in-error/entered-in-error reason=wrong patient copy=false '
        'words="W1"',
      );
    });

    test(
        'a signed note is not given another signer, other words or '
        'another patient from below; its amendment and its withdrawal '
        'are taken', () async {
      await save(groundDb, note('final', 'W1'));
      expect(await syncGround(), isNull);
      for (final changed in [
        {
          ...note('final', 'W2'),
          'authenticator': {'reference': 'Practitioner/$other'},
        },
        {
          ...note('amended', 'W2', reason: 'typo'),
          'authenticator': {'reference': 'Practitioner/$other'},
        },
        {
          ...note('amended', 'W2', reason: 'typo'),
          'subject': {'reference': 'Patient/p2'},
        },
        {
          ...note('amended', 'W2', reason: 'typo'),
          'author': [
            {'reference': 'Practitioner/$other'},
          ],
        },
        note('final', 'W2'),
      ]) {
        await save(groundDb, changed);
        await refusedAbove('amended by its signer');
        expect(describe(await held(cloudDb)), signedW1);
      }
      await save(groundDb, note('amended', 'W2', reason: 'typo'));
      await endsAs('current/amended reason=typo words="W2"');
      await save(groundDb, {
        ...withdrawn,
        'content': note('amended', 'W2')['content'],
      });
      await endsAs(
        'entered-in-error/entered-in-error reason=wrong patient words="W2"',
      );
    });

    for (final stands in ['signed', 'marked entered in error']) {
      test('a tag put on a note $stands below goes up', () async {
        final as = stands == 'signed' ? note('final', 'W1') : withdrawn;
        await save(groundDb, note('final', 'W1'));
        await save(groundDb, as);
        expect(await syncGround(), isNull);
        await save(groundDb, {
          ...as,
          'meta': {
            'tag': [
              {'system': 'http://example.org/tags', 'code': 'reviewed'},
            ],
          },
        });
        expect(await syncGround(), isNull);
        expect(await groundDb.syncRefused(cloudBase), isEmpty);
        final tags = ((await held(cloudDb))!.toJson()['meta'] as Map)['tag'];
        expect(((tags as List).single as Map)['code'], 'reviewed');
      });
    }

    test(
        'a note marked entered in error is not deleted from below by two '
        'deletes in one call, the first sent as history', () async {
      await save(groundDb, note('final', 'W1'));
      await save(groundDb, withdrawn);
      expect(await syncGround(), isNull);
      final client = AuditForwarder.pinnedClient(cloudCertificate);
      addTearDown(client.close);
      final grant = await deviceGrant(
        client,
        Uri.parse(cloudBase),
        await DeviceIdentity.load(groundDb),
        scopes: MainServerSync.scopes,
      );
      final now = DateTime.now().toUtc();
      final before = await keptOn(cloudDb);
      final reply = await client.post(
        Uri.parse('$cloudBase/\$sync-up'),
        headers: {
          'Authorization': 'Bearer ${grant.token}',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(
          upRequest([
            (
              key: 'DocumentReference/sh',
              version: UpVersion(
                json: null,
                changed: const {},
                deletedAt: now.millisecondsSinceEpoch + 10,
                deletedSavedAt: now.toIso8601String(),
                sentCopy: true,
                base: await cloudDb.latestVersionId('DocumentReference', 'sh'),
              ),
            ),
            (
              key: 'DocumentReference/sh',
              version: UpVersion(
                json: null,
                changed: const {},
                deletedAt: now.millisecondsSinceEpoch + 20,
                deletedSavedAt: now.toIso8601String(),
              ),
            ),
          ]),
        ),
      );
      expect(reply.statusCode, 200, reason: reply.body);
      expect(reply.body, contains('never deleted'));
      expect(await keptOn(cloudDb), before);
    });

    test('a signed note is not deleted from below by two deletes', () async {
      await save(groundDb, note('final', 'W1'));
      expect(await syncGround(), isNull);
      await groundDb.deleteResource(
        fhir.R4ResourceType.DocumentReference,
        'sh',
      );
      await groundDb.addTombstoneOverDelete(
        fhir.R4ResourceType.DocumentReference,
        'sh',
      );
      await refusedAbove('never deleted');
      expect(describe(await held(cloudDb)), signedW1);
      expect(await keptOn(cloudDb), hasLength(1));
    });

    test(
        'two deletes of a signed note in one call, the first sent as '
        'history, delete nothing', () async {
      await save(groundDb, note('final', 'W1'));
      expect(await syncGround(), isNull);
      final client = AuditForwarder.pinnedClient(cloudCertificate);
      addTearDown(client.close);
      final grant = await deviceGrant(
        client,
        Uri.parse(cloudBase),
        await DeviceIdentity.load(groundDb),
        scopes: MainServerSync.scopes,
      );
      final now = DateTime.now().toUtc();
      final reply = await client.post(
        Uri.parse('$cloudBase/\$sync-up'),
        headers: {
          'Authorization': 'Bearer ${grant.token}',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(
          upRequest([
            (
              key: 'DocumentReference/sh',
              version: UpVersion(
                json: null,
                changed: const {},
                deletedAt: now.millisecondsSinceEpoch + 10,
                deletedSavedAt: now.toIso8601String(),
                sentCopy: true,
                base: await cloudDb.latestVersionId('DocumentReference', 'sh'),
              ),
            ),
            (
              key: 'DocumentReference/sh',
              version: UpVersion(
                json: null,
                changed: const {},
                deletedAt: now.millisecondsSinceEpoch + 20,
                deletedSavedAt: now.toIso8601String(),
              ),
            ),
          ]),
        ),
      );
      expect(reply.statusCode, 200, reason: reply.body);
      expect(reply.body, contains('never deleted'));
      expect(describe(await held(cloudDb)), signedW1);
      expect(await keptOn(cloudDb), hasLength(1));
    });
  });

  test(
      'a signed note deleted above, in two deletes, is not deleted on a '
      'server below', () async {
    await save(groundDb, note('final', 'W1'));
    expect(await syncGround(), isNull);
    await cloudDb.deleteResource(fhir.R4ResourceType.DocumentReference, 'sh');
    await cloudDb.addTombstoneOverDelete(
      fhir.R4ResourceType.DocumentReference,
      'sh',
    );
    expect(await syncGround(), contains('never deleted'));
    expect(describe(await held(groundDb)), signedW1);
    expect(await keptOn(groundDb), hasLength(1));
  });

  test(
      'an app registered to send the access log, with a scope for notes, '
      'is no server: its versions are asked about as its own requests',
      () async {
    await save(cloudDb, {'resourceType': 'Patient', 'id': 'p1'});
    await save(cloudDb, note('final', 'W1'));
    final appDb = FhirAntDb(NativeDatabase.memory());
    await appDb.initialize();
    addTearDown(appDb.close);
    const scopes = [auditForwardScope, 'system/DocumentReference.cruds'];
    await registerAt(
      cloudBase,
      cloudCertificate,
      cloudAdmin,
      appDb,
      'An app',
      scopes: scopes,
      device: false,
    );
    final client = AuditForwarder.pinnedClient(cloudCertificate);
    addTearDown(client.close);
    final grant = await deviceGrant(
      client,
      Uri.parse(cloudBase),
      await DeviceIdentity.load(appDb),
      scopes: scopes,
    );
    final now = DateTime.now().toUtc();
    Future<http.Response> up(List<UpVersion> versions) async => client.post(
          Uri.parse('$cloudBase/\$sync-up'),
          headers: {
            'Authorization': 'Bearer ${grant.token}',
            'Content-Type': 'application/fhir+json',
          },
          body: jsonEncode(
            upRequest([
              for (final v in versions)
                (key: 'DocumentReference/sh', version: v),
            ]),
          ),
        );
    final base = await cloudDb.latestVersionId('DocumentReference', 'sh');
    for (final versions in [
      [
        UpVersion(
          json: {
            ...note('final', 'Other words'),
            'authenticator': {'reference': 'Practitioner/$other'},
            'meta': {'lastUpdated': now.toIso8601String()},
          },
          changed: const {},
          base: base,
        ),
      ],
      // What a server that keeps the rule may send (its signer's
      // amendment): this caller is no one's signer.
      [
        UpVersion(
          json: {
            ...note('amended', 'Other words', reason: 'typo'),
            'meta': {'lastUpdated': now.toIso8601String()},
          },
          changed: const {},
          base: base,
        ),
      ],
      [
        UpVersion(
          json: null,
          changed: const {},
          deletedAt: now.millisecondsSinceEpoch + 10,
          deletedSavedAt: now.toIso8601String(),
          sentCopy: true,
          base: base,
        ),
        UpVersion(
          json: null,
          changed: const {},
          deletedAt: now.millisecondsSinceEpoch + 20,
          deletedSavedAt: now.toIso8601String(),
        ),
      ],
    ]) {
      final reply = await up(versions);
      expect(reply.statusCode, 200, reason: reply.body);
      expect(reply.body, contains('"valueInteger":403'));
      expect(describe(await held(cloudDb)), signedW1);
      expect(await keptOn(cloudDb), hasLength(1));
    }
  });
}
