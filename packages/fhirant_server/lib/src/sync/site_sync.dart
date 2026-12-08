/// A phone's sync with its site server.
///
/// A phone that keeps the site's records (Scarab SYNC-PLAN.md) holds them in
/// a fhirant store of its own. It syncs with the site by the same `$sync`
/// merge two fhirant servers use (sync_job.dart: field by field, the later
/// save winning a field both changed), run on the phone against its own
/// store through fhirant's request handling in process, with no port open
/// ([LocalEndpoint]).
///
/// The phone signs in at the site as itself (SMART Backend Services,
/// deviceSignIn) for [auditForwardScope] and [deviceRecordsScope]; the site
/// registers it as a device, which never has the site's own authority
/// (fhirant_server SmartScopeEnforcer.isSystemAuthorized). Its token lasts
/// five minutes; a longer run signs in again when the site answers 401
/// ([RemoteEndpoint.renewToken]).
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/device_join.dart';
import 'package:fhirant_server/src/handlers/sync_handler.dart'
    show syncPeerKey, syncPeerProblem;
import 'package:fhirant_server/src/middlewares/auth_middleware.dart'
    show appRole;
import 'package:fhirant_server/src/services/storage_floor.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

/// Starts this phone's syncs with its site.
class SiteSync {
  /// A sync of [db] through [router] (`FhirAntServer.createRouter()` over
  /// [db]), served in process at [localBase]. [jobs] is the store's one
  /// record of the running sync; [floor], when given, keeps writes here
  /// above the disk's floor. [client] makes the HTTP client for the site,
  /// given its pinned certificate fingerprint ([AuditForwarder.pinnedClient]
  /// unless replaced, in tests).
  SiteSync(
    this.db, {
    required this.router,
    required this.localBase,
    SyncJobs? jobs,
    this.floor,
    http.Client Function(String? certificate)? client,
  })  : jobs = jobs ?? SyncJobs(),
        _client = client ?? AuditForwarder.pinnedClient;

  /// This phone's store.
  final FhirAntDb db;

  /// fhirant's request handling over [db].
  final Handler router;

  /// Where [router] is served in process.
  final Uri localBase;

  /// The store's one record of the running sync.
  final SyncJobs jobs;

  /// The disk's floor for writes here, or null.
  final StorageFloor? floor;

  final http.Client Function(String? certificate) _client;

  /// The scopes the phone signs in for: those it is registered for when
  /// it joins ([deviceJoinScopes]).
  static const List<String> scopes = deviceJoinScopes;

  /// Registers this phone at the site [invitation] names, with the site's
  /// one-time code (auth/device_join.dart): its client_id and public key.
  /// Then [start] can sign in there. Throws [DeviceJoinFailure] when the
  /// site refuses, and [ArgumentError] for an address that is not https.
  Future<void> join(DeviceInvitation invitation) async {
    final site = Uri.parse(invitation.site.trim());
    if (site.scheme != 'https' || site.host.isEmpty) {
      throw ArgumentError.value(invitation.site, 'site', 'must be https');
    }
    final base = Uri.parse(site.toString().endsWith('/') ? '$site' : '$site/');
    final identity = await DeviceIdentity.load(db);
    final client = _client(invitation.certificate);
    try {
      final reply = await client.post(
        base.resolve('auth/register-device'),
        headers: {
          'Authorization': 'Bearer ${invitation.code}',
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode({
          'client_id': identity.clientId,
          'jwks': identity.publicJwks,
          'token_endpoint_auth_method': 'private_key_jwt',
        }),
      );
      if (reply.statusCode != 201) {
        String? why;
        try {
          final j = jsonDecode(reply.body);
          if (j is Map<String, dynamic>) {
            why = (j['error_description'] ?? j['error']) as String?;
          }
        } on FormatException {
          why = null;
        }
        throw DeviceJoinFailure(
          why ?? 'the site refused this phone (${reply.statusCode})',
          status: reply.statusCode,
        );
      }
    } finally {
      client.close();
    }
  }

  /// Signs in at [site] (https; [certificate] is its SHA-256 fingerprint
  /// when no authority signed it) and starts a sync with it. Returns the
  /// job, or null when one is already running on this store. Throws
  /// [DeviceSignInFailure] when the site does not let the phone in, and
  /// [ArgumentError] for an address that is not a site's.
  Future<SyncJob?> start({required String site, String? certificate}) async {
    final problem = syncPeerProblem(site);
    if (problem != null) {
      throw ArgumentError.value(site, 'site', problem.message);
    }
    final peer = Uri.parse(syncPeerKey(Uri.parse(site.trim())));
    if (peer.scheme != 'https') {
      throw ArgumentError.value(site, 'site', 'must be an https address');
    }
    final identity = await DeviceIdentity.load(db);
    final client = _client(certificate);
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    Future<String> signIn() =>
        deviceSignIn(client, base, identity, scopes: scopes);
    final String token;
    try {
      token = await signIn();
    } catch (_) {
      client.close();
      rethrow;
    }
    final remote = RemoteEndpoint(
      peer,
      token: token,
      client: client,
      renewToken: signIn,
    );
    final job = await jobs.start(
      db: db,
      peer: '$peer',
      // The phone's own store, written as the phone itself: its client_id
      // names it in the access log, as the site names it there.
      local: SyncClient(
        LocalEndpoint(router, localBase, {
          'userId': -1,
          'username': identity.clientId,
          'role': appRole,
          'client_id': identity.clientId,
          'scopes': const [deviceRecordsScope],
        }),
      ),
      remote: SyncClient(remote),
      // The site is the phone's upstream: it is sent every version the
      // phone saved, not only the merged record (Grey 2026-12-08).
      peerIsUpstream: true,
      floor: floor,
      onDone: remote.close,
    );
    if (job == null) remote.close();
    return job;
  }
}

/// The site did not register this phone: [message] says why, as the site
/// put it; [status] is its HTTP status.
class DeviceJoinFailure implements Exception {
  DeviceJoinFailure(this.message, {required this.status});

  /// Why.
  final String message;

  /// The site's HTTP status: 401 for a code that is unknown, used or past
  /// its time.
  final int status;

  @override
  String toString() => 'DeviceJoinFailure($status): $message';
}
