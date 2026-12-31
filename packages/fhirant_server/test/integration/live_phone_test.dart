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
    show personIdSystem;
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/live_client.dart' show LiveRun;
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_version.dart' show versionAfter;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A phone's live updates from its main server (SYNC-PLAN F2;
/// MainServerSync.live, live_client.dart): a main server over HTTPS with
/// its own certificate, pinned, and phones, each a fhirant store with no
/// port open. A change at the main server reaches a listening phone with
/// no sync; anything off ends the stream with "sync now".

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

/// Runs [before] ahead of each request whose path ends with [suffix],
/// and lets [rewrite] change each answer.
class _Hooked extends http.BaseClient {
  _Hooked(this.inner, this.hooks);
  final http.Client inner;
  final _Hooks hooks;
  Map<String, Future<void> Function()> get before => hooks.before;
  http.StreamedResponse Function(http.BaseRequest, List<int> body, int status)?
      get rewrite => hooks.rewrite;
  List<String> get paths => hooks.paths;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    paths.add(request.url.path);
    for (final MapEntry(:key, :value) in before.entries.toList()) {
      if (request.url.path.endsWith(key)) {
        before.remove(key);
        await value();
      }
    }
    final answer = await inner.send(request);
    final change = rewrite;
    if (change == null) return answer;
    final body = await answer.stream.toBytes();
    return change(request, body, answer.statusCode);
  }

  @override
  void close() {
    hooks.closed++;
    inner.close();
  }
}

/// What every client a phone makes to the main server does: [before]
/// runs once ahead of the first request whose path ends with its key;
/// [rewrite] changes each answer; [paths] lists every request.
class _Hooks {
  final Map<String, Future<void> Function()> before = {};
  http.StreamedResponse Function(http.BaseRequest, List<int> body, int status)?
      rewrite;
  final List<String> paths = [];
  int closed = 0;
}

class _Phone {
  _Phone(this.db, this.sync, this.hooks);
  final FhirAntDb db;
  final MainServerSync sync;
  final _Hooks hooks;
}

/// A stream's events as they come, and a wait for the next of a kind.
class _Events {
  _Events(Stream<LiveEvent> stream) {
    subscription = stream.listen(
      (e) {
        all.add(e);
        for (final w in List.of(_waits)) {
          if (w.$1(e)) {
            _waits.remove(w);
            w.$2.complete(e);
          }
        }
      },
      onDone: done.complete,
    );
  }

  // Cancelled by each test, or in tearDown (`listening`).
  // ignore: cancel_subscriptions
  late final StreamSubscription<LiveEvent> subscription;
  final List<LiveEvent> all = [];
  final Completer<void> done = Completer<void>();
  final List<(bool Function(LiveEvent), Completer<LiveEvent>)> _waits = [];

  /// The first event, from now or already come, that [test] accepts.
  Future<T> next<T extends LiveEvent>([
    bool Function(T)? test,
    int after = 0,
  ]) {
    bool accepts(LiveEvent e) => e is T && (test == null || test(e));
    for (final e in all.skip(after)) {
      if (accepts(e)) return Future.value(e as T);
    }
    final c = Completer<LiveEvent>();
    _waits.add((accepts, c));
    return c.future.timeout(const Duration(seconds: 20)).then((e) => e as T);
  }
}

void main() {
  late FhirAntDb mainServerDb;
  late FhirAntServer mainServer;
  late String mainServerBase;
  late String mainServerCertificate;
  late http.Client toMainServer;
  late String mainServerAdmin;
  final phones = <_Phone>[];
  final listening = <_Events>[];
  var handshakeWithin = const Duration(seconds: 10);

  setUp(() async {
    mainServerDb = FhirAntDb(NativeDatabase.memory())
      ..savesSaverInVersion = true;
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
    for (final l in listening) {
      await l.subscription.cancel();
    }
    listening.clear();
    toMainServer.close();
    await mainServer.stop();
    await mainServerDb.close();
    for (final p in phones) {
      await p.db.close();
    }
    phones.clear();
  });

  Future<_Phone> newPhone({
    Duration? quiet,
    Duration? renewBefore,
    Handler Function(Handler)? wrapRouter,
    HttpClient Function(String? certificate)? socketClient,
  }) async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    final server = FhirAntServer(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      keepStorageFree: false,
    );
    final hooks = _Hooks();
    final phone = _Phone(
      db,
      MainServerSync(
        db,
        router: (wrapRouter ?? (h) => h)(server.createRouter().call),
        localBase: Uri.parse('http://127.0.0.1'),
        client: (certificate) =>
            _Hooked(AuditForwarder.pinnedClient(certificate), hooks),
        liveQuiet: quiet ?? const Duration(minutes: 10),
        socketClient: socketClient,
        liveHandshakeWithin: handshakeWithin,
        liveRenewBefore: renewBefore ?? const Duration(minutes: 5),
      ),
      hooks,
    );
    phones.add(phone);
    return phone;
  }

  /// Registers [phone] at the main server and approves [person] on it.
  Future<void> enrol(
    _Phone phone,
    PhonePerson person, {
    String role = 'clinician',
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
        'system_scopes': const [auditForwardScope],
        'device': true,
      }),
    );
    expect(r.statusCode, 201, reason: r.body);
    await expectLater(
      phone.sync.startAsPeople(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        people: [person],
      ),
      throwsA(isA<PersonSignInFailure>()),
    );
    final a = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/phone-people/approve'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'person_id': person.id,
        'client_id': identity.clientId,
        'role': role,
      }),
    );
    expect(a.statusCode, 200, reason: a.body);
  }

  _Events listen(_Phone phone, PhonePerson person) {
    final events = _Events(
      phone.sync.live(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        person: person,
      ),
    );
    listening.add(events);
    return events;
  }

  /// Writes Patient/[id] at the main server through its REST API, as a
  /// person there would, so its live updates go out.
  Future<void> putAbove(String id, String family) async {
    final r = await toMainServer.put(
      Uri.parse('$mainServerBase/Patient/$id'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/fhir+json',
      },
      body: jsonEncode({
        'resourceType': 'Patient',
        'id': id,
        'name': [
          {'family': family},
        ],
      }),
    );
    expect(r.statusCode, anyOf(200, 201), reason: r.body);
  }

  Future<void> deleteAbove(String id) async {
    final r = await toMainServer.delete(
      Uri.parse('$mainServerBase/Patient/$id'),
      headers: {'Authorization': 'Bearer $mainServerAdmin'},
    );
    expect(r.statusCode, anyOf(200, 204), reason: r.body);
  }

  Future<String?> family(FhirAntDb db, String id) async {
    final p = (await db.getResource(fhir.R4ResourceType.Patient, id))?.toJson();
    final names = p?['name'] as List?;
    return names == null ? null : (names.first as Map)['family'] as String?;
  }

  Future<int> versionsHere(FhirAntDb db, String id) async =>
      (await db.getResourceHistory(fhir.R4ResourceType.Patient, id)).length;

  /// A phone listening for [_amina], bound and synced.
  Future<(_Phone, _Events)> boundPhone({
    Duration? quiet,
    Duration? renewBefore,
    Handler Function(Handler)? wrapRouter,
  }) async {
    final b = await newPhone(
      quiet: quiet,
      renewBefore: renewBefore,
      wrapRouter: wrapRouter,
    );
    await enrol(b, _amina);
    final events = listen(b, _amina);
    await events.next<LiveConnected>();
    await events.next<LiveSynced>();
    return (b, events);
  }

  test('a record written at the main server reaches a listening phone',
      () async {
    final (b, events) = await boundPhone();
    final seen = events.all.length;
    await putAbove('p1', 'Okello');
    final applied = await events.next<LiveApplied>((e) => true, seen);
    expect(applied.keys, ['Patient/p1']);
    expect(await family(b.db, 'p1'), 'Okello');
    await putAbove('p1', 'Okello-Ojok');
    await events.next<LiveApplied>(
      (e) => e.keys.isNotEmpty,
      events.all.indexOf(applied) + 1,
    );
    expect(await family(b.db, 'p1'), 'Okello-Ojok');
    expect(events.all.whereType<LiveSyncNeeded>(), isEmpty);
  });

  test('what changed before the bind comes with the sync after it', () async {
    final b = await newPhone();
    await enrol(b, _amina);
    await putAbove('p1', 'Before');
    final events = listen(b, _amina);
    final synced = await events.next<LiveSynced>();
    expect(synced.report.writtenHere, 1);
    expect(await family(b.db, 'p1'), 'Before');
    // connected came first.
    expect(events.all.first, isA<LiveConnected>());
  });

  test('a delete at the main server reaches a listening phone', () async {
    final (b, events) = await boundPhone();
    await putAbove('p1', 'Okello');
    await events.next<LiveApplied>((e) => e.keys.isNotEmpty);
    final seen = events.all.length;
    await deleteAbove('p1');
    final applied = await events.next<LiveApplied>((e) => true, seen);
    expect(applied.keys, ['Patient/p1']);
    expect(applied.report.deletedHere, 1);
    expect(await family(b.db, 'p1'), isNull);
  });

  test('a record changed on the phone since it last went up stays', () async {
    final (b, events) = await boundPhone();
    await putAbove('p1', 'Okello');
    await events.next<LiveApplied>((e) => e.keys.isNotEmpty);
    await runZoned(
      () => b.db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'p1',
          'name': [
            {'family': 'Edited on the phone'},
          ],
        }),
      ),
      zoneValues: {savedByZoneKey: _amina.id},
    );
    final seen = events.all.length;
    await putAbove('p1', 'Edited above');
    final applied = await events.next<LiveApplied>((e) => true, seen);
    expect(applied.keys, isEmpty);
    expect(
      applied.report.retryLater,
      ['Patient/p1 (changed here during the sync)'],
    );
    expect(await family(b.db, 'p1'), 'Edited on the phone');
    // It goes up at the next sync, as any change made here.
    final waiting = await b.sync.waitingToSend(mainServer: mainServerBase);
    expect(waiting.map((w) => w.key), contains('Patient/p1'));
  });

  test('an update arriving while the sync runs is held, then taken in order',
      () async {
    final b = await newPhone();
    await enrol(b, _amina);
    await putAbove('p1', 'One');
    // Each sync's first call to the main server writes there twice
    // first: the sync brings the second, and the update for the first,
    // held, comes after it and must not set the record back.
    var armed = true;
    Future<void> twoWrites() async {
      if (!armed) return;
      armed = false;
      await putAbove('p1', 'Two');
      await putAbove('p1', 'Three');
    }

    b.hooks.before[r'$sync-down'] = twoWrites;
    final events = listen(b, _amina);
    final synced = await events.next<LiveSynced>();
    expect(synced.report.writtenHere, 1);
    expect(await family(b.db, 'p1'), 'Three');
    final afterSync = await versionsHere(b.db, 'p1');
    // The two held updates: version 2 is older than the one taken, and
    // version 3 is the one taken; neither writes.
    final first = await events.next<LiveApplied>(
      (e) => true,
      events.all.indexOf(synced) + 1,
    );
    final second = await events.next<LiveApplied>(
      (e) => !identical(e, first),
      events.all.indexOf(first) + 1,
    );
    expect(first.keys, isEmpty);
    expect(second.keys, isEmpty);
    // Held until the sync was done.
    expect(
      events.all.indexWhere((e) => e is LiveApplied),
      greaterThan(events.all.indexOf(synced)),
    );
    expect(await family(b.db, 'p1'), 'Three');
    expect(await versionsHere(b.db, 'p1'), afterSync);
  });

  test(
      'a delete held while the sync ran never removes the record made '
      'again since', () async {
    final b = await newPhone();
    await enrol(b, _amina);
    await putAbove('p1', 'One');
    final first = await b.sync.startAsPeople(
      mainServer: mainServerBase,
      certificate: mainServerCertificate,
      people: [_amina],
    );
    await first!.done;
    expect(await family(b.db, 'p1'), 'One');
    // While the live run's sync runs: deleted above, then made again.
    // The sync brings the record made again; the delete, held, comes
    // after it and must not remove it.
    // Before it reads what changed above, as nothing changed before it.
    var armed = true;
    b.hooks.before['_history'] = () async {
      if (!armed) return;
      armed = false;
      await deleteAbove('p1');
      await putAbove('p1', 'Again');
    };
    final events = listen(b, _amina);
    final synced = await events.next<LiveSynced>();
    final at = events.all.indexOf(synced) + 1;
    final held = await events.next<LiveApplied>((e) => true, at);
    final again = await events.next<LiveApplied>(
      (e) => !identical(e, held),
      events.all.indexOf(held) + 1,
    );
    expect(held.keys, isEmpty);
    expect(again.keys, isEmpty);
    expect(await family(b.db, 'p1'), 'Again');
  });

  test('an update whose record cannot be taken is settled by a sync', () {
    final base = Uri.parse('https://main.example/');
    Map<String, dynamic> bundle(Map<String, dynamic> entry) => {
          'resourceType': 'Bundle',
          'entry': [
            {
              'resource': {'resourceType': 'SubscriptionStatus'},
            },
            entry,
          ],
        };
    // A path of the phone's own server, not a record.
    expect(
      LiveRun.recordIn(
        bundle({
          'request': {'method': 'DELETE', 'url': 'admin/users/2/role'},
          'response': {'status': '204', 'etag': 'W/"2"'},
        }),
        base,
      ),
      isNull,
    );
    expect(
      LiveRun.recordIn(
        bundle({
          'resource': {
            'resourceType': 'admin',
            'id': 'users',
            'meta': {'versionId': '1'},
          },
          'request': {'method': 'PUT', 'url': 'admin/users'},
        }),
        base,
      ),
      isNull,
    );
    // A delete with no version of its own.
    expect(
      LiveRun.recordIn(
        bundle({
          'request': {'method': 'DELETE', 'url': 'Patient/p1'},
          'response': {'status': '204'},
        }),
        base,
      ),
      isNull,
    );
    final delete = LiveRun.recordIn(
      bundle({
        'request': {'method': 'DELETE', 'url': 'Patient/p1'},
        'response': {'status': '204', 'etag': 'W/"4"'},
      }),
      base,
    );
    expect(delete?.key, 'Patient/p1');
    expect(delete?.versionId, '4');
    expect(delete?.json, isNull);
  });

  test('a skipped event number ends the stream with a sync needed', () async {
    final (b, events) = await boundPhone();
    final id = await b.db.liveHereOf(mainServerBase, _amina.id);
    expect(id, isNotNull);
    // An event the phone never hears: counted, not sent.
    await mainServerDb.countLiveEvent(id!);
    await putAbove('p1', 'Okello');
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.gap);
    await events.done.future.timeout(const Duration(seconds: 10));
    expect(await family(b.db, 'p1'), isNull);
  });

  test('a heartbeat whose count is ahead ends the stream: a gap', () async {
    final (b, events) = await boundPhone();
    final id = (await b.db.liveHereOf(mainServerBase, _amina.id))!;
    await mainServerDb.countLiveEvent(id);
    await mainServer.live!.beat();
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.gap);
  });

  test('a heartbeat that agrees keeps the stream open', () async {
    final (_, events) = await boundPhone();
    await mainServer.live!.beat();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(events.all.whereType<LiveSyncNeeded>(), isEmpty);
    expect(events.done.isCompleted, isFalse);
  });

  test('nothing from the main server for too long: heartbeats missed',
      () async {
    final (_, events) = await boundPhone(quiet: const Duration(seconds: 2));
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.heartbeatsMissed);
  });

  test('the person refused on the phone at the main server: access ended',
      () async {
    final (b, events) = await boundPhone();
    final identity = await DeviceIdentity.load(b.db);
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/admin/phone-people/refuse'),
      headers: {
        'Authorization': 'Bearer $mainServerAdmin',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'person_id': _amina.id,
        'client_id': identity.clientId,
      }),
    );
    expect(r.statusCode, 200, reason: r.body);
    await mainServer.live!.beat();
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.accessEnded);
  });

  test('the main server stopping: closed by the server', () async {
    final (_, events) = await boundPhone();
    await mainServer.live!.closeEverything(4004, 'server stopping');
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.serverClosed);
  });

  test('a websocket at another address is never connected to', () async {
    final b = await newPhone();
    await enrol(b, _amina);
    // The main server's answer to the binding token names a websocket
    // elsewhere: the person's token would go with the connection.
    b.hooks.rewrite = (request, body, status) {
      var text = utf8.decode(body);
      if (request.url.path.endsWith(r'$get-ws-binding-token')) {
        text = text.replaceAll('wss://127.0.0.1', 'wss://elsewhere.invalid');
      }
      return http.StreamedResponse(Stream.value(utf8.encode(text)), status);
    };
    final events = listen(b, _amina);
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.refused);
    expect(needed.detail, contains('elsewhere.invalid'));
    expect(events.all.whereType<LiveConnected>(), isEmpty);
  });

  test('one Subscription per person per phone, bound again next time',
      () async {
    final (b, events) = await boundPhone();
    final id = (await b.db.liveHereOf(mainServerBase, _amina.id))!;
    await events.subscription.cancel();
    final again = listen(b, _amina);
    await again.next<LiveConnected>();
    expect(
      await b.db.liveHereOf(mainServerBase, _amina.id),
      id,
    );
    final all = await toMainServer.get(
      Uri.parse('$mainServerBase/Subscription'),
      headers: {'Authorization': 'Bearer $mainServerAdmin'},
    );
    expect((jsonDecode(all.body) as Map)['total'], 1);
  });

  test('a Subscription deleted at the main server is made again', () async {
    final (b, events) = await boundPhone();
    final id = (await b.db.liveHereOf(mainServerBase, _amina.id))!;
    await events.subscription.cancel();
    final d = await toMainServer.delete(
      Uri.parse('$mainServerBase/Subscription/$id'),
      headers: {'Authorization': 'Bearer $mainServerAdmin'},
    );
    expect(d.statusCode, anyOf(200, 204));
    final again = listen(b, _amina);
    await again.next<LiveConnected>();
    final now = await b.db.liveHereOf(mainServerBase, _amina.id);
    expect(now, isNot(id));
    await again.next<LiveSynced>();
    await putAbove('p1', 'Okello');
    await again.next<LiveApplied>((e) => e.keys.isNotEmpty);
  });

  test(
      'signing the person out ends their live updates and deletes the '
      'Subscription at the main server', () async {
    final (b, events) = await boundPhone();
    final id = (await b.db.liveHereOf(mainServerBase, _amina.id))!;
    b.sync.forget(_amina.id);
    await events.next<LiveClosed>();
    await events.done.future.timeout(const Duration(seconds: 10));
    // The delete runs after the close.
    for (var i = 0; i < 50; i++) {
      if (await b.db.liveHereOf(mainServerBase, _amina.id) == null) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await b.db.liveHereOf(mainServerBase, _amina.id), isNull);
    final r = await toMainServer.get(
      Uri.parse('$mainServerBase/Subscription/$id'),
      headers: {'Authorization': 'Bearer $mainServerAdmin'},
    );
    expect(r.statusCode, anyOf(404, 410));
  });

  test('starting live updates again for a person closes the first', () async {
    final (b, events) = await boundPhone();
    final again = listen(b, _amina);
    await events.next<LiveClosed>();
    await again.next<LiveConnected>();
  });

  test('the binding is renewed on the same socket before it ends', () async {
    final (b, events) = await boundPhone(
      renewBefore: const Duration(minutes: 59, seconds: 58),
    );
    await Future<void>.delayed(const Duration(seconds: 4));
    final asked =
        b.hooks.paths.where((p) => p.endsWith(r'$get-ws-binding-token'));
    expect(asked.length, greaterThanOrEqualTo(2));
    final seen = events.all.length;
    await putAbove('p1', 'Okello');
    await events.next<LiveApplied>((e) => e.keys.isNotEmpty, seen);
    expect(events.all.whereType<LiveSyncNeeded>(), isEmpty);
  });

  test('the main server answers the bind again with its count', () async {
    final (b, events) = await boundPhone(
      renewBefore: const Duration(minutes: 59, seconds: 57),
    );
    // Counted, not sent: only the handshake that answers the bind made
    // again on the same socket says so (no heartbeat is sent here).
    final id = (await b.db.liveHereOf(mainServerBase, _amina.id))!;
    await mainServerDb.countLiveEvent(id);
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.gap);
  });

  test('cancelling during the handshake leaves the store free to close',
      () async {
    final b = await newPhone();
    await enrol(b, _amina);
    late final _Events events;
    final cancelled = Completer<void>();
    // Cancelled as the phone asks for its binding token: before the bind.
    b.hooks.before[r'$get-ws-binding-token'] = () async {
      unawaited(events.subscription.cancel().then(cancelled.complete));
    };
    final closedBefore = b.hooks.closed;
    events = listen(b, _amina);
    await cancelled.future.timeout(const Duration(seconds: 20));
    listening.remove(events);
    expect(events.all.whereType<LiveConnected>(), isEmpty);
    expect(await b.db.syncLease(), isNull);
    // The run's client to the main server is closed with it.
    expect(b.hooks.closed, greaterThan(closedBefore));
    await b.db.close();
    phones.remove(b);
  });

  test(
      'cancelling while an update is written waits for it, then the store '
      'closes', () async {
    final gate = Completer<void>();
    var holding = false;
    final entered = Completer<void>();
    Handler hold(Handler inner) => (request) async {
          if (holding && request.method == 'POST' && request.url.path.isEmpty) {
            if (!entered.isCompleted) entered.complete();
            await gate.future;
          }
          return inner(request);
        };
    final (b, events) = await boundPhone(wrapRouter: hold);
    holding = true;
    await putAbove('p1', 'Okello');
    await entered.future.timeout(const Duration(seconds: 20));
    // Written under the store's sync lease, as a sync's writes are.
    expect(await b.db.syncLease(), isNotNull);
    var cancelled = false;
    final cancel = events.subscription.cancel().then((_) => cancelled = true);
    listening.remove(events);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(cancelled, isFalse);
    gate.complete();
    await cancel;
    expect(await b.db.syncLease(), isNull);
    await b.db.close();
    phones.remove(b);
  });

  test('cancelling once the stream has ended still waits for the write',
      () async {
    final gate = Completer<void>();
    var holding = false;
    final entered = Completer<void>();
    Handler hold(Handler inner) => (request) async {
          if (holding && request.method == 'POST' && request.url.path.isEmpty) {
            if (!entered.isCompleted) entered.complete();
            await gate.future;
          }
          return inner(request);
        };
    final (b, events) = await boundPhone(wrapRouter: hold);
    holding = true;
    await putAbove('p1', 'Okello');
    await entered.future.timeout(const Duration(seconds: 20));
    // The main server closes the socket while the update is written; the
    // listener cancels on the end it hears.
    await mainServer.live!.closeEverything(4004, 'server stopping');
    await events.next<LiveSyncNeeded>();
    var cancelled = false;
    final cancel = events.subscription.cancel().then((_) => cancelled = true);
    listening.remove(events);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cancelled, isFalse);
    gate.complete();
    await cancel;
    expect(await b.db.syncLease(), isNull);
    await b.db.close();
    phones.remove(b);
  });

  test('a second phone hears what the first sends up, with no sync', () async {
    final a = await newPhone();
    await enrol(a, _okot);
    final (b, events) = await boundPhone();
    await runZoned(
      () => a.db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'p9',
          'name': [
            {'family': 'From the other phone'},
          ],
        }),
      ),
      zoneValues: {savedByZoneKey: _okot.id},
    );
    final seen = events.all.length;
    final job = await a.sync.startAsPeople(
      mainServer: mainServerBase,
      certificate: mainServerCertificate,
      people: [_okot],
    );
    await job!.done;
    expect(job.error, isNull);
    final applied = await events.next<LiveApplied>((e) => true, seen);
    expect(applied.keys, ['Patient/p9']);
    expect(await family(b.db, 'p9'), 'From the other phone');
    // Once per record.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(
      events.all.skip(seen).whereType<LiveApplied>().length,
      1,
    );
  });

  test('a read-only account hears what it may read, like everyone', () async {
    final b = await newPhone();
    await enrol(b, _amina, role: 'readonly');
    final events = listen(b, _amina);
    await events.next<LiveSynced>();
    final seen = events.all.length;
    await putAbove('p1', 'Okello');
    final applied = await events.next<LiveApplied>((e) => true, seen);
    expect(applied.keys, ['Patient/p1']);
    expect(await family(b.db, 'p1'), 'Okello');
  });

  test(
      'a registration clerk hears of patients and their own staff record, '
      'nothing else', () async {
    final b = await newPhone();
    await enrol(b, _amina, role: 'registration');
    final events = listen(b, _amina);
    try {
      await events.next<LiveSynced>();
    } on TimeoutException {
      fail('${events.all}');
    }
    Future<void> putResource(Map<String, dynamic> json) async {
      final r = await toMainServer.put(
        Uri.parse('$mainServerBase/${json['resourceType']}/${json['id']}'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/fhir+json',
        },
        body: jsonEncode(json),
      );
      expect(r.statusCode, anyOf(200, 201), reason: r.body);
    }

    Map<String, dynamic> staff(PhonePerson p, String id) => {
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            {'system': personIdSystem, 'value': p.id},
          ],
        };
    var seen = events.all.length;
    // Written in this order: what she may not read comes first, so the
    // one she hears next shows it was passed over.
    await putResource({
      'resourceType': 'Observation',
      'id': 'o1',
      'status': 'final',
      'code': {'text': 'Weight'},
    });
    await putResource(staff(_okot, _okotId));
    // Made by the administrator at her id, before it carries her person
    // id: hers to read, so she hears of it (review 2026-12-31: what she
    // may write, she reads, live updates included).
    await putResource({
      'resourceType': 'Practitioner',
      'id': _aminaId,
      'name': [
        {'text': 'Amina, made by the administrator'},
      ],
    });
    var applied = await events.next<LiveApplied>(
      (e) => e.keys.isNotEmpty,
      seen,
    );
    expect(applied.keys, ['Practitioner/$_aminaId']);
    seen = events.all.indexOf(applied) + 1;
    await putResource(staff(_amina, _aminaId));
    applied = await events.next<LiveApplied>(
      (e) => e.keys.isNotEmpty,
      seen,
    );
    expect(applied.keys, ['Practitioner/$_aminaId']);
    seen = events.all.indexOf(applied) + 1;
    await putAbove('p1', 'Okello');
    applied = await events.next<LiveApplied>((e) => e.keys.isNotEmpty, seen);
    expect(applied.keys, ['Patient/p1']);
    expect(
      [
        for (final e in events.all.whereType<LiveApplied>()) ...e.keys,
      ],
      isNot(
        anyOf(
          contains('Observation/o1'),
          contains('Practitioner/$_okotId'),
        ),
      ),
    );
    expect(
      await b.db.getResource(fhir.R4ResourceType.Observation, 'o1'),
      isNull,
    );
    expect(
      await b.db.getResource(fhir.R4ResourceType.Practitioner, _okotId),
      isNull,
    );
    // Another clerk may not bind to Amina's Subscription.
    final c = await newPhone();
    await enrol(c, _okot, role: 'registration');
    final okot = await personGrantAt(
      toMainServer,
      Uri.parse('$mainServerBase/'),
      await DeviceIdentity.load(c.db),
      _okot,
    );
    final subscriptions = await mainServerDb.search(
      resourceType: fhir.R4ResourceType.Subscription,
    );
    expect(subscriptions, hasLength(1));
    final id = subscriptions.single.id!.valueString;
    final r = await toMainServer.post(
      Uri.parse('$mainServerBase/Subscription/$id/\$get-ws-binding-token'),
      headers: {'Authorization': 'Bearer ${okot.token}'},
    );
    expect(r.statusCode, 403, reason: r.body);
    expect(r.body, contains('not your own'));
  });

  test('a main server that cannot be reached is not a refusal', () async {
    final b = await newPhone();
    final events = _Events(
      b.sync.live(
        mainServer: 'https://127.0.0.1:1',
        certificate: mainServerCertificate,
        person: _amina,
      ),
    );
    listening.add(events);
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.unreachable);
  });

  test('a websocket that will not open is not a refusal', () async {
    final b = await newPhone();
    await enrol(b, _amina);
    b.hooks.rewrite = (request, body, status) {
      var text = utf8.decode(body);
      if (request.url.path.endsWith(r'$get-ws-binding-token')) {
        text = text.replaceAll('/ws"', '/no-socket-here"');
      }
      return http.StreamedResponse(Stream.value(utf8.encode(text)), status);
    };
    final events = listen(b, _amina);
    final needed = await events.next<LiveSyncNeeded>();
    expect(needed.reason, LiveSyncReason.unreachable);
    expect(needed.detail, contains('could not connect'));
  });

  test('a server error is not a refusal; a no is', () async {
    final b = await newPhone();
    await enrol(b, _amina);
    var status = 503;
    b.hooks.rewrite = (request, body, answered) => http.StreamedResponse(
          Stream.value(body),
          request.url.path.endsWith(r'$get-ws-binding-token')
              ? status
              : answered,
        );
    final busy = listen(b, _amina);
    expect(
      (await busy.next<LiveSyncNeeded>()).reason,
      LiveSyncReason.unreachable,
    );
    status = 400;
    final no = listen(b, _amina);
    expect(
      (await no.next<LiveSyncNeeded>()).reason,
      LiveSyncReason.refused,
    );
  });

  test('why a failure ends the run', () {
    expect(
      LiveRun.reasonFor(http.ClientException('down')),
      LiveSyncReason.unreachable,
    );
    expect(
      LiveRun.reasonFor(const SocketException('down')),
      LiveSyncReason.unreachable,
    );
    expect(
      LiveRun.reasonFor(TimeoutException('slow')),
      LiveSyncReason.unreachable,
    );
    expect(
      LiveRun.reasonFor(PersonSignInFailure('no', status: 403)),
      LiveSyncReason.refused,
    );
    expect(
      LiveRun.reasonFor(PersonSignInFailure('busy', status: 503)),
      LiveSyncReason.unreachable,
    );
    expect(
      LiveRun.reasonFor(PersonSignInFailure('signed out')),
      LiveSyncReason.refused,
    );
  });

  test('cancelling once the stream has ended waits for the sync it started',
      () async {
    final b = await newPhone();
    await enrol(b, _amina);
    final gate = Completer<void>();
    // The run's sync, as it reads what changed above, is held; the main
    // server ends the socket meanwhile.
    b.hooks.before['_history'] = () async {
      await mainServer.live!.closeEverything(4004, 'server stopping');
      await gate.future;
    };
    final events = listen(b, _amina);
    await events.next<LiveSyncNeeded>();
    var cancelled = false;
    final cancel = events.subscription.cancel().then((_) => cancelled = true);
    listening.remove(events);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cancelled, isFalse);
    expect(await b.db.syncLease(), isNotNull);
    gate.complete();
    await cancel;
    expect(await b.db.syncLease(), isNull);
    await b.db.close();
    phones.remove(b);
  });

  group('a phone waiting for approval (watchApprovals)', () {
    /// Registers [phone] at the main server, for its access log alone, as
    /// the QR code does, and asks for [person] there: they wait.
    Future<String> registerAndAsk(_Phone phone, PhonePerson person) async {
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
      await expectLater(
        phone.sync.startAsPeople(
          mainServer: mainServerBase,
          certificate: mainServerCertificate,
          people: [person],
        ),
        throwsA(
          isA<PersonSignInFailure>().having(
            (f) => f.people[person.id]?.reason ?? f.reason,
            'reason',
            PersonSignInReason.waiting,
          ),
        ),
      );
      return identity.clientId;
    }

    _Nudges watch(_Phone phone) {
      final nudges = _Nudges(
        phone.sync.watchApprovals(
          mainServer: mainServerBase,
          certificate: mainServerCertificate,
        ),
      );
      addTearDown(nudges.subscription.cancel);
      return nudges;
    }

    test('a waiting person signs in as soon as an administrator approves',
        () async {
      final b = await newPhone();
      final clientId = await registerAndAsk(b, _amina);
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      final approvedAt = DateTime.now();
      final a = await toMainServer.post(
        Uri.parse('$mainServerBase/admin/phone-people/approve'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'person_id': _amina.id, 'client_id': clientId}),
      );
      expect(a.statusCode, 200, reason: a.body);
      await nudges.next<NudgeChanged>();
      final heardIn = DateTime.now().difference(approvedAt);
      printOnFailure('approval heard in ${heardIn.inMilliseconds} ms');
      expect(heardIn, lessThan(const Duration(seconds: 5)));
      final job = await b.sync.startAsPeople(
        mainServer: mainServerBase,
        certificate: mainServerCertificate,
        people: [_amina],
      );
      expect(job, isNotNull);
      await job!.done;
      expect(job.error, isNull);
    });

    test('a phone the main server does not know is refused', () async {
      final b = await newPhone();
      final nudges = watch(b);
      final ended = await nudges.next<NudgeEnded>();
      expect(ended.reason, LiveSyncReason.refused, reason: ended.detail);
    });

    test('a phone removed while it listens ends with access ended', () async {
      final b = await newPhone();
      final clientId = await registerAndAsk(b, _amina);
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      final d = await toMainServer.delete(
        Uri.parse(
          '$mainServerBase/admin/clients/${Uri.encodeComponent(clientId)}',
        ),
        headers: {'Authorization': 'Bearer $mainServerAdmin'},
      );
      expect(d.statusCode, anyOf(200, 204), reason: d.body);
      await mainServer.live!.beat();
      final ended = await nudges.next<NudgeEnded>();
      expect(ended.reason, LiveSyncReason.accessEnded, reason: ended.detail);
    });

    test('cancelling closes the socket at the main server', () async {
      final b = await newPhone();
      final clientId = await registerAndAsk(b, _amina);
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      final ids = await mainServerDb.liveSubscriptionsOwnedBy(
        LiveUpdates.deviceOwner(clientId, LiveUpdates.phonePeopleTopicUrl),
      );
      expect(ids, hasLength(1));
      expect(mainServer.live!.socketsFor(ids.single), 1);
      await nudges.subscription.cancel();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (mainServer.live!.socketsFor(ids.single) != 0) {
        if (DateTime.now().isAfter(deadline)) fail('socket still bound');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(b.hooks.closed, greaterThan(0));
    });

    test('nothing from the main server for too long ends it', () async {
      final b = await newPhone(quiet: const Duration(seconds: 1));
      await registerAndAsk(b, _amina);
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      final ended = await nudges.next<NudgeEnded>();
      expect(ended.reason, LiveSyncReason.heartbeatsMissed);
    });

    test('a heartbeat that counts an event not heard is a change', () async {
      final b = await newPhone();
      final clientId = await registerAndAsk(b, _amina);
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      final ids = await mainServerDb.liveSubscriptionsOwnedBy(
        LiveUpdates.deviceOwner(clientId, LiveUpdates.phonePeopleTopicUrl),
      );
      // Counted at the main server, never sent.
      await mainServerDb.countLiveEvent(ids.single);
      await mainServer.live!.beat();
      await nudges.next<NudgeChanged>();
    });

    test('it binds again before its binding ends, and still hears', () async {
      // Renewed at once: the binding lasts an hour.
      final b = await newPhone(renewBefore: const Duration(hours: 2));
      final clientId = await registerAndAsk(b, _amina);
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (b.hooks.paths
              .where((p) => p.endsWith(r'$get-ws-binding-token'))
              .length <
          2) {
        if (DateTime.now().isAfter(deadline)) fail('not bound again');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final a = await toMainServer.post(
        Uri.parse('$mainServerBase/admin/phone-people/approve'),
        headers: {
          'Authorization': 'Bearer $mainServerAdmin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'person_id': _amina.id, 'client_id': clientId}),
      );
      expect(a.statusCode, 200, reason: a.body);
      await nudges.next<NudgeChanged>();
    });

    test('a sign-in the main server no longer takes is made again once',
        () async {
      final b = await newPhone();
      await registerAndAsk(b, _amina);
      var refused = false;
      b.hooks.rewrite = (request, body, status) {
        if (!refused && request.url.path.endsWith('Subscription')) {
          refused = true;
          return http.StreamedResponse(Stream.value(utf8.encode('{}')), 401);
        }
        return http.StreamedResponse(Stream.value(body), status);
      };
      final signInsBefore =
          b.hooks.paths.where((p) => p.endsWith('/auth/token')).length;
      final nudges = watch(b);
      await nudges.next<NudgeConnected>();
      expect(
        b.hooks.paths.where((p) => p.endsWith('/auth/token')).length,
        signInsBefore + 2,
      );
    });

    test('a websocket named at another server is refused', () async {
      final b = await newPhone();
      await registerAndAsk(b, _amina);
      b.hooks.rewrite = (request, body, status) {
        if (request.url.path.endsWith(r'$get-ws-binding-token')) {
          final text = utf8
              .decode(body)
              .replaceAll('wss://127.0.0.1:', 'wss://elsewhere.invalid:');
          return http.StreamedResponse(Stream.value(utf8.encode(text)), status);
        }
        return http.StreamedResponse(Stream.value(body), status);
      };
      final nudges = watch(b);
      final ended = await nudges.next<NudgeEnded>();
      expect(ended.reason, LiveSyncReason.refused);
      expect(ended.detail, contains('elsewhere.invalid'));
    });

    test('listening again keeps one Subscription at the main server', () async {
      final b = await newPhone();
      final clientId = await registerAndAsk(b, _amina);
      final first = watch(b);
      await first.next<NudgeConnected>();
      await first.subscription.cancel();
      final second = watch(b);
      await second.next<NudgeConnected>();
      final ids = await mainServerDb.liveSubscriptionsOwnedBy(
        LiveUpdates.deviceOwner(clientId, LiveUpdates.phonePeopleTopicUrl),
      );
      expect(ids, hasLength(1));
    });
  });

  group('a main server that stops answering', () {
    // A TLS server that takes the websocket's upgrade request and never
    // answers it.
    late SecureServerSocket silent;
    final held = <SecureSocket>[];
    final dropped = <SecureSocket>[];
    setUp(() async {
      handshakeWithin = const Duration(seconds: 2);
      final tls = generateTlsIdentity();
      silent = (await SecureServerSocket.bind(
        '127.0.0.1',
        0,
        SecurityContext()
          ..useCertificateChainBytes(utf8.encode(tls.certificatePem))
          ..usePrivateKeyBytes(utf8.encode(tls.privateKeyPem)),
      ))
        ..listen((s) {
          held.add(s);
          s.listen(
            (_) {},
            onError: (_) {},
            onDone: () => dropped.add(s),
          );
        });
    });
    tearDown(() async {
      handshakeWithin = const Duration(seconds: 10);
      for (final s in held) {
        s.destroy();
      }
      held.clear();
      dropped.clear();
      await silent.close();
    });

    HttpClient toSilent(String? certificate) =>
        AuditForwarder.pinnedHttpClient(certificate)
          ..connectionFactory =
              (uri, proxyHost, proxyPort) => SecureSocket.startConnect(
                    '127.0.0.1',
                    silent.port,
                    onBadCertificate: (_) => true,
                  );

    test('a websocket upgrade never answered ends the run unreachable',
        () async {
      final b = await newPhone(socketClient: toSilent);
      await enrol(b, _amina);
      final events = listen(b, _amina);
      final needed = await events.next<LiveSyncNeeded>();
      expect(needed.reason, LiveSyncReason.unreachable);
    });

    test('cancelling while the upgrade waits ends at once', () async {
      handshakeWithin = const Duration(minutes: 5);
      final b = await newPhone(socketClient: toSilent);
      await enrol(b, _amina);
      final events = listen(b, _amina);
      // The request for the upgrade has reached the silent server.
      while (held.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      listening.remove(events);
      await events.subscription.cancel().timeout(const Duration(seconds: 5));
    });

    test('signing out while the upgrade waits drops the connection', () async {
      handshakeWithin = const Duration(minutes: 5);
      final b = await newPhone(socketClient: toSilent);
      await enrol(b, _amina);
      final events = listen(b, _amina);
      while (held.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      // Held: the end is not delivered, so nothing cancels the stream.
      events.subscription.pause();
      b.sync.forget(_amina.id);
      final until = DateTime.now().add(const Duration(seconds: 5));
      while (dropped.isEmpty && DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(dropped, isNotEmpty);
      events.subscription.resume();
      await events.next<LiveClosed>();
    });

    test('a request never answered ends the run unreachable', () async {
      final b = await newPhone();
      await enrol(b, _amina);
      final never = Completer<void>();
      b.hooks.before[r'$get-ws-binding-token'] = () => never.future;
      final events = listen(b, _amina);
      final needed = await events.next<LiveSyncNeeded>();
      expect(needed.reason, LiveSyncReason.unreachable);
      expect(needed.detail, contains('TimeoutException'));
    });
  });

  test('too many requests is worth trying again; other 4xx are not', () {
    expect(
      LiveRun.reasonFor(PersonSignInFailure('slow down', status: 429)),
      LiveSyncReason.unreachable,
    );
    expect(
      LiveRun.reasonFor(PersonSignInFailure('no', status: 401)),
      LiveSyncReason.refused,
    );
  });

  test('version ids compare as numbers', () {
    expect(versionAfter('10', '9'), isTrue);
    expect(versionAfter('9', '10'), isFalse);
    expect(versionAfter('3', '3'), isFalse);
  });
}

/// A device's listening events as they come, and a wait for the next of a
/// kind.
class _Nudges {
  _Nudges(Stream<NudgeEvent> stream) {
    subscription = stream.listen((e) {
      all.add(e);
      for (final w in List.of(_waits)) {
        if (w.$1(e)) {
          _waits.remove(w);
          w.$2.complete(e);
        }
      }
    });
  }

  // Cancelled by each test, or at its tear-down.
  // ignore: cancel_subscriptions
  late final StreamSubscription<NudgeEvent> subscription;
  final List<NudgeEvent> all = [];
  final List<(bool Function(NudgeEvent), Completer<NudgeEvent>)> _waits = [];

  /// The first event of type [T], from now or already come.
  Future<T> next<T extends NudgeEvent>() {
    for (final e in all) {
      if (e is T) return Future.value(e);
    }
    final c = Completer<NudgeEvent>();
    _waits.add(((NudgeEvent e) => e is T, c));
    return c.future.timeout(const Duration(seconds: 20)).then((e) => e as T);
  }
}
