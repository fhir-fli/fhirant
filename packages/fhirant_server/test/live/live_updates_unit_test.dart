import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// [LiveUpdates] without a socket: the binding's clock, the bind message's
/// forms, and the patient-confined reader.
void main() {
  late FhirAntDb db;
  late DateTime now;
  late LiveUpdates live;
  late Principal nurse;
  late Map<String, dynamic> payload;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    now = DateTime.utc(2026, 12, 21, 12);
    live = LiveUpdates(db, clock: () => now);
    final id = await db.createUser(
      username: 'nurse',
      passwordHash: 'x',
      salt: 'x',
      scopes: jsonEncode(['user/*.*']),
    );
    final account = (await db.getUserById(id))!;
    nurse = Principal(
      userId: account.id,
      username: account.username,
      role: account.role,
      scopes: const ['user/*.*'],
    );
    payload = {
      'sub': account.accountKey,
      'scope': 'user/*.*',
      'gen': account.tokenGeneration,
    };
    await db.saveResource(_subscription('s1'));
    await live.recordOwner('s1', nurse);
  });

  tearDown(() => db.close());

  Future<String> token() async {
    final issued = await live.issue(
      subscriptionId: 's1',
      principal: nurse,
      payload: payload,
      tokenHash: 'h',
      base: 'https://main/',
      websocketUrl: 'wss://main/ws',
    );
    final parameters = issued.parameters!['parameter'] as List;
    return (parameters.first as Map)['valueString'] as String;
  }

  test('each written form of the bind is read', () {
    expect(LiveUpdates.bindTokenIn('bind-with-token abc'), 'abc');
    expect(LiveUpdates.bindTokenIn('bind-with-token: abc'), 'abc');
    expect(
      LiveUpdates.bindTokenIn(
        '{"type": "bind-with-token", "payload": {"token": "abc"}}',
      ),
      'abc',
    );
    expect(LiveUpdates.bindTokenIn('bind-with-tokenabc'), isNull);
    expect(LiveUpdates.bindTokenIn('bind s1'), isNull);
    expect(LiveUpdates.bindTokenIn('{"type": "ping"}'), isNull);
  });

  test('a token not used within its hour binds nothing', () async {
    final t = await token();
    now = now.add(const Duration(minutes: 61));
    final sink = _Sink();
    await live.handleMessage('bind-with-token $t', sink, connectedAs: nurse);
    expect(sink.sent, isEmpty);
    expect(live.socketsFor('s1'), 0);
  });

  test('a token used by a socket opened by someone else binds nothing',
      () async {
    final t = await token();
    final sink = _Sink();
    final stranger = Principal(
      userId: nurse.userId + 100,
      username: 'stranger',
      role: 'clinician',
      scopes: const ['user/*.*'],
    );
    await live.handleMessage('bind-with-token $t', sink, connectedAs: stranger);
    expect(sink.sent, isEmpty);
    await live.handleMessage('bind-with-token $t', sink, connectedAs: nurse);
    expect(sink.sent, isEmpty, reason: 'the token was used up');
  });

  test('the same person from another phone gets no token', () async {
    final phoneA = Principal(
      userId: nurse.userId,
      username: nurse.username,
      role: nurse.role,
      scopes: nurse.scopes,
      clientId: 'phone-a',
    );
    await db.saveResource(_subscription('s3'));
    await live.recordOwner('s3', phoneA);
    Future<String?> refusedFrom(String? client) async => (await live.issue(
          subscriptionId: 's3',
          principal: phoneA,
          payload: {...payload, if (client != null) 'client_id': client},
          tokenHash: 'h',
          base: 'https://main/',
          websocketUrl: 'wss://main/ws',
        ))
            .refused;
    expect(await refusedFrom('phone-a'), isNull);
    expect(await refusedFrom('phone-b'), isNotNull);
    expect(await refusedFrom(null), isNotNull);
  });

  test("another person's update leaves the owner as it was", () async {
    final before = await db.liveOwnerOf('s1');
    final b = await db.createUser(
      username: 'bertha',
      passwordHash: 'x',
      salt: 'x',
      scopes: jsonEncode(['user/*.*']),
    );
    await live.recordOwner(
      's1',
      Principal(
        userId: b,
        username: 'bertha',
        role: 'clinician',
        scopes: const ['user/*.*'],
      ),
    );
    expect(await db.liveOwnerOf('s1'), before);
  });

  test('a binding not renewed within the hour is closed', () async {
    final sink = _Sink();
    await live.handleMessage(
      'bind-with-token ${await token()}',
      sink,
      connectedAs: nurse,
    );
    expect(sink.sent, hasLength(1));
    now = now.add(const Duration(minutes: 59));
    await live.beat();
    expect(sink.closedWith, isNull);
    now = now.add(const Duration(minutes: 2));
    await live.beat();
    expect(sink.closedWith, LiveClose.bindingExpired);
  });

  test('binding again on the same socket renews the hour', () async {
    final sink = _Sink();
    await live.handleMessage(
      'bind-with-token ${await token()}',
      sink,
      connectedAs: nurse,
    );
    now = now.add(const Duration(minutes: 55));
    await live.handleMessage(
      'bind-with-token ${await token()}',
      sink,
      connectedAs: nurse,
    );
    now = now.add(const Duration(minutes: 10));
    await live.beat();
    expect(sink.closedWith, isNull);
  });

  test('after a restore every socket is closed', () async {
    final sink = _Sink();
    await live.handleMessage(
      'bind-with-token ${await token()}',
      sink,
      connectedAs: nurse,
    );
    await live.closeEverything(LiveClose.storeRestored, 'store restored');
    expect(sink.closedWith, LiveClose.storeRestored);
    expect(live.socketsFor('s1'), 0);
  });

  test("a patient's phone hears of its records alone, and of one that left",
      () async {
    final id = await db.createUser(
      username: 'pat',
      passwordHash: 'x',
      salt: 'x',
      role: 'patient',
      scopes: jsonEncode(['patient/*.*']),
      patientId: 'p1',
    );
    final account = (await db.getUserById(id))!;
    final reader = Principal(
      userId: account.id,
      username: account.username,
      role: account.role,
      scopes: const ['patient/*.*'],
      patientId: 'p1',
    );
    await db.saveResource(_subscription('s2'));
    await live.recordOwner('s2', reader);
    final issued = await live.issue(
      subscriptionId: 's2',
      principal: reader,
      payload: {
        'sub': account.accountKey,
        'scope': 'patient/*.*',
        'gen': account.tokenGeneration,
      },
      tokenHash: 'h2',
      base: 'https://main/',
      websocketUrl: 'wss://main/ws',
    );
    final t = ((issued.parameters!['parameter'] as List).first
        as Map)['valueString'] as String;
    final sink = _Sink();
    await live.handleMessage('bind-with-token $t', sink, connectedAs: reader);
    final subscription = (await db.getResource(
      fhir.R4ResourceType.Subscription,
      's2',
    ))! as fhir.Subscription;
    // Each change is written to the store first, then delivered, as the
    // service does; the version delivered is the one written.
    Future<Map<String, dynamic>> write(String oid, String patient) async =>
        (await db.saveResource(
          fhir.Resource.fromJson({
            'resourceType': 'Observation',
            'id': oid,
            'status': 'final',
            'code': {'text': 'x'},
            'subject': {'reference': 'Patient/$patient'},
          }),
        ))
            .toJson();
    Future<void> deliver(String key, Map<String, dynamic>? resource) =>
        live.deliver(subscription, (key: key, resource: resource));

    // Another patient's record: neither sent nor counted.
    await deliver('Observation/o2', await write('o2', 'p2'));
    expect(sink.sent, hasLength(1), reason: 'the handshake alone');
    expect(await db.liveEventsOf('s2'), 0);

    // The patient's own record: sent, number 1.
    await deliver('Observation/o1', await write('o1', 'p1'));
    expect(sink.sent, hasLength(2));
    expect(await db.liveEventsOf('s2'), 1);

    // Moved to another patient: counted, so the phone sees the gap and
    // syncs, and not sent.
    await deliver('Observation/o1', await write('o1', 'p2'));
    expect(sink.sent, hasLength(2));
    expect(await db.liveEventsOf('s2'), 2);

    // Another patient's record deleted: neither sent nor counted.
    await db.deleteResource(fhir.R4ResourceType.Observation, 'o2');
    await deliver('Observation/o2', null);
    expect(sink.sent, hasLength(2));
    expect(await db.liveEventsOf('s2'), 2);

    // The patient's own record deleted: sent.
    await deliver('Observation/o3', await write('o3', 'p1'));
    await db.deleteResource(fhir.R4ResourceType.Observation, 'o3');
    await deliver('Observation/o3', null);
    expect(sink.sent, hasLength(4));
    expect(await db.liveEventsOf('s2'), 4);
    final last = jsonDecode(sink.sent.last! as String) as Map;
    expect(((last['entry'] as List)[1] as Map)['request'], {
      'method': 'DELETE',
      'url': 'Observation/o3',
    });
  });

  test("a patient's record moved twice, or deleted and made again, is told",
      () async {
    final id = await db.createUser(
      username: 'pat',
      passwordHash: 'x',
      salt: 'x',
      role: 'patient',
      scopes: jsonEncode(['patient/*.*']),
      patientId: 'p1',
    );
    final account = (await db.getUserById(id))!;
    final reader = Principal(
      userId: account.id,
      username: account.username,
      role: account.role,
      scopes: const ['patient/*.*'],
      patientId: 'p1',
    );
    await db.saveResource(_subscription('s2'));
    await live.recordOwner('s2', reader);
    final subscription = (await db.getResource(
      fhir.R4ResourceType.Subscription,
      's2',
    ))! as fhir.Subscription;
    Future<Map<String, dynamic>> write(String oid, String patient) async =>
        (await db.saveResource(
          fhir.Resource.fromJson({
            'resourceType': 'Observation',
            'id': oid,
            'status': 'final',
            'code': {'text': 'x'},
            'subject': {'reference': 'Patient/$patient'},
          }),
        ))
            .toJson();
    Future<void> deliver(String key, Map<String, dynamic>? resource) =>
        live.deliver(subscription, (key: key, resource: resource));

    await deliver('Observation/o1', await write('o1', 'p1'));
    expect(await db.liveEventsOf('s2'), 1);
    // One Bundle moves it twice; only its last write is told.
    await write('o1', 'q');
    await deliver('Observation/o1', await write('o1', 'q'));
    expect(await db.liveEventsOf('s2'), 2, reason: 'the gap makes it sync');

    // Deleted, made again for another patient, deleted again, all before
    // the queue reaches the first delete.
    await deliver('Observation/o4', await write('o4', 'p1'));
    expect(await db.liveEventsOf('s2'), 3);
    await db.deleteResource(fhir.R4ResourceType.Observation, 'o4');
    final again = await write('o4', 'q');
    await db.deleteResource(fhir.R4ResourceType.Observation, 'o4');
    await deliver('Observation/o4', null);
    await deliver('Observation/o4', again);
    await deliver('Observation/o4', null);
    expect(await db.liveEventsOf('s2'), 6);
  });

  test('an account widened since the Subscription was made hears the more',
      () async {
    final id = await db.createUser(
      username: 'narrow',
      passwordHash: 'x',
      salt: 'x',
      scopes: jsonEncode(['user/Patient.r']),
    );
    var account = (await db.getUserById(id))!;
    await db.saveResource(_subscription('s3'));
    await live.recordOwner(
      's3',
      Principal(
        userId: account.id,
        username: account.username,
        role: account.role,
        scopes: const ['user/Patient.r'],
      ),
    );
    await db.customStatement(
      'UPDATE users SET scopes = ? WHERE id = ?',
      [
        jsonEncode(['user/*.*']),
        id,
      ],
    );
    await db.bumpTokenGeneration(id);
    account = (await db.getUserById(id))!;
    final issued = await live.issue(
      subscriptionId: 's3',
      principal: nurse,
      payload: {
        'sub': account.accountKey,
        'scope': 'user/*.*',
        'gen': account.tokenGeneration,
      },
      tokenHash: 'hw',
      base: 'https://main/',
      websocketUrl: 'wss://main/ws',
    );
    final t = ((issued.parameters!['parameter'] as List).first
        as Map)['valueString'] as String;
    final sink = _Sink();
    await live.handleMessage(
      'bind-with-token $t',
      sink,
      connectedAs: Principal(
        userId: account.id,
        username: account.username,
        role: account.role,
        scopes: const ['user/*.*'],
      ),
    );
    expect(sink.sent, hasLength(1), reason: 'the handshake');
    final subscription = (await db.getResource(
      fhir.R4ResourceType.Subscription,
      's3',
    ))! as fhir.Subscription;
    await live.deliver(
      subscription,
      (
        key: 'Observation/o8',
        resource: {
          'resourceType': 'Observation',
          'id': 'o8',
          'status': 'final',
          'code': {'text': 'x'},
        },
      ),
    );
    expect(await db.liveEventsOf('s3'), 1);
    expect(sink.sent, hasLength(2));
  });

  test("a patient's phone hears of a Patient record linked to them", () async {
    final id = await db.createUser(
      username: 'pat2',
      passwordHash: 'x',
      salt: 'x',
      role: 'patient',
      scopes: jsonEncode(['patient/*.*']),
      patientId: 'p1',
    );
    final account = (await db.getUserById(id))!;
    await db.saveResource(_subscription('s4'));
    await live.recordOwner(
      's4',
      Principal(
        userId: account.id,
        username: account.username,
        role: account.role,
        scopes: const ['patient/*.*'],
        patientId: 'p1',
      ),
    );
    final subscription = (await db.getResource(
      fhir.R4ResourceType.Subscription,
      's4',
    ))! as fhir.Subscription;
    final linked = (await db.saveResource(
      fhir.Resource.fromJson({
        'resourceType': 'Patient',
        'id': 'pB',
        'link': [
          {
            'other': {'reference': 'Patient/p1'},
            'type': 'seealso',
          },
        ],
      }),
    ))
        .toJson();
    await live.deliver(subscription, (key: 'Patient/pB', resource: linked));
    expect(await db.liveEventsOf('s4'), 1);
    // A version-specific link, as the store's index reads it.
    final versioned = (await db.saveResource(
      fhir.Resource.fromJson({
        'resourceType': 'Patient',
        'id': 'pD',
        'link': [
          {
            'other': {'reference': 'Patient/p1/_history/1'},
            'type': 'seealso',
          },
        ],
      }),
    ))
        .toJson();
    await live.deliver(subscription, (key: 'Patient/pD', resource: versioned));
    expect(await db.liveEventsOf('s4'), 2);
    final unlinked = (await db.saveResource(
      fhir.Resource.fromJson({'resourceType': 'Patient', 'id': 'pC'}),
    ))
        .toJson();
    await live.deliver(subscription, (key: 'Patient/pC', resource: unlinked));
    expect(await db.liveEventsOf('s4'), 2);
  });

  test('a socket hears only what its own session may read', () async {
    final narrow = {...payload, 'scope': 'user/Patient.r'};
    final issued = await live.issue(
      subscriptionId: 's1',
      principal: nurse,
      payload: narrow,
      tokenHash: 'hn',
      base: 'https://main/',
      websocketUrl: 'wss://main/ws',
    );
    final t = ((issued.parameters!['parameter'] as List).first
        as Map)['valueString'] as String;
    final sink = _Sink();
    await live.handleMessage('bind-with-token $t', sink, connectedAs: nurse);
    final subscription = (await db.getResource(
      fhir.R4ResourceType.Subscription,
      's1',
    ))! as fhir.Subscription;
    await live.deliver(
      subscription,
      (
        key: 'Observation/o9',
        resource: {
          'resourceType': 'Observation',
          'id': 'o9',
          'status': 'final',
          'code': {'text': 'x'},
        },
      ),
    );
    expect(sink.sent, hasLength(1), reason: 'the handshake alone');
    expect(await db.liveEventsOf('s1'), 1, reason: 'counted: the gap');
    await live.deliver(
      subscription,
      (key: 'Patient/p9', resource: {'resourceType': 'Patient', 'id': 'p9'}),
    );
    expect(sink.sent, hasLength(2));
  });
}

fhir.Resource _subscription(String id) => fhir.Resource.fromJson({
      'resourceType': 'Subscription',
      'id': id,
      'status': 'active',
      'reason': 'live',
      'criteria': LiveUpdates.topicUrl,
      'channel': {'type': 'websocket'},
    });

class _Sink implements WebSocketSink {
  final sent = <Object?>[];
  int? closedWith;

  @override
  void add(Object? data) => sent.add(data);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async =>
      closedWith = closeCode;

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<Object?> stream) async {}

  @override
  Future<void> get done => Completer<void>().future;
}
