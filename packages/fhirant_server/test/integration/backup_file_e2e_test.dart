import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show BackupService, FhirAntServer;
import 'package:fhirant_server/src/handlers/backup_handler.dart'
    show backupHandler, deleteStaleBackupDirs, restoreHandler, staleBackupAge;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// `$backup` hands back the whole database as one passphrase-encrypted
/// SQLite file, streamed; `$restore` takes that file or an encrypted
/// Bundle envelope (REVIEW-2026-09-06 finding 33), and nothing unencrypted
/// (HIPAA risk R10).
void main() {
  late FhirAntDb db;
  late Handler handler;

  setUp(() async {
    final server = await createTestServer(devMode: true);
    db = server.db;
    handler = server.handler;
    await db.saveResource(
      fhir.Patient.fromJson({
        'resourceType': 'Patient',
        'id': 'p1',
        'name': [
          {'family': 'Alpha'},
        ],
      }),
    );
  });

  tearDown(() => db.close());

  Future<Response> backup(Map<String, String> params) async => handler(
        testRequest(
          'POST',
          r'/$backup',
          body: jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              for (final e in params.entries)
                {'name': e.key, 'valueString': e.value},
            ],
          }),
          headers: {'content-type': 'application/fhir+json'},
        ),
      );

  test('the default is the encrypted database file, and it restores', () async {
    final r = await backup({'passphrase': 'correct horse'});
    expect(r.statusCode, 200);
    expect(r.headers['content-type'], 'application/vnd.sqlite3');
    expect(r.headers['content-disposition'], contains('.sqlite'));
    final bytes = await r.read().expand((chunk) => chunk).toList();
    expect(int.parse(r.headers['content-length']!), bytes.length);
    expect(String.fromCharCodes(bytes.take(16)), isNot(contains('SQLite')));
    expect(String.fromCharCodes(bytes), isNot(contains('Alpha')));

    final other = await createTestServer(devMode: true);
    addTearDown(other.db.close);
    final restored = await other.handler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$restore'),
        body: bytes,
        headers: {
          'x-forwarded-for': '127.0.0.1',
          'content-type': 'application/vnd.sqlite3',
          'x-backup-passphrase': 'correct horse',
        },
      ),
    );
    final outcome = jsonDecode(await restored.readAsString());
    expect(restored.statusCode, 200, reason: '$outcome');
    expect(outcome['issue'][0]['diagnostics'], contains('1 saved'));
    final found = await other.db.search(
      resourceType: fhir.R4ResourceType.Patient,
      searchParameters: {
        'family': <String>['Alpha'],
      },
    );
    expect(found, hasLength(1));
  });

  test('the specification load is left out of the file and the Bundle',
      () async {
    fhir.CodeSystem codeSystem(String id, {bool spec = false}) =>
        fhir.CodeSystem.fromJson({
          'resourceType': 'CodeSystem',
          'id': id,
          'status': 'active',
          'content': 'complete',
          if (spec) ...{
            'meta': {
              'tag': [
                {'system': specTagSystem, 'code': specTagCode},
              ],
            },
            // Its contained resource's index rows are filed under `#ValueSet`
            // with this CodeSystem's key as their id prefix; they go too.
            'contained': [
              {'resourceType': 'ValueSet', 'id': 'inner', 'status': 'active'},
            ],
          },
        });
    // As the specification load saves: only the server writes the tag.
    await db.saveResources(
      [codeSystem('from-spec', spec: true)],
      asServer: true,
    );
    await db.saveResource(codeSystem('ours'));

    final bundle = await BackupService.bundle(db);
    expect(
      bundle.entry!.map((e) => e.fullUrl.toString()),
      unorderedEquals(['Patient/p1', 'CodeSystem/ours']),
    );

    final r = await backup({'passphrase': 'correct horse'});
    final bytes = await r.read().expand((chunk) => chunk).toList();
    final other = await createTestServer(devMode: true);
    addTearDown(other.db.close);
    final restored = await other.handler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$restore'),
        body: bytes,
        headers: {
          'x-forwarded-for': '127.0.0.1',
          'content-type': 'application/vnd.sqlite3',
          'x-backup-passphrase': 'correct horse',
        },
      ),
    );
    expect(restored.statusCode, 200);
    expect(
      await other.db.getResource(fhir.R4ResourceType.CodeSystem, 'ours'),
      isNotNull,
    );
    expect(
      await other.db.getResource(fhir.R4ResourceType.CodeSystem, 'from-spec'),
      isNull,
    );
    expect(
      await other.db.search(
        resourceType: fhir.R4ResourceType.CodeSystem,
        searchParameters: {
          '_tag': ['$specTagSystem|$specTagCode'],
        },
      ),
      isEmpty,
      reason: 'no index row of the dropped resource survives in the copy',
    );
    Future<int> containedRows(FhirAntDb d) async => (await d
            .customSelect(
              'SELECT count(*) AS c FROM token_search_parameters '
              "WHERE resource_type = '#ValueSet'",
            )
            .getSingle())
        .read<int>('c');
    expect(await containedRows(db), greaterThan(0));
    expect(await containedRows(other.db), 0);
  });

  test('a wrong passphrase on the file is refused as such', () async {
    final r = await backup({'passphrase': 'correct horse'});
    final bytes = await r.read().expand((chunk) => chunk).toList();
    final other = await createTestServer(devMode: true);
    addTearDown(other.db.close);
    final restored = await other.handler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$restore'),
        body: bytes,
        headers: {
          'x-forwarded-for': '127.0.0.1',
          'x-backup-passphrase': 'wrong',
        },
      ),
    );
    final outcome = jsonDecode(await restored.readAsString());
    expect(restored.statusCode, 400, reason: '$outcome');
    expect(outcome['issue'][0]['code'], 'security');
  });

  test('format=bundle still gives the JSON envelope', () async {
    final r = await backup({'passphrase': 'correct horse', 'format': 'bundle'});
    expect(r.statusCode, 200);
    // Content negotiation restates the media type; it is JSON either way.
    expect(r.headers['content-type'], contains('json'));
    final body = await r.readAsString();
    expect(body.trim(), startsWith('{'));
  });

  test('no temporary files are left behind', () async {
    final r = await backup({'passphrase': 'correct horse'});
    // The file is named after the time to the microsecond; the directory
    // holding it is this request's own. Counting every fhirant-backup-
    // directory instead failed when another test file, running at the
    // same time, had a backup open (2026-12-12: expected 2, got 3).
    final name = RegExp('filename="([^"]+)"')
        .firstMatch(r.headers['content-disposition']!)!
        .group(1)!;
    List<String> holding() => [
          for (final d in Directory.systemTemp.listSync())
            if (d is Directory &&
                d.path.contains('fhirant-backup-') &&
                File('${d.path}/$name').existsSync())
              d.path,
        ];
    expect(holding(), hasLength(1));
    await for (final _ in r.read()) {}
    // The directory goes when the stream is done.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(holding(), isEmpty);
  });

  // A download the client broke off left the whole encrypted copy behind:
  // the directory went only when the stream was read to its end
  // (2026-12-13, 888 copies, 17 GB, from the every-route tests).
  test('a backup the client stops reading is deleted too', () async {
    final r = await backup({'passphrase': 'correct horse'});
    final name = RegExp('filename="([^"]+)"')
        .firstMatch(r.headers['content-disposition']!)!
        .group(1)!;
    List<String> holding() => [
          for (final d in Directory.systemTemp.listSync())
            if (d is Directory &&
                d.path.contains('fhirant-backup-') &&
                File('${d.path}/$name').existsSync())
              d.path,
        ];
    expect(holding(), hasLength(1));
    final first = Completer<void>();
    final sub = r.read().listen((_) {
      if (!first.isCompleted) first.complete();
    });
    await first.future;
    await sub.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(holding(), isEmpty);
  });

  test('the hourly sweep deletes backup copies nobody read, once stale', () {
    final temp = Directory.systemTemp.createTempSync('sweep_');
    addTearDown(() => temp.deleteSync(recursive: true));
    Directory('${temp.path}/fhirant-backup-AAA').createSync();
    Directory('${temp.path}/fhirant-restore-BBB').createSync();
    Directory('${temp.path}/someone-else').createSync();
    // Fresh: kept (it may be a download in progress).
    expect(deleteStaleBackupDirs(temp), 0);
    expect(
      deleteStaleBackupDirs(
        temp,
        now: DateTime.now().add(staleBackupAge + const Duration(minutes: 1)),
      ),
      2,
    );
    expect(
      temp
          .listSync()
          .map((e) => e.uri.pathSegments.where((p) => p.isNotEmpty).last),
      ['someone-else'],
    );
  });

  test('a backup that fails partway leaves no copy', () async {
    final temp = Directory.systemTemp.createTempSync('own_temp_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final closed = FhirAntDb(NativeDatabase.memory());
    await closed.initialize();
    await closed.close();
    final r = await backupHandler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$backup'),
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'passphrase', 'valueString': 'correct horse'},
          ],
        }),
      ),
      closed,
      temp: temp,
    );
    expect(r.statusCode, 500);
    expect(temp.listSync(), isEmpty);
  });

  test('the sweep never deletes a copy still being downloaded', () async {
    final temp = Directory.systemTemp.createTempSync('own_temp_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final r = await backupHandler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$backup'),
        body: jsonEncode({
          'resourceType': 'Parameters',
          'parameter': [
            {'name': 'passphrase', 'valueString': 'correct horse'},
          ],
        }),
      ),
      db,
      temp: temp,
    );
    expect(r.statusCode, 200);
    // As if a day had passed (or the clock had jumped): still in use.
    final later = DateTime.now().add(staleBackupAge * 2);
    expect(deleteStaleBackupDirs(temp, now: later), 0);
    expect(temp.listSync(), hasLength(1));
    await for (final _ in r.read()) {}
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(temp.listSync(), isEmpty);
  });

  test('the hourly sweep runs the stale-copy step', () async {
    final stale = Directory.systemTemp.createTempSync('fhirant-backup-sweep');
    addTearDown(() {
      if (stale.existsSync()) stale.deleteSync(recursive: true);
    });
    // Back-dated past staleBackupAge; dart:io cannot set a folder's time.
    final touched =
        await Process.run('touch', ['-d', '3 days ago', stale.path]);
    expect(touched.exitCode, 0, reason: '${touched.stderr}');
    final hourly = FhirAntServer(
      db,
      breachedPasswords: null,
      jwtSecret: 'test-secret',
    );
    await hourly.hourlyCleanup();
    expect(stale.existsSync(), isFalse);
  });

  // HIPAA risk R10 over HTTP: an unkeyed SQLite store is not a backup.
  test('a restore of an unencrypted SQLite store is refused', () async {
    final temp = Directory.systemTemp.createTempSync('own_temp_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final plain = FhirAntDb(NativeDatabase(File('${temp.path}/plain.db')));
    await plain.initialize();
    await plain.close();
    final other = await createTestServer(devMode: true);
    addTearDown(other.db.close);
    final restored = await other.handler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$restore'),
        body: File('${temp.path}/plain.db').readAsBytesSync(),
        headers: {
          'x-forwarded-for': '127.0.0.1',
          'x-backup-passphrase': 'anything',
        },
      ),
    );
    final outcome = jsonDecode(await restored.readAsString());
    expect(restored.statusCode, 400, reason: '$outcome');
    expect(outcome['issue'][0]['code'], 'business-rule');
  });

  // The sweep spares a restore's folder while the upload is still coming
  // in, and the folder goes when the restore ends, refused or not.
  test('the sweep never deletes a restore in progress', () async {
    final temp = Directory.systemTemp.createTempSync('own_temp_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final upload = StreamController<List<int>>();
    final restoring = restoreHandler(
      Request(
        'POST',
        Uri.parse(r'http://localhost:8080/$restore'),
        body: upload.stream,
        headers: {'content-type': 'application/fhir+json'},
      ),
      db,
      temp: temp,
    );
    upload.add(utf8.encode('{"resourceType": "Bundle", '));
    // Until the upload is being written: the folder exists a moment before
    // the handler registers it.
    bool writing() => temp
        .listSync(recursive: true)
        .any((e) => e is File && e.path.endsWith('/upload'));
    for (var i = 0; i < 100 && !writing(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(writing(), isTrue);
    final later = DateTime.now().add(staleBackupAge * 2);
    expect(deleteStaleBackupDirs(temp, now: later), 0);
    upload.add(utf8.encode('"type": "collection", "entry": []}'));
    await upload.close();
    final r = await restoring;
    // A plain Bundle: refused (R10), and its folder gone with it.
    expect(r.statusCode, 400);
    expect(temp.listSync(), isEmpty);
  });
}
