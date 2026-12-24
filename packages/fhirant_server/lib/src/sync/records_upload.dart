/// This server's records sent to its receiving server automatically, and
/// that server's changes brought down, as each happens.
///
/// The server on the ground holds the clinic's records; until they reach
/// the cloud server, losing the ground server loses them (hipaa-program
/// 02-risk-analysis.md, risk R3). So while the server runs it syncs with
/// the receiving server its access log goes to ([FhirAntDb.auditForwarding]),
/// as itself, a server ([MainServerSync.startAsServer]): every version
/// saved here goes up, and what changed there comes down. A run with
/// nothing new is one history read there (tool/idle_sync_cost_2026-12-09/result.txt).
///
/// When it runs (Grey 2026-12-24: an open socket, never a timer):
/// - once when the server starts;
/// - when a record is saved here by anyone but this sync
///   ([RecordsUpload.changed]);
/// - when the receiving server says something changed there, over the
///   socket this server holds to it ([MainServerSync.watchRecords]), and
///   each time that socket connects, so what changed while it was down
///   comes too.
///
/// A save while a run is going starts one more run after it, so nothing
/// saved during a run waits for the next save. The socket, once broken,
/// is opened again after 1 second, doubling to 64 seconds, as Scarab's
/// phones wait (Scarab 4ffe7a7, 2026-12-22); a connection resets the wait,
/// and each opening runs an upload. A run that could not go through
/// while the socket is bound (another sync held the store, or the
/// receiving server failed) is tried again on the same waits, so a change
/// there is never left waiting for the next one; a run that goes through
/// resets them.
///
/// The receiving server lets it do so only when its administrator ticks
/// "Keeps this server's records" on this server's registration; until
/// then each run stops at the sign-in and says so, and the socket is
/// refused and opened again on the waits above, each time with a run.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/handlers/sync_handler.dart'
    show syncPeerProblem;
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart'
    show deviceSkippedTypes, syncSkippedTypes;
import 'package:http/http.dart' as http;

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
  /// An upload of [db]'s records through the sync [sync] makes. The socket
  /// to the receiving server is opened again after [firstRetry], doubling
  /// to [lastRetry].
  RecordsUpload(
    this.db, {
    required this.sync,
    this.firstRetry = const Duration(seconds: 1),
    this.lastRetry = const Duration(seconds: 64),
  }) : _retry = firstRetry;

  /// This server's store.
  final FhirAntDb db;

  /// The sync with the receiving server, made for each run.
  final MainServerSync Function() sync;

  /// The first wait before the socket is opened again.
  final Duration firstRetry;

  /// The longest wait before the socket is opened again.
  final Duration lastRetry;

  Future<RecordsUploadResult>? _running;
  bool _again = false;

  bool _started = false;
  int _generation = 0;
  String? _receiver;
  String? _ownClientId;
  // Cancelled in [_unlisten].
  // ignore: cancel_subscriptions
  StreamSubscription<NudgeEvent>? _watching;
  Timer? _retryTimer;
  Duration _retry;
  Timer? _runRetryTimer;
  late Duration _runRetry = firstRetry;

  /// How many uploads have run to their end since this started, for a
  /// test that counts them.
  int get runsCompleted => _runsCompleted;
  int _runsCompleted = 0;

  /// Whether the socket to the receiving server is bound now.
  bool get listening => _bound;
  bool _bound = false;

  /// Completes when no upload is running.
  Future<void> get idle async {
    await _running;
  }

  /// Uploads now. A call while a run is going joins it, and that run is
  /// followed by one more: what was saved during it goes too.
  Future<RecordsUploadResult> run() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _runAgainWhileAsked().whenComplete(() {
      _running = null;
    });
  }

  Future<RecordsUploadResult> _runAgainWhileAsked() async {
    RecordsUploadResult result;
    do {
      _again = false;
      result = await _run();
    } while (_again);
    _afterRun(result);
    return result;
  }

  /// Tries a run again that did not go through while the socket is bound:
  /// nothing else would start one until the next change. (While it is not
  /// bound, each opening of it runs one.)
  void _afterRun(RecordsUploadResult result) {
    if (!result.busy && result.error == null) {
      _runRetry = firstRetry;
      return;
    }
    if (!_started || !_bound || result.notConfigured) return;
    if (_runRetryTimer?.isActive ?? false) return;
    final wait = _runRetry;
    _runRetry = _doubled(_runRetry);
    final generation = _generation;
    _runRetryTimer = Timer(wait, () {
      if (!_started || generation != _generation) return;
      unawaited(_runLogged());
    });
  }

  Duration _doubled(Duration d) => Duration(
        microseconds: min(d.inMicroseconds * 2, lastRetry.inMicroseconds),
      );

  /// A record [key] (`Type/id`) was saved or deleted here by the client
  /// [writer]: uploads, unless the sync itself wrote it (this server's own
  /// client_id: what came down from the receiving server), or it is of a
  /// type the sync leaves here. Nothing when no receiving server is set.
  void changed(String key, String? writer) {
    if (!_started || _receiver == null) return;
    if (writer != null && writer == _ownClientId) return;
    final slash = key.indexOf('/');
    final type = slash < 0 ? key : key.substring(0, slash);
    if (syncSkippedTypes.contains(type) || deviceSkippedTypes.contains(type)) {
      return;
    }
    unawaited(_runLogged());
  }

  Future<void> _runLogged() async {
    try {
      await run();
    } on Object catch (e, st) {
      FhirantLogging().logError('Records upload failed', e, st);
    }
  }

  /// Starts: one upload now, and the socket to the receiving server, when
  /// one is set.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    final generation = _generation;
    _ownClientId = (await DeviceIdentity.load(db)).clientId;
    await _listen(generation);
  }

  /// The receiving server was set, changed or cleared: the socket to the
  /// one before closes, and one to the new one opens, with an upload. Of
  /// several calls at once, the last alone opens one.
  Future<void> restart() async {
    if (!_started) return;
    final generation = await _unlisten();
    _retry = firstRetry;
    _runRetry = firstRetry;
    await _listen(generation);
  }

  /// Stops listening. A running upload goes on to its end
  /// ([FhirAntServer.stop] waits for [idle]).
  Future<void> stop() async {
    _started = false;
    await _unlisten();
  }

  /// Closes the socket and calls off every wait; returns the generation a
  /// listen after this one carries, taken before anything waits, so a
  /// later call's makes this one's stale.
  Future<int> _unlisten() async {
    final generation = ++_generation;
    _retryTimer?.cancel();
    _retryTimer = null;
    _runRetryTimer?.cancel();
    _runRetryTimer = null;
    _bound = false;
    final watching = _watching;
    _watching = null;
    await watching?.cancel();
    return generation;
  }

  Future<void> _listen(int generation) async {
    if (!_started || generation != _generation) return;
    final AuditForwarding? state;
    try {
      state = await db.auditForwarding();
    } on Object catch (e, st) {
      // A store read that failed: tried again on the waits.
      FhirantLogging().logError('Records changes could not listen', e, st);
      _openAgainLater(generation);
      return;
    }
    if (!_started || generation != _generation) return;
    _receiver = state?.receiver;
    if (state == null) return;
    final receiver = state.receiver;
    unawaited(_runLogged());
    // An address a sync may not name: each run says so; nothing to listen
    // to.
    if (syncPeerProblem(state.receiver) != null ||
        !state.receiver.trim().startsWith('https://')) {
      return;
    }
    final events = sync().watchRecords(
      mainServer: state.receiver,
      certificate: state.receiverCertificate,
    );
    // Only one listen of a generation gets here (each listen is started
    // once: by start, restart, or the wait after its socket ended), so no
    // socket is left open behind this one.
    assert(_watching == null, 'two sockets to the receiving server');
    _watching = events.listen(
      (event) {
        if (generation != _generation) return;
        switch (event) {
          case NudgeConnected():
            _bound = true;
            _retry = firstRetry;
            unawaited(_runLogged());
          case NudgeChanged():
            unawaited(_runLogged());
          case NudgeEnded(:final reason, :final detail):
            _bound = false;
            FhirantLogging().logInfo(
              'Records changes from $receiver ended '
              '(${reason.name}): $detail',
            );
            _openAgainLater(generation);
        }
      },
      onDone: () {
        if (generation == _generation) _bound = false;
      },
    );
  }

  void _openAgainLater(int generation) {
    if (!_started || generation != _generation) return;
    _watching = null;
    final wait = _retry;
    _retry = _doubled(_retry);
    _retryTimer?.cancel();
    _retryTimer = Timer(wait, () {
      if (!_started || generation != _generation) return;
      unawaited(_listen(generation));
    });
  }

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
        // Someone's sync on the Sync tab, or another process's: it syncs
        // with the same server, and the last result stands meanwhile.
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
    _runsCompleted++;
    return result;
  }
}
