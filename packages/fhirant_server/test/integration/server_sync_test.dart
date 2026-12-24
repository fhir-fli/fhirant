import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/services/disk_space.dart';
import 'package:fhirant_server/src/sync/clock_check.dart';
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// `$sync` between two running servers, each with its own store, the peer
/// over a real socket. This server is the lower side and the peer the
/// level above (Grey 2026-12-15: the level above settles every clash). New
/// records go both ways; a field changed on one side takes that change; a
/// field both changed takes the later save, by the field times each save
/// carries up (`$sync-up`); every version saved here reaches the peer's
/// history, and the current record comes down (`$sync-down`).
void main() {
  // Every peer is https; one identity serves them all here.
  final tls = TestTls();
  late ({FhirAntDb db, Handler handler, FhirAntServer server}) here;
  late ({FhirAntDb db, Handler handler, FhirAntServer server}) there;
  late HttpServer peerSocket;
  late String peerUrl;
  // Every request the peer received, as "METHOD path".
  late List<String> peerRequests;
  // How far the peer's clock reads ahead, in the Date of its answers.
  Duration? peerClockAhead;

  setUp(() async {
    here = await createTestServer(devMode: true, syncPeerClient: tls.client);
    there = await createTestServer(devMode: true, syncPeerClient: tls.client);
    peerRequests = [];
    peerSocket = await tls.serve(
      (request) async {
        if (request.method != 'POST') {
          peerRequests.add('${request.method} ${request.url.path}');
          final answer = await there.handler(request);
          final ahead = peerClockAhead;
          return ahead == null
              ? answer
              : answer.change(
                  headers: {
                    'date': HttpDate.format(DateTime.now().toUtc().add(ahead)),
                  },
                );
        }
        // A POST is named by its Bundle type too.
        final body = await request.readAsString();
        final type = body.isEmpty ? null : (jsonDecode(body) as Map)['type'];
        peerRequests.add('POST ${request.url.path}${type ?? ''}');
        return there.handler(request.change(body: body));
      },
    );
    peerUrl = TestTls.base(peerSocket);
  });

  tearDown(() async {
    peerClockAhead = null;
    await peerSocket.close(force: true);
    await here.server.stop();
    await there.server.stop();
    await here.db.close();
    await there.db.close();
  });

  /// Runs `$sync` on [here] (or [on], as [caller]) against the peer and
  /// returns the finished status as name → values.
  Future<Map<String, List<Object?>>> sync({
    String? token,
    Handler? on,
    String? caller,
  }) async {
    final handler = on ?? here.handler;
    final kick = await handler(
      testRequest(
        'POST',
        r'/$sync',
        authToken: caller,
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'peer', 'valueUrl': peerUrl},
            if (token != null) {'name': 'token', 'valueString': token},
          ],
        }),
      ),
    );
    expect(kick.statusCode, 202, reason: await kick.readAsString());
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    for (;;) {
      final status = await handler(
        testRequest('GET', r'/$sync-status', authToken: caller),
      );
      if (status.statusCode != 202) {
        final body = await status.readAsString();
        expect(status.statusCode, 200, reason: body);
        final out = <String, List<Object?>>{};
        for (final p in (jsonDecode(body)['parameter'] as List)
            .cast<Map<String, dynamic>>()) {
          final value =
              p.entries.firstWhere((e) => e.key.startsWith('value')).value;
          out.putIfAbsent(p['name'] as String, () => []).add(value);
        }
        return out;
      }
      if (DateTime.now().isAfter(deadline)) {
        fail(r'$sync still running after 60 s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  int count(Map<String, List<Object?>> r, String name) =>
      (r[name]?.single as int?) ?? 0;

  Future<List<Object?>> genders(FhirAntDb db) async => [
        for (final v
            in await db.getResourceHistory(fhir.R4ResourceType.Patient, 'p1'))
          v.toJson()['gender'],
      ].reversed.toList();

  Future<Map<String, dynamic>?> read(FhirAntDb db, String id) async =>
      (await db.getResource(fhir.R4ResourceType.Patient, id))?.toJson();

  Future<void> save(FhirAntDb db, Map<String, dynamic> fields) async {
    // Each save one millisecond apart at least, so saves on the two sides
    // have distinct times in the order the test makes them.
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await db.saveResource(
      fhir.Patient.fromJson({'resourceType': 'Patient', ...fields}),
    );
  }

  Future<void> remove(FhirAntDb db, String id) async {
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await db.deleteResource(fhir.R4ResourceType.Patient, id);
  }

  const start = {
    'id': 'p1',
    'gender': 'female',
    'birthDate': '1980-01-01',
  };

  test('a resource new on either side is copied to the other, its id kept',
      () async {
    await save(here.db, {'id': 'only-here', 'gender': 'male'});
    await save(there.db, {'id': 'only-there', 'gender': 'female'});

    final r = await sync();

    // Each side gets the other's resource, as it is. R4B resource.html,
    // Meta.source (read 2026-11-20): "On receiving a write operation, the
    // server SHOULD generally leave this unchanged". The sync adds none, so
    // the copy is the original's content and the original is not written
    // again (measured 2026-11-20: adding one wrote all 10,000 resources
    // back to the server they came from).
    expect(count(r, 'writtenToPeer'), 1);
    expect(count(r, 'writtenHere'), 1);
    expect(r['failure'], isNull);
    expect((await read(there.db, 'only-here'))!['gender'], 'male');
    expect((await read(here.db, 'only-there'))!['gender'], 'female');
    expect((await read(here.db, 'only-there'))!['meta']['source'], isNull);
    expect((await read(there.db, 'only-here'))!['meta']['source'], isNull);
    expect(
      await here.db
          .getResourceHistory(fhir.R4ResourceType.Patient, 'only-here'),
      hasLength(1),
    );
    expect(
      await there.db
          .getResourceHistory(fhir.R4ResourceType.Patient, 'only-there'),
      hasLength(1),
    );
  });

  test('a first sync takes one call each way, and the next sends nothing up',
      () async {
    for (final id in ['h1', 'h2', 'h3']) {
      await save(here.db, {'id': id});
    }
    for (final id in ['t1', 't2']) {
      await save(there.db, {'id': id});
    }

    final first = await sync();

    expect(count(first, 'writtenToPeer'), 3);
    expect(count(first, 'writtenHere'), 2);
    // One call up with the three, one call down for all five, no write of
    // its own per record and no record's history read at the peer.
    expect(peerRequests.where((r) => r == r'POST $sync-up'), hasLength(1));
    expect(peerRequests.where((r) => r == r'POST $sync-down'), hasLength(1));
    expect(peerRequests.where((r) => r.startsWith('PUT ')), isEmpty);
    final perResource = RegExp('^GET [A-Za-z]+/[^/]+/_history');
    expect(peerRequests.where(perResource.hasMatch), isEmpty);
    for (final id in ['t1', 't2']) {
      expect(
        await here.db.getResourceHistory(fhir.R4ResourceType.Patient, id),
        hasLength(1),
      );
    }

    peerRequests.clear();
    final second = await sync();

    // The first sync's own writes are all the two sides show (the peer's
    // scan came after the upload, so its writes are behind its cursor);
    // each is the version it recorded, so none goes up or comes down again.
    expect(count(second, 'considered'), greaterThan(0));
    expect(count(second, 'unchanged'), count(second, 'considered'));
    expect(count(second, 'writtenToPeer'), 0);
    expect(count(second, 'writtenHere'), 0);
    expect(peerRequests.where(perResource.hasMatch), isEmpty);
    expect(peerRequests.where((r) => !r.startsWith('GET ')), isEmpty);
  });

  test(
      'after a first sync, records new on either side are read and written '
      'a page at a time, not one request each', () async {
    await save(here.db, {'id': 'seed'});
    await sync();
    for (final id in ['h1', 'h2', 'h3']) {
      await save(here.db, {'id': id});
    }
    for (final id in ['t1', 't2']) {
      await save(there.db, {'id': id});
    }
    peerRequests.clear();

    final r = await sync();

    expect(r['failures'], isNull);
    expect(count(r, 'writtenToPeer'), 3);
    expect(count(r, 'writtenHere'), 2);
    // 1,000 new patients were 2,001 requests at the peer, a history read
    // and a write each (tool/idle_sync_cost_2026-12-09/result.txt).
    final perResource = RegExp('^GET [A-Za-z]+/[^/]+/_history');
    expect(peerRequests.where(perResource.hasMatch), isEmpty);
    expect(peerRequests.where((r) => r.startsWith('PUT ')), isEmpty);
    expect(peerRequests.where((r) => r == r'POST $sync-up'), hasLength(1));
    expect(peerRequests.where((r) => r == r'POST $sync-down'), hasLength(1));
    for (final id in ['h1', 'h2', 'h3']) {
      expect(await read(there.db, id), isNotNull);
    }
    for (final id in ['t1', 't2']) {
      expect(await read(here.db, id), isNotNull);
    }
    // What this run wrote is all the next run sees, each unchanged.
    final again = await sync();
    expect(count(again, 'unchanged'), count(again, 'considered'));
    expect(count(again, 'writtenToPeer') + count(again, 'writtenHere'), 0);
  });

  test('one record the level above refuses holds back only itself', () async {
    await save(here.db, {'id': 'seed'});
    await sync();
    final cursor = await here.db.syncCursor(peerUrl);
    for (final id in ['a', 'bad', 'c']) {
      await save(here.db, {'id': id, 'gender': 'male'});
    }
    final report = SyncReport();
    await Synchronizer(
      db: here.db,
      peer: peerUrl,
      local: SyncClient(
        LocalEndpoint(
          here.server.routerHandler,
          Uri.parse('http://localhost:8080'),
          null,
        ),
      ),
      remote: SyncClient(
        _RefusesOne(
          RemoteEndpoint(Uri.parse(peerUrl), client: tls.client()),
          'Patient/bad',
        ),
      ),
      report: report,
    ).run();
    expect(report.failures, hasLength(1), reason: '${report.failures}');
    expect(report.failures.single, startsWith('Patient/bad:'));
    for (final id in ['a', 'c']) {
      expect((await read(there.db, id))!['gender'], 'male');
    }
    // Not past the refused one: the next run takes it up again.
    expect(
      (await here.db.syncCursor(peerUrl))!.localSince,
      cursor!.localSince,
    );
  });

  test(
      'a record the level above could not settle (412) moves no cursor, '
      'and goes up next run', () async {
    await save(here.db, {'id': 'seed'});
    await sync();
    for (final id in ['a', 'raced']) {
      await save(here.db, {'id': id, 'gender': 'male'});
    }
    final cursor = await here.db.syncCursor(peerUrl);
    final report = SyncReport();
    await Synchronizer(
      db: here.db,
      peer: peerUrl,
      local: SyncClient(
        LocalEndpoint(
          here.server.routerHandler,
          Uri.parse('http://localhost:8080'),
          null,
        ),
      ),
      remote: SyncClient(
        _RefusesOne(
          RemoteEndpoint(Uri.parse(peerUrl), client: tls.client()),
          'Patient/raced',
          status: 412,
        ),
      ),
      report: report,
    ).run();
    expect(report.retryLater, hasLength(1), reason: '${report.failures}');
    expect(
      (await here.db.syncCursor(peerUrl))!.localSince,
      cursor!.localSince,
    );
    final r = await sync();
    expect(r['failure'], isNull);
    expect((await read(there.db, 'raced'))!['gender'], 'male');
  });

  test(
      'this side read whole after its clock went back copies nothing the '
      'peer already has', () async {
    for (final id in ['a', 'b', 'c']) {
      await save(here.db, {'id': id});
    }
    await sync();
    // The second run moves the peer's cursor past the first run's copies;
    // `_since` keeps the newest of them, the others are not shown again.
    await sync();
    // This side's cursor ahead of its clock: it is read whole next time,
    // and the peer, read since its cursor, shows at most one of them.
    await here.db.customStatement(
      "UPDATE sync_peers SET local_since = '2099-01-01T00:00:00.000Z'",
    );
    peerRequests.clear();

    final r = await sync();

    expect(count(r, 'writtenToPeer'), 0);
    expect(count(r, 'unchanged'), 3);
    expect(peerRequests.where((r) => r.startsWith('POST')), isEmpty);
  });

  // 17-24 s alone (2026-12-15), past the 30 s default under a full run.
  test('records past 500 go up in more than one call',
      timeout: const Timeout(Duration(minutes: 3)), () async {
    await here.db.saveResources([
      for (var i = 0; i < 501; i++) fhir.Patient(id: 'p$i'.toFhirString),
    ]);

    final r = await sync();

    expect(count(r, 'writtenToPeer'), 501);
    expect(r['failure'], isNull);
    expect(peerRequests.where((r) => r == r'POST $sync-up'), hasLength(2));
    expect(
      await there.db.getResourceCount(fhir.R4ResourceType.Patient),
      501,
    );
  });

  test("copies this server's floor would not hold are refused, not lost",
      () async {
    final disk = _FillsUp();
    final full = await createTestServer(
      devMode: true,
      diskSpace: disk,
      syncPeerClient: tls.client,
    );
    addTearDown(() async {
      await full.server.stop();
      await full.db.close();
    });
    for (final id in ['t1', 't2']) {
      await save(there.db, {'id': id});
    }

    final r = await sync(on: full.handler);

    expect(count(r, 'writtenHere'), 0);
    expect(r['failure'], hasLength(2));
    expect('${r['failure']}', contains('507'));
    expect(await full.db.syncCursor(peerUrl), isNull);
  });

  test('a resource this store lost after the last sync is brought back',
      () async {
    await save(here.db, {'id': 'kept', 'gender': 'male'});
    await sync();
    // As a store restored from before the sync: the resource and the
    // cursor gone, the pair left.
    for (final table in ['resources', 'resources_history']) {
      await here.db.customStatement(
        "DELETE FROM $table WHERE resource_type = 'Patient' AND id = 'kept'",
      );
    }
    await here.db.customStatement('DELETE FROM sync_peers');

    final r = await sync();

    expect(r['failure'], isNull);
    expect((await read(here.db, 'kept'))?['gender'], 'male');
  });

  test('a meta.source the original carries reaches the copy unchanged',
      () async {
    await save(there.db, {
      'id': 'sourced',
      'meta': {'source': 'http://lab.example/fhir'},
    });

    await sync();

    expect(
      (await read(here.db, 'sourced'))!['meta']['source'],
      'http://lab.example/fhir',
    );
  });

  test("a sync reads the level above's clock against this one", () async {
    await sync();
    final even = await clockCheck(here.db);
    expect(even!.fromServer, isTrue);
    expect(even.othersAhead.abs(), lessThan(const Duration(seconds: 3)));
    expect(clockIsOff(even), isFalse);

    peerClockAhead = const Duration(minutes: 7);
    await sync();
    final off = await clockCheck(here.db);
    expect(off!.othersAhead.inSeconds, inInclusiveRange(417, 421));
    expect(clockIsOff(off), isTrue);
  });

  test('a second sync with nothing changed writes nothing', () async {
    await save(here.db, {'id': 'a', 'gender': 'male'});
    await save(there.db, {'id': 'b', 'gender': 'female'});
    await sync();
    final hereVersions =
        await here.db.getResourceHistory(fhir.R4ResourceType.Patient, 'a');
    final thereVersions =
        await there.db.getResourceHistory(fhir.R4ResourceType.Patient, 'a');

    final r = await sync();

    expect(count(r, 'writtenToPeer'), 0);
    expect(count(r, 'writtenHere'), 0);
    expect(
      await here.db.getResourceHistory(fhir.R4ResourceType.Patient, 'a'),
      hasLength(hereVersions.length),
    );
    expect(
      await there.db.getResourceHistory(fhir.R4ResourceType.Patient, 'a'),
      hasLength(thereVersions.length),
    );
  });

  test('fields changed on different sides are both kept', () async {
    await save(here.db, start);
    await sync();
    await save(here.db, {...start, 'gender': 'male'});
    await save(there.db, {...start, 'birthDate': '1981-02-02'});

    final r = await sync();

    expect(r['conflict'], isNull);
    for (final db in [here.db, there.db]) {
      final p = (await read(db, 'p1'))!;
      expect(p['gender'], 'male');
      expect(p['birthDate'], '1981-02-02');
    }
  });

  test('a field both sides changed takes the later save: here later', () async {
    await save(here.db, start);
    await sync();
    await save(there.db, {...start, 'birthDate': '1982-01-01'});
    await save(here.db, {...start, 'birthDate': '1981-01-01'});

    final r = await sync();

    expect(r['conflict'], hasLength(1));
    expect(r['conflict']!.single, contains('birthDate: kept from below'));
    for (final db in [here.db, there.db]) {
      expect((await read(db, 'p1'))!['birthDate'], '1981-01-01');
    }
  });

  test('a field both sides changed takes the later save: peer later', () async {
    await save(here.db, start);
    await sync();
    await save(here.db, {...start, 'birthDate': '1981-01-01'});
    await save(there.db, {...start, 'birthDate': '1982-01-01'});

    final r = await sync();

    expect(r['conflict']!.single, contains('birthDate: kept here'));
    for (final db in [here.db, there.db]) {
      expect((await read(db, 'p1'))!['birthDate'], '1982-01-01');
    }
  });

  test("every version saved here stays in the peer's history", () async {
    await save(here.db, start);
    await sync();
    await save(here.db, {...start, 'gender': 'male'});
    await sync();

    final versions =
        await there.db.getResourceHistory(fhir.R4ResourceType.Patient, 'p1');
    expect(
      // Newest first.
      versions.reversed.map((v) => v.toJson()['gender']),
      containsAllInOrder(<String>['female', 'male']),
    );
  });

  test("a delete newer than the other side's edit deletes it on both",
      () async {
    await save(here.db, start);
    await sync();
    await save(here.db, {...start, 'gender': 'male'});
    await remove(there.db, 'p1');

    final r = await sync();

    expect(count(r, 'deletedHere'), 1);
    expect(await read(here.db, 'p1'), isNull);
    expect(await read(there.db, 'p1'), isNull);
  });

  test("an edit newer than the other side's delete keeps it on both", () async {
    await save(here.db, start);
    await sync();
    await remove(there.db, 'p1');
    await save(here.db, {...start, 'gender': 'male'});

    await sync();

    expect((await read(here.db, 'p1'))!['gender'], 'male');
    expect((await read(there.db, 'p1'))!['gender'], 'male');
  });

  test('audit events and subscriptions are not synced', () async {
    await save(here.db, start);
    final r = await sync();
    // The kickoff and the status polls were audited here; none of those
    // AuditEvents reached the peer.
    await here.server.auditQueue.drain();
    expect(
      await here.db.getResourceCount(fhir.R4ResourceType.AuditEvent),
      greaterThan(0),
    );
    // The peer keeps its own log of the calls it was sent; none of this
    // side's entries is among them.
    final ours = {
      for (final e
          in await here.db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
        e.id?.valueString,
    };
    final theirs = {
      for (final e
          in await there.db.getResourcesByType(fhir.R4ResourceType.AuditEvent))
        e.id?.valueString,
    };
    expect(ours.intersection(theirs), isEmpty);
    expect(r['failure'], isNull);
    expect(
      syncSkippedTypes,
      containsAll(<String>['AuditEvent', 'Subscription']),
    );
  });

  group('the specification each server loads', () {
    // As the specification load saves them: tagged, and only the server
    // writes the tag (spec_tag.dart).
    Future<void> specLoad(FhirAntDb db, String id, String title) =>
        db.saveResources(
          [
            fhir.CodeSystem.fromJson({
              'resourceType': 'CodeSystem',
              'id': id,
              'status': 'active',
              'content': 'complete',
              'title': title,
              'meta': {
                'tag': [
                  {'system': specTagSystem, 'code': specTagCode},
                ],
              },
            }),
          ],
          asServer: true,
        );

    Future<String?> title(FhirAntDb db, String id) async =>
        (await db.getResource(fhir.R4ResourceType.CodeSystem, id))
            ?.toJson()['title'] as String?;

    test('is neither copied nor settled', () async {
      await specLoad(here.db, 'only-here', 'here');
      await specLoad(there.db, 'only-there', 'there');
      await specLoad(here.db, 'both', 'here');
      await specLoad(there.db, 'both', 'there');
      await save(here.db, start);

      final r = await sync();

      expect(r['failure'], isNull);
      expect(await title(there.db, 'only-here'), isNull);
      expect(await title(here.db, 'only-there'), isNull);
      expect(await title(here.db, 'both'), 'here');
      expect(await title(there.db, 'both'), 'there');
      // The patient alone was considered and copied.
      expect(count(r, 'considered'), 1);
      expect(await read(there.db, 'p1'), isNotNull);
    });

    // A client save drops the tag (FhirDao.serverOwnedTags): an
    // administrator's edit.
    Future<void> edit(FhirAntDb db, String id, String title) async {
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await db.saveResource(
        fhir.CodeSystem.fromJson({
          'resourceType': 'CodeSystem',
          'id': id,
          'status': 'active',
          'content': 'complete',
          'title': title,
        }),
      );
    }

    for (final editedThere in [true, false]) {
      test(
          'an edit on ${editedThere ? 'the peer' : 'this side'} is kept over '
          'the copy a server loaded after it', () async {
        final (edited, later) =
            editedThere ? (there.db, here.db) : (here.db, there.db);
        // Two releases of the specification: the copies differ.
        await specLoad(edited, 'cs', 'stock-edited-side');
        await edit(edited, 'cs', 'ADMIN EDIT');
        await Future<void>.delayed(const Duration(milliseconds: 3));
        await specLoad(later, 'cs', 'stock-later-side');

        final r = await sync();

        expect(r['failure'], isNull);
        expect(await title(here.db, 'cs'), 'ADMIN EDIT');
        expect(await title(there.db, 'cs'), 'ADMIN EDIT');
        // Keeping the edit was no clash.
        expect(r['conflict'], isNull);
        // This side's copy did not go up into the peer's history.
        expect(
          [
            for (final v in await there.db.getResourceHistory(
              fhir.R4ResourceType.CodeSystem,
              'cs',
            ))
              v.toJson()['title'],
          ],
          isNot(
            contains(editedThere ? 'stock-later-side' : 'stock-edited-side'),
          ),
        );
      });
    }

    test('to a peer without it, only the edit goes, not the copy', () async {
      await specLoad(here.db, 'cs', 'stock');
      await edit(here.db, 'cs', 'ADMIN EDIT');

      final r = await sync();

      expect(r['failure'], isNull);
      expect(
        [
          for (final v in await there.db.getResourceHistory(
            fhir.R4ResourceType.CodeSystem,
            'cs',
          ))
            v.toJson()['title'],
        ],
        ['ADMIN EDIT'],
      );
    });

    test('after a first sync, only the edit goes up too', () async {
      await save(here.db, start);
      expect((await sync())['failure'], isNull);
      await specLoad(here.db, 'cs', 'stock');
      await edit(here.db, 'cs', 'ADMIN EDIT');

      final r = await sync();

      expect(r['failure'], isNull);
      expect(
        [
          for (final v in await there.db.getResourceHistory(
            fhir.R4ResourceType.CodeSystem,
            'cs',
          ))
            v.toJson()['title'],
        ],
        ['ADMIN EDIT'],
      );
    });

    test(
        'after a first sync, a copy deleted and made again goes up in one '
        'call', () async {
      await save(here.db, start);
      expect((await sync())['failure'], isNull);
      await specLoad(here.db, 'cs', 'stock');
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await here.db.deleteResource(fhir.R4ResourceType.CodeSystem, 'cs');
      await edit(here.db, 'cs', 'RECREATED');
      peerRequests.clear();

      final r = await sync();

      expect(r['failure'], isNull);
      expect(await title(there.db, 'cs'), 'RECREATED');
      expect(
        peerRequests.where((q) => q == r'POST $sync-up'),
        hasLength(1),
        reason: '$peerRequests',
      );
    });

    test(
        'a copy deleted and made again goes to a peer without it in one '
        'call, without the delete', () async {
      await specLoad(here.db, 'cs', 'stock');
      await Future<void>.delayed(const Duration(milliseconds: 3));
      await here.db.deleteResource(fhir.R4ResourceType.CodeSystem, 'cs');
      await edit(here.db, 'cs', 'RECREATED');

      final r = await sync();

      expect(r['failure'], isNull);
      expect(
        [
          for (final v in await there.db.getResourceHistory(
            fhir.R4ResourceType.CodeSystem,
            'cs',
          ))
            v.toJson()['title'],
        ],
        ['RECREATED'],
      );
      // The first call was taken: nothing sent again one by one.
      expect(
        peerRequests.where((q) => q == r'POST $sync-up'),
        hasLength(1),
        reason: '$peerRequests',
      );
    });

    test("an administrator's edit makes it this server's own, and it syncs",
        () async {
      await specLoad(here.db, 'edited', 'loaded');
      // A client save drops the tag (FhirDao.serverOwnedTags).
      await here.db.saveResource(
        fhir.CodeSystem.fromJson({
          'resourceType': 'CodeSystem',
          'id': 'edited',
          'status': 'active',
          'content': 'complete',
          'title': 'ours',
          'meta': {
            'tag': [
              {'system': specTagSystem, 'code': specTagCode},
            ],
          },
        }),
      );
      expect(
        isSpecVersion(
          (await here.db.getResource(fhir.R4ResourceType.CodeSystem, 'edited'))
              ?.toJson(),
        ),
        isFalse,
      );

      final r = await sync();

      expect(r['failure'], isNull);
      expect(await title(there.db, 'edited'), 'ours');
    });
  });

  group('runs that do not finish', () {
    SyncClient localClient() => SyncClient(
          LocalEndpoint(
            here.server.routerHandler,
            Uri.parse('http://localhost:8080'),
            null,
          ),
        );

    SyncClient peerClient([
      SyncReply? Function(String method, String path)? answer,
      Future<void> Function(String method, String path)? before,
    ]) =>
        SyncClient(
          _Intercept(
            RemoteEndpoint(Uri.parse(peerUrl), client: tls.client()),
            answer ?? (method, path) => null,
            before: before,
          ),
        );

    Future<SyncReport> run({SyncClient? local, SyncClient? remote}) async {
      final report = SyncReport();
      await Synchronizer(
        db: here.db,
        peer: peerUrl,
        local: local ?? localClient(),
        remote: remote ?? peerClient(),
        report: report,
      ).run();
      return report;
    }

    const down = (status: 503, headers: <String, String>{}, body: 'down');

    test(
        'a peer gone after the upload moves no cursor, and the next run '
        'finishes', () async {
      for (final id in ['a', 'b', 'c']) {
        await save(here.db, {'id': id, 'gender': 'male'});
      }
      await save(there.db, {'id': 't', 'gender': 'female'});

      final report = await run(
        remote: peerClient(
          (method, path) => path == r'$sync-down' ? down : null,
        ),
      );
      expect(report.writtenToPeer, 3);
      expect(report.failures, isNotEmpty);
      expect(await here.db.syncCursor(peerUrl), isNull);
      expect(await read(here.db, 't'), isNull);

      final r = await sync();
      expect(r['failure'], isNull);
      for (final id in ['a', 'b', 'c']) {
        expect((await read(there.db, id))!['gender'], 'male');
      }
      expect((await read(here.db, 't'))!['gender'], 'female');
      expect(await here.db.syncCursor(peerUrl), isNotNull);
      // What reached the peer in the first run is not sent again.
      for (final id in ['a', 'b', 'c']) {
        expect(
          await there.db.getResourceHistory(fhir.R4ResourceType.Patient, id),
          hasLength(1),
        );
      }
    });

    test('an upload the peer refuses whole is a failure for each record',
        () async {
      for (final id in ['a', 'b']) {
        await save(here.db, {'id': id});
      }
      final report = await run(
        remote: peerClient(
          (method, path) => path == r'$sync-up'
              ? (status: 500, headers: <String, String>{}, body: 'no')
              : null,
        ),
      );
      expect(report.writtenToPeer, 0);
      expect(report.failures, hasLength(2));
      expect(report.failures.first, contains('500'));
      expect(await here.db.syncCursor(peerUrl), isNull);
    });

    test(
        'when this side refuses the records together, each is written on its '
        'own', () async {
      for (final id in ['a', 'b', 'c']) {
        await save(there.db, {'id': id});
      }
      // A transaction of more than one entry here is refused.
      final report = await run(
        local: SyncClient(
          _Intercept(
            LocalEndpoint(
              here.server.routerHandler,
              Uri.parse('http://localhost:8080'),
              null,
            ),
            (method, path) => null,
            refuseBody: (body) =>
                body.contains('"type":"history"') &&
                {
                      for (final e
                          in (jsonDecode(body) as Map)['entry'] as List)
                        ((e as Map)['request'] as Map)['url'],
                    }.length >
                    1,
          ),
        ),
      );
      expect(report.failures, isEmpty);
      expect(report.writtenHere, 3);
      for (final id in ['a', 'b', 'c']) {
        expect(await read(here.db, id), isNotNull);
      }
    });

    test(
        'a change made at the peer between the upload and the download comes '
        'down in the same run', () async {
      await save(here.db, start);
      await sync();
      await save(here.db, {...start, 'gender': 'male'});
      var raced = false;
      final report = await run(
        remote: peerClient(null, (method, path) async {
          if (path == r'$sync-down' && !raced) {
            raced = true;
            await save(there.db, {
              ...start,
              'gender': 'male',
              'birthDate': '1990-09-09',
            });
          }
        }),
      );
      expect(report.failures, isEmpty);
      for (final db in [here.db, there.db]) {
        final p = (await read(db, 'p1'))!;
        expect(p['gender'], 'male');
        expect(p['birthDate'], '1990-09-09');
      }
    });

    test(
        'a change made at the peer just before the upload is settled with it '
        'in the same run', () async {
      await save(here.db, start);
      await sync();
      await save(here.db, {...start, 'gender': 'male'});
      var raced = false;
      final report = await run(
        remote: peerClient(null, (method, path) async {
          if (path == r'$sync-up' && !raced) {
            raced = true;
            await save(there.db, {...start, 'birthDate': '1990-09-09'});
          }
        }),
      );
      expect(report.failures, isEmpty);
      expect(report.conflicts, isEmpty);
      expect(
        await genders(there.db),
        containsAllInOrder(<String>['female', 'male']),
      );
      for (final db in [here.db, there.db]) {
        final p = (await read(db, 'p1'))!;
        expect(p['gender'], 'male');
        expect(p['birthDate'], '1990-09-09');
      }
    });

    test('a record both sides deleted is no failure, and the run finishes',
        () async {
      await save(here.db, start);
      await sync();
      await remove(here.db, 'p1');
      await remove(there.db, 'p1');
      final report = await run();
      expect(report.failures, isEmpty);
      expect(report.retryLater, isEmpty);
      final again = await run();
      expect(again.failures, isEmpty);
      expect(again.unchanged, 1);
    });

    test(
        'versions that reached the peer in a run that then failed here are '
        'not sent again', () async {
      await save(here.db, start);
      await sync();
      await save(here.db, {...start, 'gender': 'male'});
      await save(there.db, {...start, 'birthDate': '1990-09-09'});
      // The peer takes the versions; the write here fails.
      final failing = SyncClient(
        _Intercept(
          LocalEndpoint(
            here.server.routerHandler,
            Uri.parse('http://localhost:8080'),
            null,
          ),
          (method, path) => null,
          refuseBody: (body) => body.contains('"type":"history"'),
        ),
      );
      final first = await run(local: failing);
      expect(first.failures, isNotEmpty);
      final after = await genders(there.db);
      final second = await run();
      expect(second.failures, isEmpty);
      expect(await genders(there.db), after);
      final p = (await read(here.db, 'p1'))!;
      expect(p['gender'], 'male');
      expect(p['birthDate'], '1990-09-09');
    });

    test('every version saved here goes up, oldest first, one call for all',
        () async {
      await save(here.db, start);
      await sync();
      await save(here.db, {...start, 'gender': 'male'});
      await save(here.db, {...start, 'gender': 'other'});
      await save(here.db, {'id': 'p2', 'gender': 'male'});
      await save(here.db, {'id': 'p2', 'gender': 'female'});
      peerRequests.clear();
      final report = await run();
      expect(report.failures, isEmpty);
      expect(peerRequests.where((r) => r == r'POST $sync-up'), hasLength(1));
      expect(await genders(there.db), ['female', 'male', 'other']);
      expect(
        [
          for (final v in await there.db
              .getResourceHistory(fhir.R4ResourceType.Patient, 'p2'))
            v.toJson()['gender'],
        ].reversed,
        ['male', 'female'],
      );
      final again = await run();
      expect(again.unchanged, again.considered);
      expect(again.writtenToPeer + again.writtenHere, 0);
    });
  });

  test(
      "a sync started from the peer's side, this server then the level "
      'above, agrees with this side', () async {
    final hereSocket = await tls.serve(here.handler);
    final hereUrl = TestTls.base(hereSocket);
    await save(here.db, start);
    await sync();
    await save(there.db, {...start, 'gender': 'male'});
    await save(here.db, {...start, 'birthDate': '1981-01-01'});
    await save(there.db, {...start, 'gender': 'male', 'birthDate': '1982'});

    // The peer runs it, against this server: it has no record of the
    // earlier sync, so all its versions go up, each with its field times.
    final kick = await there.handler(
      testRequest(
        'POST',
        r'/$sync',
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'peer', 'valueUrl': hereUrl},
          ],
        }),
      ),
    );
    expect(kick.statusCode, 202);
    Response status;
    do {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      status = await there.handler(testRequest('GET', r'/$sync-status'));
    } while (status.statusCode == 202);
    expect(status.statusCode, 200, reason: await status.readAsString());
    for (final db in [here.db, there.db]) {
      final p = (await read(db, 'p1'))!;
      expect(p['gender'], 'male');
      expect(p['birthDate'], '1982');
    }

    // This side syncs with the peer as its level above now. Its own
    // versions since go up once more, the peer's among them as this side
    // holds them; the two agree, and the sync after that writes nothing.
    // Two servers each the level above of the other is not a deployment
    // shape (Grey 2026-12-09); only the agreement is asserted here. Which
    // value they agree on is not: neither is registered with the other to
    // say when what it passes on was saved (`audit_forwarder`), so each
    // version it passes back is dated by its own write of it, and the
    // order of those writes decides (measured 2026-12-20: 1982 or 1981 by
    // run, on main as on this change).
    await sync();
    final agreed = (await read(here.db, 'p1'))!;
    expect(agreed['gender'], 'male');
    expect(agreed['birthDate'], anyOf('1982', '1981-01-01'));
    expect((await read(there.db, 'p1'))!['birthDate'], agreed['birthDate']);
    expect((await read(there.db, 'p1'))!['gender'], 'male');
    final r = await sync();
    expect(count(r, 'writtenToPeer'), 0);
    expect(count(r, 'writtenHere'), 0);
    await hereSocket.close(force: true);
  });

  test('only an administrator or a system scope may start a sync', () async {
    final secured = await createTestServer(syncPeerClient: tls.client);
    final clinician = await issueTestToken(secured.db, username: 'nurse');
    final refused = await secured.handler(
      testRequest(
        'POST',
        r'/$sync',
        authToken: clinician,
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'peer', 'valueUrl': peerUrl},
          ],
        }),
      ),
    );
    expect(refused.statusCode, 403);
    await secured.server.stop();
    await secured.db.close();
  });

  test('every version saved here since the last sync goes up, at every sync',
      () async {
    await save(here.db, start);
    await sync();
    await save(here.db, {...start, 'gender': 'male'});
    await save(here.db, {...start, 'gender': 'other'});
    final up = await sync();
    expect(up['failures'], isNull);
    expect(await genders(there.db), ['female', 'male', 'other']);

    await save(here.db, {...start, 'gender': 'unknown'});
    await save(here.db, {...start, 'gender': 'female'});
    await sync();
    expect(
      await genders(there.db),
      ['female', 'male', 'other', 'unknown', 'female'],
    );
  });

  test('a peer that is not an http(s) URL is refused', () async {
    for (final peer in ['file:///etc/passwd', 'not a url', '']) {
      final r = await here.handler(
        testRequest(
          'POST',
          r'/$sync',
          headers: {'content-type': 'application/fhir+json'},
          body: jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              {'name': 'peer', 'valueUrl': peer},
            ],
          }),
        ),
      );
      expect(r.statusCode, 400, reason: peer);
    }
  });

  test('a peer that needs a token gets the one given', () async {
    final secured = await createTestServer(syncPeerClient: tls.client);
    final socket = await tls.serve(secured.handler);
    final admin =
        await issueTestToken(secured.db, username: 'peer-admin', role: 'admin');
    peerUrl = TestTls.base(socket);
    await save(here.db, {'id': 'carried', 'gender': 'male'});

    final withToken = await sync(token: admin);
    expect(withToken['failure'], isNull);
    expect(
      (await secured.db.getResource(fhir.R4ResourceType.Patient, 'carried'))
          ?.toJson()['gender'],
      'male',
    );
    await socket.close(force: true);
    await secured.server.stop();
    await secured.db.close();
  });

  test('without the token the peer refuses and the sync says so', () async {
    final secured = await createTestServer(syncPeerClient: tls.client);
    final socket = await tls.serve(secured.handler);
    peerUrl = TestTls.base(socket);
    await save(here.db, {'id': 'carried', 'gender': 'male'});

    final kick = await here.handler(
      testRequest(
        'POST',
        r'/$sync',
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'peer', 'valueUrl': peerUrl},
          ],
        }),
      ),
    );
    expect(kick.statusCode, 202);
    Response status;
    do {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      status = await here.handler(testRequest('GET', r'/$sync-status'));
    } while (status.statusCode == 202);
    expect(status.statusCode, 500);
    expect(await status.readAsString(), contains('401'));
    await socket.close(force: true);
    await secured.server.stop();
    await secured.db.close();
  });

  group('what the sync does not trust', () {
    test('a peer naming something that is not a resource stops the sync',
        () async {
      // A history entry whose type and id would make the key a path to
      // another route here: `admin/users/2/role` is the account role
      // route.
      for (final resource in [
        {'resourceType': 'admin', 'id': 'users/2/role', 'role': 'admin'},
        {'resourceType': 'Patient', 'id': r'a$b'},
      ]) {
        final hostile = SyncClient(
          _Intercept(RemoteEndpoint(Uri.parse(peerUrl), client: tls.client()),
              (method, path) {
            if (method != 'GET' || !path.startsWith('_history')) return null;
            return (
              status: 200,
              headers: <String, String>{},
              body: jsonEncode({
                'resourceType': 'Bundle',
                'type': 'history',
                'entry': [
                  {
                    'resource': resource,
                    'request': {'method': 'PUT', 'url': 'x'},
                    'response': {
                      'status': '200',
                      'etag': 'W/"1"',
                      'lastModified': '2026-11-19T10:00:00Z',
                    },
                  },
                ],
              }),
            );
          }),
        );
        final sentHere = <String>[];
        final local = SyncClient(
          _Intercept(
            LocalEndpoint(
              here.server.routerHandler,
              Uri.parse('http://localhost:8080'),
              null,
            ),
            (method, path) {
              sentHere.add('$method $path');
              return null;
            },
          ),
        );
        await expectLater(
          Synchronizer(
            db: here.db,
            peer: peerUrl,
            local: local,
            remote: hostile,
            report: SyncReport(),
          ).run(),
          throwsA(isA<SyncFailure>()),
          reason: '$resource',
        );
        expect(
          sentHere.where((r) => !r.startsWith('GET _history')),
          isEmpty,
          reason: '$resource',
        );
      }
    });

    test(
        r'$sync-up from a caller who may only read: each record refused, '
        'nothing written', () async {
      final secured = await createTestServer(syncPeerClient: tls.client);
      final reader = await issueTestToken(
        secured.db,
        username: 'reader',
        scopes: ['system/*.rs'],
      );
      final reply = await secured.handler(
        testRequest(
          'POST',
          r'/$sync-up',
          authToken: reader,
          headers: {'content-type': 'application/fhir+json'},
          body: jsonEncode(
            upRequest([
              (
                key: 'Patient/pushed',
                version: UpVersion(
                  json: const {
                    'resourceType': 'Patient',
                    'id': 'pushed',
                    'gender': 'male',
                  },
                  changed: {'gender': DateTime.now().millisecondsSinceEpoch},
                  createdAt: DateTime.now().millisecondsSinceEpoch,
                ),
              ),
            ]),
          ),
        ),
      );
      // The call itself is a read of the root (route_scope_table_test);
      // each record's write is the caller's and refused on its own.
      final body = await reply.readAsString();
      expect(reply.statusCode, 200, reason: body);
      final results = readUpResponse(jsonDecode(body) as Map<String, dynamic>);
      expect(results.single.status, 403, reason: body);
      expect(
        await secured.db.getResource(fhir.R4ResourceType.Patient, 'pushed'),
        isNull,
      );
      await secured.server.stop();
      await secured.db.close();
    });

    test('a caller who may only read writes nothing here', () async {
      final secured = await createTestServer(syncPeerClient: tls.client);
      final reader = await issueTestToken(
        secured.db,
        username: 'reader',
        scopes: ['system/*.rs'],
      );
      await save(there.db, {'id': 'from-peer', 'gender': 'male'});

      final r = await sync(on: secured.handler, caller: reader);

      expect(r['failure'], isNotNull);
      expect(r['failure']!.single, contains('403'));
      expect(
        await secured.db.getResource(fhir.R4ResourceType.Patient, 'from-peer'),
        isNull,
      );
      await secured.server.stop();
      await secured.db.close();
    });

    test("what the sync writes here is audited as its caller's", () async {
      final secured = await createTestServer(syncPeerClient: tls.client);
      final admin = await issueTestToken(
        secured.db,
        username: 'sync-admin',
        role: 'admin',
      );
      await save(there.db, {'id': 'audited', 'gender': 'male'});

      final r = await sync(on: secured.handler, caller: admin);
      expect(r['failure'], isNull);
      await secured.server.auditQueue.drain();

      final events = [
        for (final e in await secured.db
            .getResourcesByType(fhir.R4ResourceType.AuditEvent))
          jsonEncode(e.toJson()),
      ];
      final writes = events.where(
        (e) =>
            e.contains('Patient/audited') &&
            e.contains('"action":"U"') &&
            e.contains('sync-admin'),
      );
      expect(writes, isNotEmpty, reason: events.join('\n'));
      await secured.server.stop();
      await secured.db.close();
    });

    test('a peer URL carrying a user name or password is refused', () async {
      final r = await here.handler(
        testRequest(
          'POST',
          r'/$sync',
          headers: {'content-type': 'application/fhir+json'},
          body: jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              {
                'name': 'peer',
                'valueUrl': 'https://admin:secret@127.0.0.1:${peerSocket.port}',
              },
            ],
          }),
        ),
      );
      expect(r.statusCode, 400);
    });

    // hipaa-program 02-risk-analysis.md R16: over plain http the token and
    // every record would cross the network readable.
    test('a peer reached by plain http is refused, and nothing is sent',
        () async {
      peerRequests.clear();
      final r = await here.handler(
        testRequest(
          'POST',
          r'/$sync',
          headers: {'content-type': 'application/fhir+json'},
          body: jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              {
                'name': 'peer',
                'valueUrl': 'http://127.0.0.1:${peerSocket.port}',
              },
              {'name': 'token', 'valueString': 'a-peer-token'},
            ],
          }),
        ),
      );
      expect(r.statusCode, 400);
      expect(await r.readAsString(), contains('https'));
      expect(peerRequests, isEmpty);
    });
  });

  group('a clock set back', () {
    test("a peer's history is read in its order, not by its times", () async {
      // v3 saved after the clock went back, so stamped before v2.
      final peer = SyncClient(
        _Intercept(RemoteEndpoint(Uri.parse(peerUrl), client: tls.client()),
            (method, path) {
          if (!path.startsWith('Patient/p1/_history')) return null;
          Map<String, dynamic> entry(String v, String at, String gender) => {
                'resource': {
                  'resourceType': 'Patient',
                  'id': 'p1',
                  'gender': gender,
                },
                'request': {'method': 'PUT', 'url': 'Patient/p1'},
                'response': {
                  'status': '200',
                  'etag': 'W/"$v"',
                  'lastModified': at,
                },
              };
          return (
            status: 200,
            headers: <String, String>{},
            body: jsonEncode({
              'resourceType': 'Bundle',
              'type': 'history',
              'entry': [
                entry('3', '2026-11-19T09:00:00Z', 'other'),
                entry('2', '2026-11-19T10:00:00Z', 'male'),
                entry('1', '2026-11-19T08:00:00Z', 'female'),
              ],
            }),
          );
        }),
      );
      final versions = await peer.history('Patient/p1');
      expect(versions.map((v) => v.versionId), ['1', '2', '3']);
    });

    test('a side whose clock reads before the cursor is read whole', () async {
      await save(there.db, {'id': 'missed', 'gender': 'male'});
      // The cursor a sync left when the peer's clock was a day ahead.
      final ahead =
          DateTime.now().toUtc().add(const Duration(days: 1)).toIso8601String();
      await here.db.setSyncCursor(
        peerUrl,
        remoteSince: ahead,
        localSince: ahead,
      );

      final r = await sync();

      expect(r['failure'], isNull);
      expect((await read(here.db, 'missed'))!['gender'], 'male');
    });
  });

  test("the rule decides with each save's field times", () {
    // A check that the integration above runs the rule under test, not
    // another: the same inputs straight through decide.
    final t0 = DateTime.utc(2026).millisecondsSinceEpoch;
    final held = Held(
      {'resourceType': 'Patient', ...start},
      RecordTimes({'gender': t0, 'birthDate': t0}),
      exists: true,
    );
    final d = decide(
      held,
      UpVersion(
        json: {'resourceType': 'Patient', ...start, 'gender': 'other'},
        changed: {'gender': t0 + 60000},
        replaced: {'gender': t0},
      ),
    );
    expect(d.writes.last.json!['gender'], 'other');
  });
}

/// A [SyncEndpoint] that can answer in place of [inner] ([answer] returns a
/// reply), act just before a request goes through ([before]), or refuse a
/// request whose body [refuseBody] picks, with 500.
class _Intercept implements SyncEndpoint {
  _Intercept(this.inner, this.answer, {this.before, this.refuseBody});

  final SyncEndpoint inner;
  final SyncReply? Function(String method, String path) answer;
  final Future<void> Function(String method, String path)? before;
  final bool Function(String body)? refuseBody;

  @override
  Uri get base => inner.base;

  @override
  Future<SyncReply> send(
    String method,
    String pathAndQuery, {
    Map<String, String>? headers,
    String? body,
    Map<String, Object>? context,
  }) async {
    await before?.call(method, pathAndQuery);
    final canned = answer(method, pathAndQuery);
    if (canned != null) return canned;
    if (body != null && (refuseBody?.call(body) ?? false)) {
      return (status: 500, headers: <String, String>{}, body: 'refused');
    }
    return inner.send(
      method,
      pathAndQuery,
      headers: headers,
      body: body,
      context: context,
    );
  }
}

/// A level above that answers [status] (500 unless given) for [refused]
/// in its `$sync-up` reply and takes every other record sent with it.
class _RefusesOne implements SyncEndpoint {
  _RefusesOne(this.inner, this.refused, {this.status = 500});

  final SyncEndpoint inner;
  final String refused;
  final int status;

  @override
  Uri get base => inner.base;

  @override
  Future<SyncReply> send(
    String method,
    String pathAndQuery, {
    Map<String, String>? headers,
    String? body,
    Map<String, Object>? context,
  }) async {
    if (pathAndQuery != r'$sync-up' || body == null) {
      return inner.send(
        method,
        pathAndQuery,
        headers: headers,
        body: body,
        context: context,
      );
    }
    final request = readUpRequest(jsonDecode(body) as Map<String, dynamic>);
    final kept = [
      for (final v in request.versions)
        if (v.key != refused) v,
    ];
    final reply = await inner.send(
      method,
      pathAndQuery,
      headers: headers,
      body: jsonEncode(upRequest(kept)),
      context: context,
    );
    final results =
        readUpResponse(jsonDecode(reply.body) as Map<String, dynamic>);
    return (
      status: 200,
      headers: <String, String>{},
      body: jsonEncode(
        upResponse([
          ...results,
          (
            key: refused,
            status: status,
            versionId: null,
            sentAs: null,
            wrote: 0,
            deleted: false,
            clashes: const <Clash>[],
            detail: 'refused',
          ),
        ]),
      ),
    );
  }
}

/// A disk with room for the request that starts a sync and none after it.
class _FillsUp implements DiskSpace {
  static const int _total = 64 * 1024 * 1024 * 1024;
  int _calls = 0;

  @override
  DiskUsage? measure(String path) =>
      (free: _calls++ == 0 ? _total : 0, total: _total);
}
