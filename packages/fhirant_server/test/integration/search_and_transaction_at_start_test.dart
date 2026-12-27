import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:test/test.dart';

import 'test_helpers.dart';

/// A search and a transaction Bundle sent together to a server whose store
/// was just opened: on the phone, fhir_db 0.16.4 froze the server 8 of 8
/// times this way, and /health stopped answering too
/// (tool/server_hang_2026-12-05). The store now does its setup while it
/// opens (fhir_db 0.16.5 `prepareStore`).
void main() {
  for (final background in [false, true]) {
    final where =
        background ? 'store on its own isolate, as the app' : 'same isolate';
    test('a search and a transaction sent together both answer ($where)',
        () async {
      final dir = await Directory.systemTemp.createTemp('fhirant_at_start_');
      final file = File('${dir.path}/fhirant.db');
      final db = FhirAntDb(
        background
            ? NativeDatabase.createInBackground(file)
            : NativeDatabase(file),
      );
      // Each step has its own limit, so a stall names the step. Opening
      // writes the schema to a real file: it took over 20 s once in a full
      // run on the development laptop on 2026-12-27, while another full
      // run shared the disk (dart_test.yaml has the disk measurements);
      // the hang this test guards against never finished at all.
      await db.initialize().timeout(const Duration(seconds: 60));
      final server = FhirAntServer(
        db,
        jwtSecret: testJwtSecret,
        devMode: true,
        breachedPasswords: null,
      );
      final handler = server.createHandler(server.createRouter());
      final bundle = jsonEncode({
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'fullUrl': 'Patient/race-1',
            'resource': {
              'resourceType': 'Patient',
              'id': 'race-1',
              'name': [
                {'family': 'Okello'},
              ],
            },
            'request': {'method': 'PUT', 'url': 'Patient/race-1'},
          },
        ],
      });
      Future<Object> status(FutureOr<dynamic> reply) async =>
          (await Future.value(reply)).statusCode as int;
      Future<Object> limited(Future<Object> f) =>
          f.timeout(const Duration(seconds: 10), onTimeout: () => 'no answer');

      final search = limited(
        status(
          handler(
            testRequest(
              'GET',
              '/Patient?family=race',
              headers: {'accept': 'application/fhir+json'},
            ),
          ),
        ),
      );

      final transaction = limited(
        status(
          handler(
            testRequest(
              'POST',
              '/',
              body: bundle,
              headers: {'content-type': 'application/fhir+json'},
            ),
          ),
        ),
      );
      expect(await search, 200);
      expect(await transaction, 200);
      expect(
        await limited(status(handler(testRequest('GET', '/health')))),
        200,
      );

      await db.searchParameterIndexing.idle
          .timeout(const Duration(seconds: 10));
      await db.close().timeout(const Duration(seconds: 10));
      await dir.delete(recursive: true);
    });
  }
}
