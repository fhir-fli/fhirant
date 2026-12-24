import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import 'test_helpers.dart';

/// A phone or server signed in as itself hears, over the Backport's
/// websocket channel with content `empty`, that something changed for it
/// (Grey 2026-12-24): a phone that something changed about who may sign
/// in on it, the ground server that the records at the cloud server
/// changed. No record and no person travels.
const _amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';

void main() {
  late FhirAntDb db;
  late FhirAntServer server;
  late String admin;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    server =
        FhirAntServer(db, breachedPasswords: null, jwtSecret: testJwtSecret);
    await server.startHttp(0);
    admin = await issueTestToken(
      db,
      username: 'admin',
      role: 'admin',
      scopes: ['system/*.*'],
    );
  });

  tearDown(() async {
    await server.stop();
    await db.close();
  });

  Uri at(String path) => Uri.parse('http://127.0.0.1:${server.port}/$path');

  Map<String, String> as(String token) => {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/fhir+json',
      };

  /// Registers [clientId] as a device with [scopes] and returns its own
  /// token, as client_credentials gives it.
  Future<String> device(String clientId, List<String> scopes) async {
    await db.putOAuthClient(
      clientId,
      name: clientId,
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: scopes,
      device: true,
    );
    return JwtService(testJwtSecret)
        .issueAppToken(clientId, scopes: scopes)
        .access;
  }

  Map<String, dynamic> subscription(
    String topic, {
    String content = 'empty',
    String channel = 'websocket',
  }) =>
      {
        'resourceType': 'Subscription',
        'status': 'requested',
        'reason': 'test',
        'criteria': topic,
        'channel': {
          'type': channel,
          if (channel == 'rest-hook') 'endpoint': 'https://elsewhere.invalid/',
          'payload': 'application/fhir+json',
          '_payload': {
            'extension': [
              {'url': LiveUpdates.payloadContentUrl, 'valueCode': content},
            ],
          },
        },
      };

  Future<http.Response> post(String token, Map<String, dynamic> json) =>
      http.post(
        at(json['resourceType'] as String),
        headers: as(token),
        body: jsonEncode(json),
      );

  Future<http.Response> tokenFor(String token, String id) => http.post(
        at('Subscription/$id/\$get-ws-binding-token'),
        headers: as(token),
      );

  Future<_Socket> connect(String token) async {
    final channel = IOWebSocketChannel.connect(
      Uri.parse('ws://127.0.0.1:${server.port}/ws'),
      headers: {'Authorization': 'Bearer $token'},
    );
    addTearDown(channel.sink.close);
    await channel.ready;
    final socket = _Socket(channel);
    channel.stream.listen(
      (m) => socket.add(jsonDecode(m as String) as Map<String, dynamic>),
      onDone: () => socket.closed.complete(channel.closeCode),
    );
    return socket;
  }

  /// [token]'s Subscription on [topic], a socket bound to it, and the
  /// handshake.
  Future<(String, _Socket)> bound(String token, String topic) async {
    final made = await post(token, subscription(topic));
    expect(made.statusCode, 201, reason: made.body);
    final json = jsonDecode(made.body) as Map<String, dynamic>;
    expect(json['status'], 'active', reason: made.body);
    final id = json['id'] as String;
    final answer = await tokenFor(token, id);
    expect(answer.statusCode, 200, reason: answer.body);
    final socket = await connect(token);
    socket.channel.sink.add('bind-with-token ${_param(answer.body, 'token')}');
    final handshake = await socket.next();
    expect(_status(handshake)['type'], 'handshake');
    expect(_status(handshake)['topic'], topic);
    return (id, socket);
  }

  Future<http.Response> adminPost(String path, Map<String, dynamic> body) =>
      http.post(
        at(path),
        headers: {
          'Authorization': 'Bearer $admin',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(body),
      );

  /// An event that says something changed and nothing else
  /// (payloads.html, empty: no focus, no entry but the status).
  void expectEmptyEvent(Map<String, dynamic> event, String topic) {
    final status = _status(event);
    expect(status['type'], 'event-notification');
    expect(status['topic'], topic);
    expect((event['entry'] as List).length, 1, reason: jsonEncode(event));
    for (final e in status['notificationEvent'] as List) {
      expect((e as Map).containsKey('focus'), isFalse);
      expect(e.containsKey('additionalContext'), isFalse);
    }
    expect(jsonEncode(event), isNot(contains(_amina)));
  }

  group('a phone waiting for approval', () {
    late String phoneA;
    setUp(() async {
      phoneA = await device('phone-a', const [auditForwardScope]);
      await db.askPersonOnPhone(_amina, 'phone-a', 'Amina Okello');
    });

    test('hears that its person was approved, and nothing of who', () async {
      final (_, socket) = await bound(phoneA, LiveUpdates.phonePeopleTopicUrl);
      final r = await adminPost('admin/phone-people/approve', {
        'person_id': _amina,
        'client_id': 'phone-a',
      });
      expect(r.statusCode, 200, reason: r.body);
      expectEmptyEvent(await socket.next(), LiveUpdates.phonePeopleTopicUrl);
    });

    test('hears a refusal', () async {
      final (_, socket) = await bound(phoneA, LiveUpdates.phonePeopleTopicUrl);
      final r = await adminPost('admin/phone-people/refuse', {
        'person_id': _amina,
        'client_id': 'phone-a',
      });
      expect(r.statusCode, 200, reason: r.body);
      expectEmptyEvent(await socket.next(), LiveUpdates.phonePeopleTopicUrl);
    });

    test("hears its person's account deactivated and activated", () async {
      final r = await adminPost('admin/phone-people/approve', {
        'person_id': _amina,
        'client_id': 'phone-a',
      });
      expect(r.statusCode, 200, reason: r.body);
      final account = (await db.getUserByPersonId(_amina))!;
      final (_, socket) = await bound(phoneA, LiveUpdates.phonePeopleTopicUrl);
      final off = await adminPost('admin/users/${account.id}/deactivate', {});
      expect(off.statusCode, 200, reason: off.body);
      expectEmptyEvent(await socket.next(), LiveUpdates.phonePeopleTopicUrl);
      final on = await adminPost('admin/users/${account.id}/activate', {});
      expect(on.statusCode, 200, reason: on.body);
      expectEmptyEvent(await socket.next(), LiveUpdates.phonePeopleTopicUrl);
    });

    test('is not told of record changes', () async {
      final (id, socket) = await bound(phoneA, LiveUpdates.phonePeopleTopicUrl);
      final r = await post(admin, {'resourceType': 'Patient'});
      expect(r.statusCode, 201, reason: r.body);
      expect(await socket.nextOrNull(), isNull);
      expect(await db.liveEventsOf(id), 0);
    });

    test("does not hear another phone's approvals", () async {
      final phoneB = await device('phone-b', const [auditForwardScope]);
      final (idB, socketB) =
          await bound(phoneB, LiveUpdates.phonePeopleTopicUrl);
      final r = await adminPost('admin/phone-people/approve', {
        'person_id': _amina,
        'client_id': 'phone-a',
      });
      expect(r.statusCode, 200, reason: r.body);
      expect(await socketB.nextOrNull(), isNull);
      expect(await db.liveEventsOf(idB), 0);
    });

    test('a removed phone is cut off at the next heartbeat', () async {
      final (_, socket) = await bound(phoneA, LiveUpdates.phonePeopleTopicUrl);
      await db.deleteOAuthClient('phone-a');
      await server.live!.beat();
      expect(await socket.closed.future, LiveClose.accessEnded);
    });

    test('a removed phone is cut off when it would be told', () async {
      final (_, socket) = await bound(phoneA, LiveUpdates.phonePeopleTopicUrl);
      await db.deleteOAuthClient('phone-a');
      await server.live!.nudge(LiveUpdates.phonePeopleTopicUrl, 'phone-a');
      expect(await socket.closed.future, LiveClose.accessEnded);
    });

    test('keeps one Subscription: the one made last stands', () async {
      final first = await post(
        phoneA,
        subscription(LiveUpdates.phonePeopleTopicUrl),
      );
      final second = await post(
        phoneA,
        subscription(LiveUpdates.phonePeopleTopicUrl),
      );
      final firstId = (jsonDecode(first.body) as Map)['id'];
      final secondId = (jsonDecode(second.body) as Map)['id'];
      final gone = await http.get(
        at('Subscription/$firstId'),
        headers: as(admin),
      );
      expect(gone.statusCode, anyOf(404, 410), reason: gone.body);
      final kept = await http.get(
        at('Subscription/$secondId'),
        headers: as(admin),
      );
      expect(kept.statusCode, 200, reason: kept.body);
    });
  });

  group('what a device may make', () {
    test('a phone that keeps no records makes no records Subscription',
        () async {
      final phone = await device('phone-a', const [auditForwardScope]);
      final r = await post(phone, subscription(LiveUpdates.topicUrl));
      expect(r.statusCode, 403, reason: r.body);
    });

    test('only a websocket, and only on these topics', () async {
      final phone = await device('phone-a', const [auditForwardScope]);
      final hook = await post(
        phone,
        subscription(LiveUpdates.phonePeopleTopicUrl, channel: 'rest-hook'),
      );
      expect(hook.statusCode, 403, reason: hook.body);
      final other = await post(phone, {
        ...subscription(LiveUpdates.phonePeopleTopicUrl),
        'criteria': 'Patient?gender=female',
      });
      expect(other.statusCode, 403, reason: other.body);
      final patient = await post(phone, {'resourceType': 'Patient'});
      expect(patient.statusCode, 403, reason: patient.body);
    });

    test('full records are refused it: made in error, and never bound',
        () async {
      final ground = await device(
        'ground',
        const [auditForwardScope, deviceRecordsScope],
      );
      final r = await post(
        ground,
        subscription(LiveUpdates.topicUrl, content: 'full-resource'),
      );
      expect(r.statusCode, 201, reason: r.body);
      final json = jsonDecode(r.body) as Map<String, dynamic>;
      expect(json['status'], 'error');
      final t = await tokenFor(ground, json['id'] as String);
      expect(t.statusCode, 422, reason: t.body);
    });

    test('a person may not use the approvals topic', () async {
      final nurse =
          await issueTestToken(db, username: 'nurse', scopes: ['user/*.*']);
      final r = await post(
        nurse,
        subscription(
          LiveUpdates.phonePeopleTopicUrl,
          content: 'full-resource',
        ),
      );
      expect(r.statusCode, 201, reason: r.body);
      expect((jsonDecode(r.body) as Map)['status'], 'error');
    });

    test("no binding token for another's Subscription, or one not there",
        () async {
      final phoneA = await device('phone-a', const [auditForwardScope]);
      final phoneB = await device('phone-b', const [auditForwardScope]);
      final mine = await post(
        phoneA,
        subscription(LiveUpdates.phonePeopleTopicUrl),
      );
      final id = (jsonDecode(mine.body) as Map)['id'] as String;
      expect((await tokenFor(phoneB, id)).statusCode, 403);
      expect((await tokenFor(phoneA, 'not-there')).statusCode, 403);
      final nurse =
          await issueTestToken(db, username: 'nurse', scopes: ['user/*.*']);
      final persons = await post(nurse, {
        ...subscription(LiveUpdates.topicUrl, content: 'full-resource'),
      });
      final personsId = (jsonDecode(persons.body) as Map)['id'] as String;
      expect((await tokenFor(phoneA, personsId)).statusCode, 403);
      // Nor one of another's that is not active: refused as one not
      // there, so it learns nothing.
      final inactive = await post(phoneB, {
        ...subscription(LiveUpdates.phonePeopleTopicUrl),
        'status': 'off',
      });
      final inactiveId = (jsonDecode(inactive.body) as Map)['id'] as String;
      final refused = await tokenFor(phoneA, inactiveId);
      expect(refused.statusCode, 403, reason: refused.body);
      expect(refused.body, isNot(contains('not an active')));
    });

    test("a device's token binds only on that device's socket", () async {
      final phoneA = await device('phone-a', const [auditForwardScope]);
      final phoneB = await device('phone-b', const [auditForwardScope]);
      final mine = await post(
        phoneA,
        subscription(LiveUpdates.phonePeopleTopicUrl),
      );
      final id = (jsonDecode(mine.body) as Map)['id'] as String;
      final answer = await tokenFor(phoneA, id);
      final socket = await connect(phoneB);
      socket.channel.sink.add(
        'bind-with-token ${_param(answer.body, 'token')}',
      );
      expect(await socket.nextOrNull(), isNull);
    });
  });

  group('a server that keeps these records', () {
    late String ground;
    setUp(() async {
      ground = await device(
        'ground',
        const [auditForwardScope, deviceRecordsScope],
      );
    });

    test('hears that a record changed, and not which', () async {
      final (_, socket) = await bound(ground, LiveUpdates.topicUrl);
      final r = await post(admin, {
        'resourceType': 'Patient',
        'id': 'p1',
        'name': [
          {'family': 'Okello'},
        ],
      });
      expect(r.statusCode, 201, reason: r.body);
      final event = await socket.next();
      expectEmptyEvent(event, LiveUpdates.topicUrl);
      expect(jsonEncode(event), isNot(contains('Okello')));
    });

    test('hears a delete', () async {
      final r = await post(admin, {'resourceType': 'Patient', 'id': 'p1'});
      final id = (jsonDecode(r.body) as Map)['id'];
      final (_, socket) = await bound(ground, LiveUpdates.topicUrl);
      final d = await http.delete(at('Patient/$id'), headers: as(admin));
      expect(d.statusCode, anyOf(200, 204), reason: d.body);
      expectEmptyEvent(await socket.next(), LiveUpdates.topicUrl);
    });

    test('does not hear its own writes', () async {
      final (id, socket) = await bound(ground, LiveUpdates.topicUrl);
      final put = await http.put(
        at('Patient/p2'),
        headers: as(ground),
        body: jsonEncode({'resourceType': 'Patient', 'id': 'p2'}),
      );
      expect(put.statusCode, anyOf(200, 201), reason: put.body);
      final d = await http.delete(at('Patient/p2'), headers: as(ground));
      expect(d.statusCode, anyOf(200, 204), reason: d.body);
      final p3 = await http.put(
        at('Patient/p3'),
        headers: as(ground),
        body: jsonEncode({'resourceType': 'Patient', 'id': 'p3'}),
      );
      expect(p3.statusCode, anyOf(200, 201), reason: p3.body);
      final c = await http.delete(at('Patient?_id=p3'), headers: as(ground));
      expect(c.statusCode, anyOf(200, 204), reason: c.body);
      final bundle = await http.post(
        at(''),
        headers: as(ground),
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': [
            {
              'resource': {'resourceType': 'Patient', 'id': 'p4'},
              'request': {'method': 'PUT', 'url': 'Patient/p4'},
            },
          ],
        }),
      );
      expect(bundle.statusCode, 200, reason: bundle.body);
      final bundleDelete = await http.post(
        at(''),
        headers: as(ground),
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': [
            {
              'request': {'method': 'DELETE', 'url': 'Patient/p4'},
            },
          ],
        }),
      );
      expect(bundleDelete.statusCode, 200, reason: bundleDelete.body);
      expect(await socket.nextOrNull(), isNull);
      expect(await db.liveEventsOf(id), 0);
    });

    test('is not told of what stays on each server', () async {
      final (id, socket) = await bound(ground, LiveUpdates.topicUrl);
      final nurse =
          await issueTestToken(db, username: 'nurse', scopes: ['user/*.*']);
      final mine = await post(
        nurse,
        subscription(LiveUpdates.topicUrl, content: 'full-resource'),
      );
      expect(mine.statusCode, 201, reason: mine.body);
      final sp = await post(admin, {
        'resourceType': 'SearchParameter',
        'id': 'ward',
        'url': 'http://example.org/SearchParameter/ward',
        'name': 'ward',
        'status': 'active',
        'description': 'The ward',
        'code': 'ward',
        'base': ['Encounter'],
        'type': 'string',
        'expression': 'Encounter.location.location.display',
      });
      expect(sp.statusCode, 201, reason: sp.body);
      expect(await socket.nextOrNull(), isNull);
      expect(await db.liveEventsOf(id), 0);
    });

    test('gets no binding token once it no longer keeps them', () async {
      final made = await post(ground, subscription(LiveUpdates.topicUrl));
      final id = (jsonDecode(made.body) as Map)['id'] as String;
      await db.putOAuthClient(
        'ground',
        name: 'ground',
        redirectUris: const [],
        jwks: '{"keys":[]}',
        systemScopes: const [auditForwardScope, deviceRecordsScope],
      );
      // No longer a device: an app that signs in as itself owns none.
      expect((await tokenFor(ground, id)).statusCode, 403);
      await db.putOAuthClient(
        'ground',
        name: 'ground',
        redirectUris: const [],
        jwks: '{"keys":[]}',
        systemScopes: const [auditForwardScope],
        device: true,
      );
      final narrowed = JwtService(testJwtSecret)
          .issueAppToken('ground', scopes: const [auditForwardScope]).access;
      expect((await tokenFor(narrowed, id)).statusCode, 403);
    });

    test('an app that is not a device owns none it makes', () async {
      await db.putOAuthClient(
        'reporting',
        name: 'reporting',
        redirectUris: const [],
        jwks: '{"keys":[]}',
        systemScopes: const ['system/*.cruds'],
      );
      final app = JwtService(testJwtSecret)
          .issueAppToken('reporting', scopes: const ['system/*.cruds']).access;
      final made = await post(app, subscription(LiveUpdates.topicUrl));
      expect(made.statusCode, 201, reason: made.body);
      final id = (jsonDecode(made.body) as Map)['id'] as String;
      expect(await db.liveOwnerOf(id), isNull);
      expect((await tokenFor(app, id)).statusCode, 403);
    });

    test('is cut off once it no longer keeps them', () async {
      final (_, socket) = await bound(ground, LiveUpdates.topicUrl);
      await db.putOAuthClient(
        'ground',
        name: 'ground',
        redirectUris: const [],
        jwks: '{"keys":[]}',
        systemScopes: const [auditForwardScope],
        device: true,
      );
      await server.live!.beat();
      expect(await socket.closed.future, LiveClose.accessEnded);
    });
  });
}

String _param(String body, String name) {
  final json = jsonDecode(body) as Map<String, dynamic>;
  final p =
      (json['parameter'] as List).cast<Map<String, dynamic>>().singleWhere(
            (p) => p['name'] == name,
          );
  return (p['valueString'] ?? p['valueUrl'] ?? p['valueDateTime']) as String;
}

Map<String, dynamic> _status(Map<String, dynamic> bundle) =>
    ((bundle['entry'] as List).first as Map)['resource']
        as Map<String, dynamic>;

class _Socket {
  _Socket(this.channel);

  final IOWebSocketChannel channel;
  final closed = Completer<int?>();
  final _waiting = <Map<String, dynamic>>[];
  Completer<void>? _arrived;

  void add(Map<String, dynamic> message) {
    _waiting.add(message);
    _arrived?.complete();
    _arrived = null;
  }

  /// The next message, failing after a second.
  Future<Map<String, dynamic>> next() async {
    final message = await nextOrNull();
    if (message == null) throw TimeoutException('no message');
    return message;
  }

  /// The next message, or null when none comes within a second.
  Future<Map<String, dynamic>?> nextOrNull({
    Duration wait = const Duration(seconds: 1),
  }) async {
    if (_waiting.isEmpty) {
      _arrived = Completer<void>();
      try {
        await _arrived!.future.timeout(wait);
      } on TimeoutException {
        return null;
      }
    }
    return _waiting.removeAt(0);
  }
}
