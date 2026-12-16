/// This server's records sent to its receiving server automatically.
///
/// The server on the ground holds the clinic's records; until they reach
/// the cloud server, losing the ground server loses them (hipaa-program
/// 02-risk-analysis.md, risk R3). So while the server runs, every
/// [FhirAntServer.uploadEvery] and once when it starts, it syncs with the
/// receiving server its access log goes to ([FhirAntDb.auditForwarding]),
/// as itself, a server ([MainServerSync.startAsServer]): every version
/// saved here goes up, and what changed there comes down. A run with
/// nothing new is one history read there (tool/idle_sync_cost_2026-12-09/result.txt).
///
/// The receiving server lets it do so only when its administrator ticks
/// "Keeps this server's records" on this server's registration; until
/// then each run stops at the sign-in and says so.
library;

import 'dart:async';
import 'dart:io';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:http/http.dart' as http;

/// How often the records are uploaded while the server runs. A choice, not
/// a specification number: the access log's period. A run with nothing new
/// is one history read at the receiving server, 47-457 ms from the second
/// quiet run on (tool/idle_sync_cost_2026-12-09/result.txt and
/// result_before_batching.txt).
const Duration kRecordsUploadEvery = Duration(minutes: 5);

/// How one upload ended.
class RecordsUploadResult {
  /// Nothing to do: no receiving server is set.
  bool notConfigured = false;

  /// Not run: a sync was already running on this store.
  bool busy = false;

  /// Why it stopped, or null when it went through.
  String? error;
}

/// Runs the automatic upload.
class RecordsUpload {
  /// An upload of [db]'s records through the sync [sync] makes.
  RecordsUpload(this.db, {required this.sync});

  /// This server's store.
  final FhirAntDb db;

  /// The sync with the receiving server, made for each run.
  final MainServerSync Function() sync;

  Future<RecordsUploadResult>? _running;

  /// Completes when no upload is running.
  Future<void> get idle async {
    await _running;
  }

  /// Uploads now; a call while a run is going joins it.
  Future<RecordsUploadResult> run() => _running ??= _run().whenComplete(() {
        _running = null;
      });

  Future<RecordsUploadResult> _run() async {
    final result = RecordsUploadResult();
    final state = await db.auditForwarding();
    if (state == null) return result..notConfigured = true;
    try {
      final job = await sync().startAsServer(
        mainServer: state.receiver,
        certificate: state.receiverCertificate,
      );
      if (job == null) {
        // Someone's sync on the Sync tab, or another process's: the next
        // run catches up, and the last result stands meanwhile.
        return result..busy = true;
      }
      await job.done;
      final failures = job.report.failures;
      result.error = job.error ??
          (failures.isEmpty
              ? null
              : '${failures.length} not written, tried again next time; '
                  'the first: ${failures.first}');
    } on Object catch (e, st) {
      FhirantLogging().logWarning('Records upload did not run', e, st);
      // A network that is not there yet is the usual case, said plainly.
      result.error = e is SocketException ||
              e is http.ClientException ||
              e is TimeoutException
          ? 'Could not reach ${state.receiver} (no network, or the server '
              'is down): $e'
          : '$e';
    }
    await db.recordRecordsUpload(state.receiver, error: result.error);
    return result;
  }
}
