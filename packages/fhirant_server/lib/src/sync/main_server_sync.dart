/// A phone's sync with its main server.
///
/// A phone that keeps the main server's records (Scarab SYNC-PLAN.md) holds
/// them in a fhirant store of its own. The main server is the level above it
/// (Grey 2026-12-15): the phone sends up what it saved and takes down the
/// main server's current records (sync_job.dart [Synchronizer]); the main
/// server settles any clash (upper_side.dart). The phone's side runs against
/// its own store through fhirant's request handling in process, with no port
/// open ([LocalEndpoint]). The ground server syncs with the cloud server the
/// same way, as the cloud server's device (records_upload.dart).
///
/// The phone signs in at the main server as itself (SMART Backend Services,
/// deviceSignIn) for [auditForwardScope] and [deviceRecordsScope]; the main
/// server registers it as a device, which never has the main server's own
/// authority
/// (fhirant_server SmartScopeEnforcer.isSystemAuthorized). Its token lasts
/// five minutes; a longer run signs in again when the main server answers 401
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
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

/// Starts this phone's syncs with its main server.
class MainServerSync {
  /// A sync of [db] through [router] (`FhirAntServer.createRouter()` over
  /// [db]), served in process at [localBase]. [jobs] is the store's one record
  /// of the running sync; [floor], when given, keeps writes here above the
  /// disk's floor. [client] makes the HTTP client for the main server, given
  /// its pinned certificate fingerprint ([AuditForwarder.pinnedClient] unless
  /// replaced, in tests).
  MainServerSync(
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

  /// Registers this phone at the main server [invitation] names, with its
  /// one-time code (auth/device_join.dart): its client_id and public key.
  /// Then [start] can sign in there. Throws [DeviceJoinFailure] when the
  /// main server refuses, and [ArgumentError] for an address that is not https.
  Future<void> join(DeviceInvitation invitation) async {
    final mainServer = Uri.parse(invitation.mainServer.trim());
    if (mainServer.scheme != 'https' || mainServer.host.isEmpty) {
      throw ArgumentError.value(
        invitation.mainServer,
        'mainServer',
        'must be https',
      );
    }
    final base = Uri.parse(
      '$mainServer'.endsWith('/') ? '$mainServer' : '$mainServer/',
    );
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
            // A main server's answer is not trusted to have the shape
            // RFC 7591 section 3.2.2 gives it: anything but a string is no
            // reason, and the status still says it was refused.
            final description = j['error_description'];
            final error = j['error'];
            why = description is String
                ? description
                : error is String
                    ? error
                    : null;
          }
        } on FormatException {
          why = null;
        }
        throw DeviceJoinFailure(
          why ?? 'the main server refused this phone (${reply.statusCode})',
          status: reply.statusCode,
        );
      }
    } finally {
      client.close();
    }
  }

  /// Signs in at [mainServer] (https; [certificate] is its SHA-256 fingerprint
  /// when no authority signed it) and starts a sync with it. Returns the
  /// job, or null when one is already running on this store. Throws
  /// [DeviceSignInFailure] when the main server does not let the phone in,
  /// and [ArgumentError] for an address that is not a main server's.
  Future<SyncJob?> start({
    required String mainServer,
    String? certificate,
  }) async {
    final problem = syncPeerProblem(mainServer);
    if (problem != null) {
      throw ArgumentError.value(mainServer, 'mainServer', problem.message);
    }
    final peer = Uri.parse(syncPeerKey(Uri.parse(mainServer.trim())));
    if (peer.scheme != 'https') {
      throw ArgumentError.value(
        mainServer,
        'mainServer',
        'must be an https address',
      );
    }
    final identity = await DeviceIdentity.load(db);
    final client = _client(certificate);
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    Future<String> signIn() =>
        deviceSignIn(client, base, identity, scopes: scopes);
    final String token;
    try {
      final grant = await deviceGrant(client, base, identity, scopes: scopes);
      // Registered there for the access log alone: a sync would be refused
      // record by record, so it stops here and says what to change. The
      // server writes a grant of all five permissions as `system/*.*`
      // (SmartScopeEnforcer.grantScopes), so the grant is compared by what
      // it permits, not as text.
      const records = [deviceRecordsScope];
      final permitted = SmartScopeEnforcer.grantScopes(
        records,
        grant.scopes,
        patientContext: false,
      );
      final needed = SmartScopeEnforcer.grantScopes(
        records,
        records,
        patientContext: false,
      );
      if (!(permitted.length == needed.length &&
          needed.every(permitted.contains))) {
        throw DeviceSignInFailure(
          '$peer lets this device send its access log but not keep its '
          "records: its administrator ticks \"Keeps this server's records\" "
          "on this device's registration there (Apps tab).",
        );
      }
      token = grant.token;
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
      // names it in the access log, as the main server names it there.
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
      alsoSkipped: deviceSkippedTypes,
      floor: floor,
      onDone: remote.close,
    );
    if (job == null) remote.close();
    return job;
  }
}

/// The main server did not register this phone: [message] says why, as
/// the main server put it; [status] is its HTTP status.
class DeviceJoinFailure implements Exception {
  DeviceJoinFailure(this.message, {required this.status});

  /// Why.
  final String message;

  /// The main server's HTTP status: 401 for a code that is unknown, used or
  /// past its time.
  final int status;

  @override
  String toString() => 'DeviceJoinFailure($status): $message';
}
