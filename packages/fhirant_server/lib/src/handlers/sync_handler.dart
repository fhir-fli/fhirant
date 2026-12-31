import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show requireAdmin;
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:shelf/shelf.dart';

/// `POST /$sync` (admin or a `system/` scope, enforced by the authorization
/// layer as for `$reindex`): syncs this server now with the level above it,
/// the receiving server stored here (`admin/audit-forwarding`), signed in
/// there as this server itself, as the automatic upload does
/// (sync/records_upload.dart): what was saved here goes up with
/// `$sync-up`, the level above settles any clash, and its current records
/// come down with `$sync-down` (sync_job.dart [Synchronizer]; Grey
/// 2026-12-15: there is always a server above that decides).
///
/// It takes no address. It took one (`peer`, with a `token` for it), so
/// one administrator synced this server with any server they named, and
/// what that server sent down was taken as the level above's (Grey
/// 2026-12-30: the level above is stored once and changed only with a
/// second administrator, `FhirAntDb.requestReceiverChange`). 400 for a
/// request that still names one; 409 when no receiving server is stored.
///
/// Asynchronous, as `$reindex` is: 202 with `Content-Location` to
/// `/$sync-status`; 409 while one is running; 502 when the receiving
/// server does not let this server in or cannot be reached.
Future<Response> syncKickoffHandler(
  Request request, {
  required FhirAntDb db,
  required SyncJobs jobs,
  required MainServerSync Function() sync,
}) async {
  final read = await readOperationParameters(request);
  if (read.refusal != null) return read.refusal!;
  // In the body or in the address: a caller who names a server is told
  // it was not used, never synced with another in silence.
  final named = {...read.params.keys, ...request.url.queryParameters.keys};
  if (named.contains('peer') || named.contains('token')) {
    return outcomeResponse(
      400,
      'invalid',
      r'$sync takes no peer and no token: it syncs with the receiving '
          'server stored on this one (admin/audit-forwarding).',
    );
  }
  final above = await db.auditForwarding();
  if (above == null) {
    return outcomeResponse(
      409,
      'conflict',
      'No receiving server is stored on this server to sync with.',
    );
  }
  // Said before this server signs in above: a sync that waits on the
  // receiving server would hold the answer as long. The start below
  // still decides (the store's lease), so two at once start one.
  final running = await db.syncLease();
  if (running != null &&
      DateTime.now().difference(running.heartbeat) < jobs.staleAfter) {
    return _alreadyRunning(running);
  }
  final SyncJob? job;
  try {
    job = await sync().startAsServer(
      mainServer: above.receiver,
      certificate: above.receiverCertificate,
    );
  } on Object catch (e) {
    return outcomeResponse(
      502,
      'transient',
      'Could not start a sync with ${above.receiver}: $e',
    );
  }
  if (job == null) return _alreadyRunning(await db.syncLease());
  FhirantLogging().logInfo(
    '\$sync with ${job.peer} started by ${Principal.of(request)?.username}',
  );
  final origin = request.requestedUri;
  final status = Uri(
    scheme: origin.scheme,
    host: origin.host,
    port: origin.hasPort ? origin.port : null,
    path: r'/$sync-status',
  );
  return Response(
    202,
    headers: {
      'Content-Location': '$status',
      'Content-Type': 'application/fhir+json',
    },
    body: jsonEncode({
      'resourceType': 'OperationOutcome',
      'issue': [
        {
          'severity': 'information',
          'code': 'informational',
          'diagnostics': 'Sync with ${job.peer} started '
              '${job.started.toIso8601String()}.',
        },
      ],
    }),
  );
}

Response _alreadyRunning(
  ({String holder, String peer, DateTime started, DateTime heartbeat})? lease,
) =>
    outcomeResponse(
      409,
      'conflict',
      lease == null
          ? r'A $sync is already running; poll its status.'
          : 'A sync with ${lease.peer} has been running since '
              '${_instant(lease.started)}; one runs at a time.',
    );

/// Why [peerText] cannot be a server to sync with (its issue code and the
/// explanation), or null when it can: the https base URL of a server, with
/// no user name or password in it. Plain http is refused: the sign-in, the
/// token and every record would cross the network readable (HIPAA
/// 164.312(e)(1); hipaa-program 02-risk-analysis.md R16). A user name or
/// password in the URL would be logged, returned by `$sync-status` and
/// kept as the bookkeeping key.
({String code, String message})? syncPeerProblem(Object? peerText) {
  final peer = peerText is String ? Uri.tryParse(peerText.trim()) : null;
  if (peer == null || peer.scheme != 'https' || peer.host.isEmpty) {
    return (
      code: 'required',
      message: 'The address must be the https base URL of the server to '
          'sync with; plain http would send the sign-in and every record '
          'readable.',
    );
  }
  if (peer.userInfo.isNotEmpty) {
    return (
      code: 'invalid',
      message: 'The address must not carry a user name or password.',
    );
  }
  return null;
}

/// The key a peer's bookkeeping is kept under: its base URL with no query,
/// fragment or trailing slash.
String syncPeerKey(Uri peer) => Uri(
      scheme: peer.scheme,
      host: peer.host,
      port: peer.hasPort ? peer.port : null,
      path: peer.path.replaceFirst(RegExp(r'/+$'), ''),
    ).toString();

/// `GET /$sync-status`: 202 while the sync runs, 200 with a Parameters of
/// what it did when it finished, 500 when it stopped early, 404 when none
/// was started in this process.
///
/// A sync another process on this device runs (the phone's Administration
/// screen, or the server while the screen asks) holds the store's lease:
/// 202 with its peer and start, the counts being that process's own.
Future<Response> syncStatusHandler(
  Request request,
  SyncJobs jobs,
  FhirAntDb db,
) async {
  final job = jobs.current;
  if (job == null || !job.running) {
    final lease = await db.syncLease();
    if (lease != null &&
        DateTime.now().difference(lease.heartbeat) < jobs.staleAfter) {
      return Response(
        202,
        headers: {
          'X-Progress': 'Syncing with ${lease.peer} since '
              '${_instant(lease.started)}, started elsewhere on this device',
          'Retry-After': '5',
        },
      );
    }
  }
  if (job == null) {
    return outcomeResponse(404, 'not-found', r'No $sync has been run.');
  }
  if (job.running) {
    return Response(
      202,
      headers: {
        'X-Progress': 'Syncing with ${job.peer} since '
            '${job.started.toIso8601String()}: '
            '${job.report.considered} resources to compare',
        'Retry-After': '5',
      },
    );
  }
  if (job.error != null) {
    return outcomeResponse(500, 'exception', 'Sync failed: ${job.error}');
  }
  final r = job.report;
  Map<String, dynamic> integer(String name, int value) =>
      {'name': name, 'valueInteger': value};
  Map<String, dynamic> text(String name, String value) =>
      {'name': name, 'valueString': value};
  return Response(
    200,
    headers: {'Content-Type': 'application/fhir+json'},
    body: jsonEncode({
      'resourceType': 'Parameters',
      'parameter': [
        {'name': 'peer', 'valueUrl': job.peer},
        {'name': 'started', 'valueInstant': _instant(job.started)},
        {'name': 'finished', 'valueInstant': _instant(job.finished!)},
        integer('considered', r.considered),
        integer('unchanged', r.unchanged),
        integer('writtenToPeer', r.writtenToPeer),
        integer('writtenHere', r.writtenHere),
        integer('deletedOnPeer', r.deletedOnPeer),
        integer('deletedHere', r.deletedHere),
        for (final c in r.conflicts) text('conflict', c),
        for (final c in r.retryLater) text('retryLater', c),
        for (final w in r.waiting) text('waiting', w),
        for (final f in r.failures) text('failure', f),
      ],
    }),
  );
}

/// `GET /admin/sync-peers` (administrators): every server a sync with this
/// one completed with, newest first, and when it last did
/// (`{"peers": [{"peer": "<base URL>", "last_run": "<instant>"}]}`). The
/// Administration screen offers these to sync with again.
Future<Response> syncPeersHandler(Request request, FhirAntDb db) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  return Response.ok(
    jsonEncode({
      'peers': [
        for (final p in await db.syncPeers())
          {
            'peer': p.peer,
            if (p.lastRun != null) 'last_run': _instant(p.lastRun!),
          },
      ],
    }),
    headers: {'Content-Type': 'application/json'},
  );
}

String _instant(DateTime t) => t.toUtc().toIso8601String();
