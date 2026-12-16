// What one automatic upload costs when nothing changed (R3 plan,
// 2026-12-09): a ground server holding N patients, already synced
// upstream to a cloud server over TLS, syncs again with no change.
// Records wall time and the requests the cloud server received, one line
// per run, flushed as it goes: result.txt was the two-equal-servers sync
// (before 2026-12-15); result_upper_decides.txt is the sync where the
// level above settles every clash ($sync-up, $sync-down; Grey 2026-12-15).
//
//   cd packages/fhirant_server
//   dart test tool/idle_sync_cost_2026-12-09/idle_sync_cost_test.dart
import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:test/test.dart';

import '../../test/integration/test_helpers.dart';

void main() {
  test(
    'idle upstream sync cost',
    () async {
      final out =
          File('tool/idle_sync_cost_2026-12-09/result_upper_decides.txt')
              .openSync(mode: FileMode.write);
      void log(String s) {
        out
          ..writeStringSync('$s\n')
          ..flushSync();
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
      // A refused write is the reason a sync falls back to one request
      // per resource: its status and the start of its reply are kept.
      final refusals = <String>[];
      final socket = await tls.serve((r) async {
        requests.add('${r.method} ${r.url.path}');
        final reply = await there.handler(r);
        if (reply.statusCode >= 300 && refusals.length < 3) {
          final body = await reply.readAsString();
          refusals.add('${r.method} ${r.url.path} ${reply.statusCode}: '
              '${body.length > 300 ? body.substring(0, 300) : body}');
          return reply.change(body: body);
        }
        return reply;
      });
      final peer = TestTls.base(socket);

      Future<int> sync() async {
        final sw = Stopwatch()..start();
        final kick = await here.handler(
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
          await here.db.saveResource(
            fhir.Patient.fromJson({
              'resourceType': 'Patient',
              'id': 'p$n-$i',
              'gender': 'female',
            }),
          );
        }
        requests.clear();
        final first = await sync();
        log('N=$n first sync (everything new): $first ms, '
            '${requests.length} requests at the cloud');
        final kinds = <String, int>{};
        for (final r in requests) {
          final k = r.replaceAll(RegExp('/p[0-9-]+/'), '/{id}/');
          kinds[k] = (kinds[k] ?? 0) + 1;
        }
        log('  by kind: $kinds');
        for (final r in refusals) {
          log('  refused: $r');
        }
        refusals.clear();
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
    },
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
