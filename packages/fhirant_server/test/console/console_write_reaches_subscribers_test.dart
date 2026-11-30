// Real Argon2id hashes at sign-in.
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';
import 'package:web_socket_channel/io.dart';

import '../integration/test_helpers.dart';

/// A write made from the phone's Administration screen (`DeviceConsole`)
/// while the app's server runs reaches a client bound by websocket to that
/// server. The websocket channel's whole protocol is `ping <id>` per
/// matching write (R4B subscription.html, websocket channel). Measured
/// 2026-11-29 before the fix: the console built its own pipeline, with its
/// own subscription service, and the socket got nothing within 3 s, while
/// the same write through the server's socket pinged it.
void main() {
  const adminName = 'admin-one';
  const adminPassword = 'Admin-own-pass-7q';

  late FhirAntDb db;
  late FhirAntServer server;
  late DeviceConsole console;
  late DeviceSession admin;
  late String clinician;
  late List<RequestLogEntry> serverLog;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await AdminProvisioning.createInitialAdmin(db, adminName, adminPassword);
    server =
        FhirAntServer(db, breachedPasswords: null, jwtSecret: testJwtSecret);
    await server.startHttp(0);
    serverLog = [];
    server.requestLog.listen(serverLog.add);
    console = DeviceConsole(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      running: () => server,
    );
    admin = (await console.signIn(adminName, adminPassword)).value!;
    clinician =
        await issueTestToken(db, username: 'clin', scopes: ['user/*.*']);
    await db.saveResource(
      fhir.Resource.fromJson({
        'resourceType': 'Subscription',
        'id': 's1',
        'status': 'active',
        'reason': 'x',
        'criteria': 'Observation?code:text=probe',
        'channel': {'type': 'websocket'},
      }),
    );
  });

  tearDown(() async {
    await console.close();
    await server.stop();
    await db.close();
  });

  Map<String, dynamic> observation(String id) => {
        'resourceType': 'Observation',
        'id': id,
        'status': 'final',
        'code': {'text': 'probe'},
      };

  /// Binds a socket to s1 and returns the messages after `bound s1`.
  Future<_Messages> bound() async {
    final channel = IOWebSocketChannel.connect(
      Uri.parse('ws://127.0.0.1:${server.port}/ws'),
      headers: {'Authorization': 'Bearer $clinician'},
    );
    addTearDown(channel.sink.close);
    await channel.ready;
    final q = _Messages(channel.stream.map((m) => m as String));
    channel.sink.add('bind s1');
    expect(await q.next.timeout(const Duration(seconds: 2)), 'bound s1');
    return q;
  }

  Future<String?> nextWithin(_Messages q) async {
    try {
      return await q.next.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      return null;
    }
  }

  Future<void> put(String id) async {
    final r = await console.send(
      'PUT',
      '/Observation/$id',
      token: admin.token,
      body: observation(id),
    );
    expect(r.status, anyOf(200, 201), reason: r.text);
  }

  test('control: a write through the running server pings the socket',
      () async {
    final q = await bound();
    final r = await http.put(
      Uri.parse('http://127.0.0.1:${server.port}/Observation/o1'),
      headers: {
        'authorization': 'Bearer $clinician',
        'content-type': 'application/fhir+json',
      },
      body: jsonEncode(observation('o1')),
    );
    expect(r.statusCode, anyOf(200, 201), reason: r.body);
    expect(await nextWithin(q), 'ping s1');
  });

  test('a write from the Administration console pings the socket', () async {
    final q = await bound();
    await put('o2');
    expect(await nextWithin(q), 'ping s1');
    // It went through the server's own pipeline: its request log saw it
    // (the log writes the id as a placeholder).
    expect(
      serverLog.where((e) => e.method == 'PUT' && e.path.contains('Observ')),
      hasLength(1),
    );
  });

  test(
      'with the server stopped mid-session, the console still works on '
      'its own pipeline, with the same session', () async {
    await server.stop();
    expect(server.handler, isNull);
    await put('o3');
    expect(
      await db.getResource(fhir.R4ResourceType.Observation, 'o3'),
      isNotNull,
    );
    expect((await console.accounts(admin)).ok, isTrue);
  });

  test('a console with no running server works on its own pipeline', () async {
    final alone = DeviceConsole(
      db,
      jwtSecret: testJwtSecret,
      breachedPasswords: null,
      running: () => null,
    );
    addTearDown(alone.close);
    final before = serverLog.length;
    final session = (await alone.signIn(adminName, adminPassword)).value!;
    expect((await alone.accounts(session)).ok, isTrue);
    expect(serverLog, hasLength(before));
  });
}

/// The messages of a socket, one at a time.
class _Messages {
  _Messages(Stream<String> s) {
    s.listen(_c.add);
  }
  final StreamController<String> _c = StreamController<String>();
  late final StreamIterator<String> _it = StreamIterator(_c.stream);
  Future<String> get next async {
    if (await _it.moveNext()) return _it.current;
    throw StateError('closed');
  }
}
