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
/// A phone syncs as the people on it, not as itself (Grey 2026-12-15: "it
/// should be the person, not the device"; 2026-12-16: one account per
/// person, made from the phone, synced once an administrator approves it).
/// [startAsPeople]: each version goes up as the person who saved it
/// (`FhirAntDb.versionSavers`), signed in by the phone vouching for them
/// (auth/person_grant.dart on the main server); records come down as the
/// first person named who can sign in. The phone itself is registered at
/// the main server for its access log alone ([deviceJoinScopes]), as
/// DHIS2, Simple and CommCare phones sync as their user.
///
/// The ground server syncs with the cloud server as itself, a server
/// ([startAsServer]): signed in with SMART Backend Services for
/// [auditForwardScope] and [deviceRecordsScope], ticked on its registration
/// at the cloud server; a device never has the cloud server's own authority
/// (SmartScopeEnforcer.isSystemAuthorized).
///
/// Every token lasts five minutes; a longer run signs in again when the
/// level above answers 401 ([RemoteEndpoint.renewToken]).
library;

import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/device_join.dart';
import 'package:fhirant_server/src/auth/person_grant.dart' show personGrantType;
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
    DateTime Function()? now,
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

  /// The scopes a server signs in for at the server above it
  /// ([startAsServer]): its access log and that server's records.
  static const List<String> scopes = [auditForwardScope, deviceRecordsScope];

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

  /// The level above's base URL for [mainServer], checked: https, and one a
  /// sync may name. Throws [ArgumentError].
  static Uri _peerOf(String mainServer) {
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
    return peer;
  }

  /// This store, written as the phone or server itself: its client_id
  /// names it in its own access log. Records coming down are no one's save
  /// here, so none is recorded as a person's.
  SyncClient _localAs(DeviceIdentity identity) => SyncClient(
        LocalEndpoint(router, localBase, {
          'userId': -1,
          'username': identity.clientId,
          'role': appRole,
          'client_id': identity.clientId,
          'scopes': const [deviceRecordsScope],
        }),
      );

  /// Starts this phone's sync with [mainServer] (https; [certificate] is
  /// its SHA-256 fingerprint when no authority signed it) as the [people]
  /// on it. Each person the main server has not seen is asked for there
  /// and waits for an administrator's approval; their saves wait here.
  /// Records come down as the first of [people] who can sign in and may
  /// read every record there, so the person using the phone now goes
  /// first.
  ///
  /// Returns the job, or null when one is already running on this store.
  /// Throws [PersonSignInFailure] when none of [people] can sign in, and
  /// [ArgumentError] for an address that is not a main server's or no
  /// people.
  Future<SyncJob?> startAsPeople({
    required String mainServer,
    String? certificate,
    required List<PhonePerson> people,
    bool Function()? shouldStop,
  }) async {
    final peer = _peerOf(mainServer);
    if (people.isEmpty) {
      throw ArgumentError.value(people, 'people', 'name at least one person');
    }
    final identity = await DeviceIdentity.load(db);
    final client = _client(certificate);
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    final byId = {for (final p in people) p.id: p};
    final signedIn = <String, RemoteEndpoint>{};
    final readsAll = <String>{};
    final refused = <String, String>{};

    /// The endpoint signed in as [person], or why there is none.
    Future<RemoteEndpoint?> endpointFor(PhonePerson person) async {
      if (signedIn[person.id] case final e?) return e;
      if (refused.containsKey(person.id)) return null;
      Future<String> signIn() =>
          personSignIn(client, base, identity, person: person);
      try {
        final grant = await personGrantAt(client, base, identity, person);
        if (SmartScopeEnforcer.isUnscopedDataAccessAuthorized(
          grant.scopes,
          'r',
        )) {
          readsAll.add(person.id);
        }
        return signedIn[person.id] = RemoteEndpoint(
          peer,
          token: grant.token,
          client: client,
          renewToken: signIn,
        );
      } on PersonSignInFailure catch (e) {
        refused[person.id] = e.message;
        return null;
      }
    }

    // Records come down as the first person who may read every record
    // there: the level above's `_history` of every type asks that
    // (history_handler.dart).
    final RemoteEndpoint down;
    try {
      RemoteEndpoint? first;
      for (final p in people) {
        final e = await endpointFor(p);
        if (e != null && readsAll.contains(p.id)) {
          first = e;
          break;
        }
      }
      if (first == null) {
        throw PersonSignInFailure(
          signedIn.isEmpty
              ? 'Nobody on this phone can sync with $peer yet: '
                  '${[for (final p in people) refused[p.id]].join('; ')}.'
              : 'Nobody on this phone who can sync with $peer may read all '
                  'of its records, so none can be taken down.',
        );
      }
      down = first;
    } catch (_) {
      client.close();
      rethrow;
    }

    Future<UpSender> upAs(String? saver) async {
      if (saver == null) {
        return (
          client: null,
          why: 'who saved it is not recorded on this phone',
          who: 'nobody',
        );
      }
      final person = byId[saver];
      if (person == null) {
        return (
          client: null,
          why: 'it was saved by $saver, who is not among the people this '
              'sync was started for',
          who: saver,
        );
      }
      final endpoint = await endpointFor(person);
      return (
        client: endpoint == null ? null : SyncClient(endpoint),
        why: refused[person.id],
        who: person.name,
      );
    }

    final job = await jobs.start(
      db: db,
      peer: '$peer',
      local: _localAs(identity),
      remote: SyncClient(down),
      upAs: upAs,
      alsoSkipped: deviceSkippedTypes,
      floor: floor,
      onDone: client.close,
    );
    if (job == null) client.close();
    return job;
  }

  void forget([String? personId]) {}

  Future<List<WaitingChange>> waitingToSend({
    required String mainServer,
  }) async =>
      const [];

  /// Signs in at [mainServer] (https; [certificate] is its SHA-256
  /// fingerprint when no authority signed it) as this server and starts a
  /// sync with it: the ground server with the cloud server
  /// (records_upload.dart). Returns the job, or null when one is already
  /// running on this store. Throws [DeviceSignInFailure] when the server
  /// above does not let this one in, and [ArgumentError] for an address
  /// that is not one a sync may name.
  Future<SyncJob?> startAsServer({
    required String mainServer,
    String? certificate,
  }) async {
    final peer = _peerOf(mainServer);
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
      local: _localAs(identity),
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

/// A person on a phone, as the phone knows them: their one id on every
/// phone (a `urn:uuid`) and their name.
class PhonePerson {
  /// A person.
  const PhonePerson({required this.id, required this.name});

  /// Their one id on every phone.
  final String id;

  /// Their full name; the main server makes their account under it.
  final String name;
}

/// Why a phone could not sign in at its main server as a person on it:
/// [message] says why, as the main server put it (waiting for an
/// administrator's approval, refused, the phone not registered).
class PersonSignInFailure implements Exception {
  /// A failure.
  PersonSignInFailure(this.message);

  /// Why.
  final String message;

  @override
  String toString() => message;
}

/// Signs [person] in at the main server at [base], the phone vouching for
/// them with an assertion signed by its own key (auth/person_grant.dart on
/// the main server; RFC 7523 §2.1). Returns the access token. The first
/// time, the main server records the ask and refuses until an
/// administrator approves it. Throws [PersonSignInFailure].
Future<String> personSignIn(
  http.Client client,
  Uri base,
  DeviceIdentity identity, {
  required PhonePerson person,
}) async =>
    (await personGrantAt(client, base, identity, person)).token;

/// [personSignIn], with the scopes the main server granted. RFC 6749
/// §5.1: `scope` is "OPTIONAL, if identical to the scope requested by the
/// client"; none were asked for, so a reply without it granted nothing
/// known here.
Future<({String token, List<String> scopes})> personGrantAt(
  http.Client client,
  Uri base,
  DeviceIdentity identity,
  PhonePerson person,
) async {
  final String endpoint;
  try {
    endpoint = await tokenEndpointOf(client, base);
  } on DeviceSignInFailure catch (e) {
    throw PersonSignInFailure(e.message);
  }
  final reply = await client.post(
    Uri.parse(endpoint),
    headers: {'Content-Type': 'application/x-www-form-urlencoded'},
    body: {
      'grant_type': personGrantType,
      'assertion': identity.signPersonAssertion(
        endpoint,
        person: person.id,
        name: person.name,
      ),
    },
  );
  Map<String, dynamic>? body;
  try {
    final j = jsonDecode(reply.body);
    if (j is Map<String, dynamic>) body = j;
  } on FormatException {
    body = null;
  }
  if (reply.statusCode != 200) {
    // A main server's answer is not trusted to have RFC 6749 §5.2's shape:
    // anything but a string is no reason.
    final why = body?['error_description'];
    final error = body?['error'];
    throw PersonSignInFailure(
      why is String
          ? why
          : error == 'invalid_client'
              ? 'the main server does not know this phone: is it joined?'
              : '${person.name} was refused (${reply.statusCode})',
    );
  }
  final token = body?['access_token'];
  if (token is! String) {
    throw PersonSignInFailure('the main server sent no access token');
  }
  final granted = body?['scope'];
  return (
    token: token,
    scopes: granted is String
        ? granted.split(' ').where((s) => s.isNotEmpty).toList()
        : const <String>[],
  );
}

class WaitingChange {
  const WaitingChange(this.key, this.versionId, this.savedAt, this.savedBy);
  final String key;
  final String versionId;
  final DateTime savedAt;
  final String? savedBy;
}
