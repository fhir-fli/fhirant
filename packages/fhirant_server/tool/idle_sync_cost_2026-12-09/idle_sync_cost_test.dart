// What one automatic upload costs when nothing changed (R3 plan,
// 2026-12-09): a ground server holding N patients, already synced
// upstream to a cloud server over TLS, syncs again with no change.
// Records wall time and the requests the cloud server received, to
// result.txt, one line per run, flushed as it goes.
//
//   cd packages/fhirant_server
//   dart test tool/idle_sync_cost_2026-12-09/idle_sync_cost_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../../test/integration/test_helpers.dart';

void main() {
  test('idle upstream sync cost', () async {
    final out = File('tool/idle_sync_cost_2026-12-09/result.txt')
        .openSync(mode: FileMode.write);
    void log(String s) {
      out.writeStringSync('$s\n');
      out.flushSync();
      stdout.writeln(s);
    }

    final tls = TestTls();
    final here = await createTestServer(
      devMode: true,
      syncPeerClient: tls.client,
      maxRequests: 1000000,
    );
    final there = await createTestServer(devMode: true, maxRequests: 1000000);
    final requests = <String>[];
    final socket = await tls.serve((Request r) {
      requests.add('${r.method} ${r.url.path}');
      return there.handler(r);
    });
    final peer = TestTls.base(socket);

    Future<int> sync() async {
      final sw = Stopwatch()..start();
      final kick = await here.handler(testRequest('POST', r'/$sync',
          headers: {'content-type': 'application/fhir+json'},
          body: jsonEncode({
            'resourceType': 'Parameters',
            'parameter': [
              {'name': 'peer', 'valueUrl': peer},
              {'name': 'upstream', 'valueBoolean': true},
            ],
          })));
      expect(kick.statusCode, 202, reason: await kick.readAsString());
      for (;;) {
        final s = await here.handler(testRequest('GET', r'/$sync-status'));
        if (s.statusCode != 202) {
          expect(s.statusCode, 200, reason: await s.readAsString());
          return sw.elapsedMilliseconds;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    for (final n in [100, 1000]) {
      for (var i = 0; i < n; i++) {
        await here.db.saveResource(fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'p$n-$i',
          'gender': 'female',
        }));
      }
      requests.clear();
      final first = await sync();
      log('N=$n first sync (everything new): ${first} ms, '
          '${requests.length} requests at the cloud');
      for (var run = 1; run <= 5; run++) {
        requests.clear();
        final ms = await sync();
        log('N=$n idle sync run $run: $ms ms, ${requests.length} requests: '
            '${requests.toSet().join('; ')}');
      }
    }
    out.closeSync();
    await socket.close(force: true);
    await here.server.stop();
    await there.server.stop();
  }, timeout: const Timeout(Duration(minutes: 30)));
}
