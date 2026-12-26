import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType, Subscription;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/token_hasher.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import 'test_helpers.dart';

/// Live updates to phones (SYNC-PLAN F2): HL7's Subscriptions R5 Backport
/// STU 1.1.0 websocket channel, full-resource, on fhirant's one topic, as
/// a phone uses it over a real socket.
void main() {
  late FhirAntDb db;
  late FhirAntServer server;
  late String nurse;
  late String other;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory())..savesSaverInVersion = true;
    await db.initialize();
    server =
        FhirAntServer(db, breachedPasswords: null, jwtSecret: testJwtSecret);
    await server.startHttp(0);
    nurse = await issueTestToken(db, username: 'nurse', scopes: ['user/*.*']);
    other = await issueTestToken(db, username: 'other', scopes: ['user/*.*']);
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

  Map<String, dynamic> liveSubscription({
    String content = 'full-resource',
    String mime = 'application/fhir+json',
  }) =>
      {
        'resourceType': 'Subscription',
        'status': 'requested',
        'reason': 'Live updates to this phone',
        'criteria': LiveUpdates.topicUrl,
        'channel': {
          'type': 'websocket',
          'payload': mime,
          '_payload': {
            'extension': [
              {'url': LiveUpdates.payloadContentUrl, 'valueCode': content},
            ],
          },
        },
      };

  Future<Map<String, dynamic>> create(
    String token,
    Map<String, dynamic> json,
  ) async {
    final response = await http.post(
      at(json['resourceType'] as String),
      headers: as(token),
      body: jsonEncode(json),
    );
    expect(response.statusCode, 201, reason: response.body);
    return jsonDecode(response.body) as Map<String, dynamic>;
  }

  Future<http.Response> tokenFor(String token, String id) => http.get(
        at('Subscription/$id/\$get-ws-binding-token'),
        headers: as(token),
      );

  /// The messages a socket opened as [token] receives, decoded, and how it
  /// closed.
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

  /// A live Subscription of [token]'s, a socket bound to it, and the
  /// handshake.
  Future<(String, _Socket)> bound(String token) async {
    final subscription = await create(token, liveSubscription());
    final id = subscription['id'] as String;
    final answer = await tokenFor(token, id);
    expect(answer.statusCode, 200, reason: answer.body);
    final socket = await connect(token);
    socket.channel.sink.add('bind-with-token ${_param(answer.body, 'token')}');
    final handshake = await socket.next();
    expect(_status(handshake)['type'], 'handshake');
    return (id, socket);
  }

  // Grey 2026-12-22: "If you can read something, they should be able to
  // see updates". An account that may only read creates its own live
  // Subscription and no other.
  group('an account that may only read', () {
    late String reader;
    setUp(() async {
      reader = await issueTestToken(
        db,
        username: 'reader',
        role: 'readonly',
        scopes: ['user/*.rs'],
      );
    });

    test('makes its live Subscription and hears what it may read', () async {
      final (_, socket) = await bound(reader);
      final made = await create(
        nurse,
        {'resourceType': 'Patient', 'gender': 'female'},
      );
      final event = await socket.next();
      expect(_status(event)['type'], 'event-notification');
      expect(
        ((event['entry'] as List)[1] as Map)['resource']['id'],
        made['id'],
      );
    });

    test('makes no other Subscription', () async {
      final other = {
        ...liveSubscription(),
        'criteria': 'Patient?gender=female',
      };
      final r = await http.post(
        at('Subscription'),
        headers: as(reader),
        body: jsonEncode(other),
      );
      expect(r.statusCode, 403, reason: r.body);
      final hook = {
        ...liveSubscription(),
        'channel': {
          'type': 'rest-hook',
          'endpoint': 'https://elsewhere.invalid/',
          'payload': 'application/fhir+json',
        },
      };
      final h = await http.post(
        at('Subscription'),
        headers: as(reader),
        body: jsonEncode(hook),
      );
      expect(h.statusCode, 403, reason: h.body);
    });

    test('keeps one: the one made last stands', () async {
      final first = await create(reader, liveSubscription());
      final second = await create(reader, liveSubscription());
      final gone = await http.get(
        at('Subscription/${first['id']}'),
        headers: as(nurse),
      );
      expect(gone.statusCode, anyOf(404, 410), reason: gone.body);
      final kept = await http.get(
        at('Subscription/${second['id']}'),
        headers: as(nurse),
      );
      expect(kept.statusCode, 200, reason: kept.body);
      // Another person's stays.
      final nurses = await create(nurse, liveSubscription());
      final third = await create(reader, liveSubscription());
      expect(third['id'], isNot(second['id']));
      final still = await http.get(
        at('Subscription/${nurses['id']}'),
        headers: as(nurse),
      );
      expect(still.statusCode, 200, reason: still.body);
    });

    test("an app's token, which owns none, makes none", () async {
      final app = Principal(
        userId: -1,
        username: 'app',
        role: 'readonly',
        scopes: ['system/*.rs'],
        clientId: 'app',
      );
      expect(
        (await storeRefusal(
          app,
          Subscription.fromJson(liveSubscription()),
          db: db,
          creating: true,
        ))
            ?.statusCode,
        403,
      );
    });

    test("deletes its own and no one else's", () async {
      // A phone deletes a person's live Subscription when they sign out
      // (sync/live_client.dart), whatever their role: a clinician holds no
      // d on Subscription (auth/role_scopes.dart).
      final nurses = await create(nurse, liveSubscription());
      final mine = await create(reader, liveSubscription());
      final theirs = await http.delete(
        at('Subscription/${nurses['id']}'),
        headers: as(reader),
      );
      expect(theirs.statusCode, 403, reason: theirs.body);
      final own = await http.delete(
        at('Subscription/${mine['id']}'),
        headers: as(reader),
      );
      expect(own.statusCode, 204, reason: own.body);
      // Nor as a Bundle entry, which the owner check covers too.
      final entry = await http.post(
        at(''),
        headers: as(reader),
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': 'transaction',
          'entry': [
            {
              'request': {
                'method': 'DELETE',
                'url': 'Subscription/${nurses['id']}',
              },
            },
          ],
        }),
      );
      expect(entry.statusCode, 403, reason: entry.body);
      final still = await http.get(
        at('Subscription/${nurses['id']}'),
        headers: as(nurse),
      );
      expect(still.statusCode, 200, reason: still.body);
    });

    test('changes no Subscription, its own included', () async {
      final mine = await create(reader, liveSubscription());
      final r = await http.put(
        at('Subscription/${mine['id']}'),
        headers: as(reader),
        body: jsonEncode({...mine, 'reason': 'changed'}),
      );
      expect(r.statusCode, 403, reason: r.body);
    });

    test('creates nothing else by the same route', () async {
      final r = await http.post(
        at('Patient'),
        headers: as(reader),
        body: jsonEncode({'resourceType': 'Patient'}),
      );
      expect(r.statusCode, 403, reason: r.body);
    });

    test('in a Bundle: its live Subscription, and no other', () async {
      Future<http.Response> post(Map<String, dynamic> subscription) =>
          http.post(
            at(''),
            headers: as(reader),
            body: jsonEncode({
              'resourceType': 'Bundle',
              'type': 'transaction',
              'entry': [
                {
                  'resource': subscription,
                  'request': {'method': 'POST', 'url': 'Subscription'},
                },
              ],
            }),
          );
      final live = await post(liveSubscription());
      expect(live.statusCode, 200, reason: live.body);
      final other = await post({
        ...liveSubscription(),
        'criteria': 'Patient?gender=female',
      });
      expect(other.statusCode, 403, reason: other.body);
    });
  });

  test('a live Subscription is made active, with a 60 s heartbeat', () async {
    final stored = await create(nurse, liveSubscription());
    expect(stored['status'], 'active');
    final heartbeat = (stored['channel']['extension'] as List).singleWhere(
      (e) => e['url'] == LiveUpdates.heartbeatPeriodUrl,
    );
    expect(heartbeat['valueUnsignedInt'], 60);
  });

  test('a live Subscription asking for less than full-resource is in error',
      () async {
    final stored = await create(nurse, liveSubscription(content: 'id-only'));
    expect(stored['status'], 'error');
  });

  test('a live Subscription asking for XML is in error', () async {
    final stored = await create(
      nurse,
      liveSubscription(mime: 'application/fhir+xml'),
    );
    expect(stored['status'], 'error');
  });

  test(r'$status gives the count of events so far', () async {
    final (id, socket) = await bound(nurse);
    await create(other, {'resourceType': 'Patient'});
    await socket.next();
    final answer =
        await http.get(at('Subscription/$id/\$status'), headers: as(nurse));
    expect(answer.statusCode, 200, reason: answer.body);
    final bundle = jsonDecode(answer.body) as Map<String, dynamic>;
    expect(bundle['type'], 'searchset');
    final status = (bundle['entry'] as List).single['resource'] as Map;
    expect(status['type'], 'query-status');
    expect(status['eventsSinceSubscriptionStart'], '1');
  });

  test('a Subscription deleted and made again under its id starts from 0',
      () async {
    final (id, socket) = await bound(nurse);
    await create(other, {'resourceType': 'Patient'});
    await socket.next();
    expect(
      (await http.delete(at('Subscription/$id'), headers: as(nurse)))
          .statusCode,
      204,
    );
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.subscriptionEnded,
    );
    final again = await http.put(
      at('Subscription/$id'),
      headers: as(nurse),
      body: jsonEncode({...liveSubscription(), 'id': id}),
    );
    expect(again.statusCode, anyOf(200, 201), reason: again.body);
    final answer = await tokenFor(nurse, id);
    final fresh = await connect(nurse);
    fresh.channel.sink.add('bind-with-token ${_param(answer.body, 'token')}');
    expect(_status(await fresh.next())['eventsSinceSubscriptionStart'], '0');
  });

  test('stopping the server closes each live socket', () async {
    final (_, socket) = await bound(nurse);
    await server.stop();
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.serverStopping,
    );
  });

  test("a password change ends the socket, not the person's Subscription",
      () async {
    final (id, socket) = await bound(nurse);
    final account = (await db.getUserByUsername('nurse'))!;
    await db.bumpTokenGeneration(account.id);
    await create(other, {'resourceType': 'Patient'});
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.accessEnded,
    );
    // Signed in again: a new session binds the same Subscription and
    // hears the next change.
    final again = await issueTestToken(db, username: 'nurse');
    final answer = await tokenFor(again, id);
    expect(answer.statusCode, 200, reason: answer.body);
    final fresh = await connect(again);
    fresh.channel.sink.add('bind-with-token ${_param(answer.body, 'token')}');
    expect(_status(await fresh.next())['type'], 'handshake');
    await create(other, {'resourceType': 'Patient'});
    expect(_status(await fresh.next())['type'], 'event-notification');
  });

  test('signing out on the phone closes its live socket', () async {
    final (_, socket) = await bound(nurse);
    final out = await http.post(at('auth/logout'), headers: as(nurse));
    expect(out.statusCode, 200, reason: out.body);
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.accessEnded,
    );
  });

  test('signing out by the refresh token alone closes the live socket',
      () async {
    final (_, socket) = await bound(nurse);
    final account = (await db.getUserByUsername('nurse'))!;
    final refresh = JwtService(testJwtSecret).generateRefreshToken(
      subject: account.accountKey,
      scopes: ['user/*.*'],
      generation: account.tokenGeneration,
    );
    final out = await http.post(
      at('auth/logout'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'refresh_token': refresh}),
    );
    expect(out.statusCode, 200, reason: out.body);
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.accessEnded,
    );
  });

  test('revoking the session closes the live socket', () async {
    final (_, socket) = await bound(nurse);
    final out = await http.post(
      at('auth/revoke'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'token': nurse}),
    );
    expect(out.statusCode, 200, reason: out.body);
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.accessEnded,
    );
  });

  test('a batch that deletes and makes a Subscription again gives it anew',
      () async {
    final (id, socket) = await bound(nurse);
    await create(other, {'resourceType': 'Patient'});
    await socket.next();
    final batch = await http.post(
      at(''),
      headers: as(other),
      body: jsonEncode({
        'resourceType': 'Bundle',
        'type': 'batch',
        'entry': [
          {
            'request': {'method': 'DELETE', 'url': 'Subscription/$id'},
          },
          {
            'resource': {...liveSubscription(), 'id': id},
            'request': {'method': 'PUT', 'url': 'Subscription/$id'},
          },
        ],
      }),
    );
    expect(batch.statusCode, 200, reason: batch.body);
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.subscriptionEnded,
    );
    expect((await tokenFor(nurse, id)).statusCode, 403);
    final answer = await tokenFor(other, id);
    expect(answer.statusCode, 200, reason: answer.body);
    final fresh = await connect(other);
    fresh.channel.sink.add('bind-with-token ${_param(answer.body, 'token')}');
    expect(_status(await fresh.next())['eventsSinceSubscriptionStart'], '0');
  });

  test('a write refused after the Subscription was read claims nothing',
      () async {
    final refused = await http.put(
      at('Subscription/phone-sub'),
      headers: {...as(other), 'If-Match': 'W/"7"'},
      body: jsonEncode({...liveSubscription(), 'id': 'phone-sub'}),
    );
    expect(refused.statusCode, 412, reason: refused.body);
    final made = await http.put(
      at('Subscription/phone-sub'),
      headers: as(nurse),
      body: jsonEncode({...liveSubscription(), 'id': 'phone-sub'}),
    );
    expect(made.statusCode, 201, reason: made.body);
    expect((await tokenFor(nurse, 'phone-sub')).statusCode, 200);
    expect((await tokenFor(other, 'phone-sub')).statusCode, 403);
  });

  test('the owner gets a token, an hour, and where to connect', () async {
    final id = (await create(nurse, liveSubscription()))['id'] as String;
    final before = DateTime.now();
    final answer = await tokenFor(nurse, id);
    expect(answer.statusCode, 200, reason: answer.body);
    expect(_param(answer.body, 'token'), isNotEmpty);
    expect(_param(answer.body, 'subscription'), id);
    expect(
      _param(answer.body, 'websocket-url'),
      'ws://127.0.0.1:${server.port}/ws',
    );
    final expires = DateTime.parse(_param(answer.body, 'expiration'));
    expect(
      expires.difference(before).inMinutes,
      inInclusiveRange(59, 60),
    );
  });

  test('another person who may read the Subscription gets no token', () async {
    final id = (await create(nurse, liveSubscription()))['id'] as String;
    expect((await tokenFor(other, id)).statusCode, 403);
  });

  test('the handshake carries the count of events so far', () async {
    final (id, socket) = await bound(nurse);
    await create(other, {'resourceType': 'Patient', 'gender': 'female'});
    await socket.next();
    final answer = await tokenFor(nurse, id);
    socket.channel.sink.add('bind-with-token ${_param(answer.body, 'token')}');
    final again = await socket.next();
    expect(_status(again)['type'], 'handshake');
    expect(_status(again)['eventsSinceSubscriptionStart'], '1');
  });

  test('a token binds once', () async {
    final id = (await create(nurse, liveSubscription()))['id'] as String;
    final token = _param((await tokenFor(nurse, id)).body, 'token');
    final first = await connect(nurse);
    first.channel.sink.add('bind-with-token $token');
    expect(_status(await first.next())['type'], 'handshake');
    final second = await connect(nurse);
    second.channel.sink.add('bind-with-token $token');
    expect(await second.nextOrNull(), isNull);
  });

  test('each written record comes whole and numbered; a delete without it',
      () async {
    // A person's save on a main server is marked with who saved it
    // (local_save.dart).
    await db.customStatement(
      "UPDATE users SET person_id = 'amina' WHERE username = 'other'",
    );
    final (_, socket) = await bound(nurse);
    final made = await create(
      other,
      {'resourceType': 'Patient', 'gender': 'female'},
    );
    final stored = await db.getResource(
      R4ResourceType.Patient,
      made['id'] as String,
    );
    expect(localSavedByOf(stored!.toJson()), 'amina');
    final key = 'Patient/${made['id']}';
    final first = await socket.next();
    expect(_status(first)['type'], 'event-notification');
    expect(_status(first)['eventsSinceSubscriptionStart'], '1');
    final event = (_status(first)['notificationEvent'] as List).single as Map;
    expect(event['eventNumber'], '1');
    expect(event['focus']['reference'], endsWith('/$key'));
    final entry = (first['entry'] as List)[1] as Map;
    expect(entry['resource']['gender'], 'female');
    // As the IG's full-resource example has it: a create is a POST, 201.
    expect(entry['request'], {'method': 'POST', 'url': 'Patient'});
    expect(entry['response'], {'status': '201'});
    expect((first['entry'] as List).first['fullUrl'], startsWith('urn:uuid:'));
    // The main server's saved-by mark stays on the main server.
    expect(entry['resource']['meta']['extension'], isNull);

    final changed = await http.put(
      at(key),
      headers: as(other),
      body: jsonEncode({...made, 'gender': 'male'}),
    );
    expect(changed.statusCode, 200);
    final second = await socket.next();
    expect(_status(second)['eventsSinceSubscriptionStart'], '2');
    expect(((second['entry'] as List)[1] as Map)['resource']['gender'], 'male');
    expect(((second['entry'] as List)[1] as Map)['request'], {
      'method': 'PUT',
      'url': key,
    });

    expect((await http.delete(at(key), headers: as(other))).statusCode, 204);
    final third = await socket.next();
    expect(_status(third)['eventsSinceSubscriptionStart'], '3');
    final gone = (third['entry'] as List)[1] as Map;
    expect(gone['resource'], isNull);
    expect(gone['request'], {'method': 'DELETE', 'url': key});
    // The delete's own version, so a phone tells it from one before the
    // record was made again (review of PR B, 2026-12-22).
    expect(gone['response'], {'status': '204', 'etag': 'W/"3"'});
  });

  test('deletes in a Bundle and by search are sent too', () async {
    final (_, socket) = await bound(nurse);
    final a =
        await create(other, {'resourceType': 'Patient', 'gender': 'male'});
    final b = await create(
      other,
      {'resourceType': 'Patient', 'gender': 'unknown'},
    );
    await socket.next();
    await socket.next();
    final batch = await http.post(
      at(''),
      headers: as(other),
      body: jsonEncode({
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'request': {'method': 'DELETE', 'url': 'Patient/${a['id']}'},
          },
        ],
      }),
    );
    expect(batch.statusCode, 200, reason: batch.body);
    final first = (await socket.next())['entry'] as List;
    expect((first[1] as Map)['request'], {
      'method': 'DELETE',
      'url': 'Patient/${a['id']}',
    });
    final searched = await http.delete(
      at('Patient?gender=unknown'),
      headers: as(other),
    );
    expect(searched.statusCode, 204, reason: searched.body);
    final second = (await socket.next())['entry'] as List;
    expect((second[1] as Map)['request'], {
      'method': 'DELETE',
      'url': 'Patient/${b['id']}',
    });
    final c =
        await create(other, {'resourceType': 'Patient', 'gender': 'other'});
    await socket.next();
    final byQuery = await http.post(
      at(''),
      headers: as(other),
      body: jsonEncode({
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'request': {'method': 'DELETE', 'url': 'Patient?gender=other'},
          },
        ],
      }),
    );
    expect(byQuery.statusCode, 200, reason: byQuery.body);
    final third = (await socket.next())['entry'] as List;
    expect((third[1] as Map)['request'], {
      'method': 'DELETE',
      'url': 'Patient/${c['id']}',
    });
  });

  test('a record the person may not read is neither sent nor counted',
      () async {
    final narrow = await issueTestToken(
      db,
      username: 'narrow',
      scopes: ['user/Patient.*', 'user/Subscription.*'],
    );
    final (_, socket) = await bound(narrow);
    await create(other, {
      'resourceType': 'Observation',
      'status': 'final',
      'code': {'text': 'x'},
    });
    await create(other, {'resourceType': 'Patient'});
    final event = await socket.next();
    expect(
      ((event['entry'] as List)[1] as Map)['resource']['resourceType'],
      'Patient',
    );
    expect(_status(event)['eventsSinceSubscriptionStart'], '1');
  });

  test('one Bundle writing a record twice is one event', () async {
    final (_, socket) = await bound(nurse);
    final made = await create(other, {'resourceType': 'Patient'});
    await socket.next();
    final key = 'Patient/${made['id']}';
    final batch = await http.post(
      at(''),
      headers: as(other),
      body: jsonEncode({
        'resourceType': 'Bundle',
        'type': 'batch',
        'entry': [
          for (final g in ['male', 'female'])
            {
              'resource': {...made, 'gender': g},
              'request': {'method': 'PUT', 'url': key},
            },
        ],
      }),
    );
    expect(batch.statusCode, 200, reason: batch.body);
    final event = await socket.next();
    expect(_status(event)['eventsSinceSubscriptionStart'], '2');
    expect(
      ((event['entry'] as List)[1] as Map)['resource']['gender'],
      'female',
    );
    expect(await socket.nextOrNull(), isNull);
  });

  test('a heartbeat carries the count; a deactivated person is closed',
      () async {
    final (_, socket) = await bound(nurse);
    await server.live!.beat();
    final beat = await socket.next();
    expect(_status(beat)['type'], 'heartbeat');
    expect(_status(beat)['eventsSinceSubscriptionStart'], '0');
    await db.deactivateUser((await db.getUserByUsername('nurse'))!.id);
    await server.live!.beat();
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.accessEnded,
    );
  });

  test('a signed-out token closes the socket at the next send', () async {
    final (_, socket) = await bound(nurse);
    await db.revokeToken(
      _hash(nurse),
      DateTime.now().add(const Duration(hours: 1)),
    );
    await create(other, {'resourceType': 'Patient'});
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.accessEnded,
    );
  });

  test('a deleted Subscription closes its socket at the next heartbeat',
      () async {
    final (id, socket) = await bound(nurse);
    expect(
      (await http.delete(at('Subscription/$id'), headers: as(nurse)))
          .statusCode,
      204,
    );
    await server.live!.beat();
    expect(
      await socket.closed.future.timeout(const Duration(seconds: 2)),
      LiveClose.subscriptionEnded,
    );
  });
}

String _hash(String token) => TokenHasher.hash(token);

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
