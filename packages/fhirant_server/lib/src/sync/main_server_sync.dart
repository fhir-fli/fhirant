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
        _client = client ?? AuditForwarder.pinnedClient,
        _now = now ?? DateTime.now;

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

  /// The clock the kept sign-ins are timed by; replaced in tests.
  final DateTime Function() _now;

  /// Each person's sign-in at a main server, kept in memory only, by
  /// [_keptKey], until [keepUntilLeft] before it ends. A main server takes
  /// 10 sign-ins a minute from one address ([FhirAntServer.authMaxRequests]),
  /// and a phone signing each person in at every sync was refused there
  /// (Scarab's sync runner, 2026-12-17: the 5th or 6th sync in a minute
  /// with two people). Kept as phone apps keep theirs: Simple its access
  /// token (simple-android LoggedInUserHttpInterceptor), DHIS2 its session
  /// (dhis2-android-sdk PasswordAndCookieAuthenticator). Never written to
  /// the store: a token is a credential, and it lasts five minutes.
  final Map<String, _Kept> _kept = {};

  /// How long a kept sign-in must still have to be used again. A run that
  /// outlasts it signs in again when the main server answers 401
  /// ([RemoteEndpoint.renewToken]).
  static const Duration keepUntilLeft = Duration(seconds: 30);

  /// A kept sign-in's key: the main server's address, the certificate
  /// fingerprint it was pinned to (another server answering at the same
  /// address gets none: review 2026-12-18), this phone's identity, and the
  /// person.
  static String _keptKey(
    Uri peer,
    String? certificate,
    String clientId,
    String personId,
  ) =>
      '$peer\n${certificate ?? ''}\n$clientId\n$personId';

  /// Counts [forget] calls, so a sync running when one is made keeps no
  /// sign-in it gets after it for whom it forgot ([_forgottenAt],
  /// [_forgotAllAt]).
  int _forgets = 0;
  final Map<String, int> _forgottenAt = {};
  int _forgotAllAt = 0;

  bool _forgottenSince(int mark, String personId) =>
      _forgotAllAt > mark || (_forgottenAt[personId] ?? 0) > mark;

  /// Drops the kept sign-in of [personId] at every main server, or every
  /// kept sign-in when null: a person signing out of the phone (Grey
  /// 2026-12-18: the phone syncs a person only while they are signed in).
  /// A sync running now keeps none it gets for them after this.
  void forget([String? personId]) {
    _forgets++;
    if (personId == null) {
      _kept.clear();
      _forgotAllAt = _forgets;
    } else {
      _kept.removeWhere((k, _) => k.endsWith('\n$personId'));
      _forgottenAt[personId] = _forgets;
    }
  }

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
  /// on it: the person signed in on the phone now (Grey 2026-12-18: a
  /// person is synced only while they are signed in; what others saved
  /// waits here for them). Each person the main server has not seen is
  /// asked for there and waits for an administrator's approval; their
  /// saves wait here. Records come down as the first of [people] who can
  /// sign in and may read every record there.
  ///
  /// Each person's sign-in is kept and used again by the next sync until
  /// near its end ([keepUntilLeft]); a person left out of [people] loses
  /// theirs here. [shouldStop], when given, is asked before each write,
  /// and the run stops when it answers true ([SyncStopped]); what went
  /// through stays done. The job's report says, for each of [people],
  /// whether they signed in and why not ([SyncReport.people]).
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
    final mark = _forgets;
    final identity = await DeviceIdentity.load(db);
    String keyOf(String personId) =>
        _keptKey(peer, certificate, identity.clientId, personId);
    // Only the people this sync is for keep a sign-in at this main server.
    final named = {for (final p in people) keyOf(p.id)};
    _kept.removeWhere(
      (k, _) => k.startsWith('$peer\n') && !named.contains(k),
    );
    final client = _client(certificate);
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    final byId = {for (final p in people) p.id: p};
    final signedIn = <String, RemoteEndpoint>{};
    final readsAll = <String>{};
    final refused = <String, String>{};
    // Each person's failure, kept whole so the reason travels with it.
    final failures = <String, PersonSignInFailure>{};
    // Whose endpoint this run took from a kept sign-in, not a new one.
    final fromKept = <String>{};
    SyncReport? report;

    /// Signs [person] in and keeps the sign-in, unless they were
    /// forgotten since this sync began; drops the kept one when refused.
    Future<_Kept> signIn(PhonePerson person) async {
      final key = keyOf(person.id);
      final at = _now();
      try {
        final grant = await personGrantAt(client, base, identity, person);
        final kept = (
          token: grant.token,
          scopes: grant.scopes,
          until: at.add(grant.lifetime),
        );
        if (!_forgottenSince(mark, person.id)) _kept[key] = kept;
        return kept;
      } on PersonSignInFailure {
        _kept.remove(key);
        rethrow;
      }
    }

    void refuse(PhonePerson person, PersonSignInFailure failure) {
      final why = failure.message;
      failures[person.id] = failure;
      refused[person.id] = why;
      report?.people[person.id] =
          (name: person.name, signedIn: false, why: why);
    }

    /// Why [person] may not be synced as any more in this run: they signed
    /// out of the phone since it began (Grey 2026-12-18: a person syncs
    /// only while signed in), or null.
    String? signedOut(PhonePerson person) {
      if (!_forgottenSince(mark, person.id)) return null;
      final why = '${person.name} signed out of this phone';
      if (refused[person.id] != why) {
        refuse(
          person,
          PersonSignInFailure(why, reason: PersonSignInReason.signedOut),
        );
      }
      return why;
    }

    /// The endpoint signed in as [person], or why there is none.
    Future<RemoteEndpoint?> endpointFor(PhonePerson person) async {
      if (signedIn[person.id] case final e?) return e;
      if (refused.containsKey(person.id)) return null;
      try {
        final held = _kept[keyOf(person.id)];
        final reuse =
            held != null && held.until.difference(_now()) > keepUntilLeft;
        final kept = reuse ? held : await signIn(person);
        if (reuse) fromKept.add(person.id);
        if (SmartScopeEnforcer.isUnscopedDataAccessAuthorized(
          kept.scopes,
          'r',
        )) {
          readsAll.add(person.id);
        }
        return signedIn[person.id] = RemoteEndpoint(
          peer,
          token: kept.token,
          client: client,
          // A kept sign-in the main server no longer takes (the account
          // deactivated, its role changed, the person refused on this
          // phone) is signed in again once; refused, the 401 stands and
          // only this person's saves wait (Synchronizer holds them).
          refuseBefore: () => signedOut(person),
          renewToken: () async {
            if (refused.containsKey(person.id)) return null;
            try {
              return (await signIn(person)).token;
            } on PersonSignInFailure catch (e) {
              refuse(person, e);
              return null;
            }
          },
        );
      } on PersonSignInFailure catch (e) {
        refuse(person, e);
        return null;
      }
    }

    /// The first of [people] who may read every record there.
    Future<RemoteEndpoint?> firstReader() async {
      RemoteEndpoint? first;
      for (final p in people) {
        final e = await endpointFor(p);
        if (first == null && e != null && readsAll.contains(p.id)) first = e;
      }
      return first;
    }

    // Every person named is signed in first, so the report says for each
    // whether they could; records come down as the first who may read
    // every record there: the level above's `_history` of every type asks
    // that (history_handler.dart).
    final RemoteEndpoint down;
    try {
      var first = await firstReader();
      // What a kept sign-in granted may be out of date (a role widened
      // since): before saying nobody may read, sign those in again.
      if (first == null && fromKept.isNotEmpty) {
        for (final id in fromKept) {
          _kept.remove(keyOf(id));
          signedIn.remove(id);
          readsAll.remove(id);
        }
        fromKept.clear();
        first = await firstReader();
      }
      if (first == null) {
        // The reason of the whole: everyone's, when they all agree.
        final reasons = {for (final f in failures.values) f.reason};
        throw PersonSignInFailure(
          signedIn.isEmpty
              ? 'Nobody on this phone can sync with $peer yet: '
                  '${[for (final p in people) refused[p.id]].join('; ')}.'
              : 'Nobody on this phone who can sync with $peer may read all '
                  'of its records, so none can be taken down.',
          reason: signedIn.isNotEmpty
              ? PersonSignInReason.cannotReadAll
              : reasons.length == 1
                  ? reasons.single
                  : PersonSignInReason.other,
          people: Map.unmodifiable(failures),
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
      if (signedOut(person) case final why?) {
        return (client: null, why: why, who: person.name);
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
      shouldStop: shouldStop,
      onDone: client.close,
    );
    if (job == null) {
      client.close();
      return null;
    }
    report = job.report;
    for (final p in people) {
      job.report.people[p.id] = (
        name: p.name,
        signedIn: signedIn.containsKey(p.id) && !refused.containsKey(p.id),
        why: refused[p.id],
      );
    }
    return job;
  }

  /// The changes saved on this phone that have not gone up to
  /// [mainServer] yet, each with who saved it and when ([changesWaiting]).
  /// Read here alone: the main server is not asked, so it answers offline.
  /// Throws [ArgumentError] for an address that is not a main server's.
  Future<List<WaitingChange>> waitingToSend({
    required String mainServer,
  }) async {
    final peer = _peerOf(mainServer);
    final identity = await DeviceIdentity.load(db);
    return changesWaiting(
      db: db,
      peer: '$peer',
      local: _localAs(identity),
      alsoSkipped: deviceSkippedTypes,
    );
  }

  /// The changes [mainServer] refused that have not gone through since,
  /// each with the main server's answer, who saved it and when it was
  /// first and last refused ([FhirAntDb.syncRefused]). Every sync tries
  /// them again; one that goes through leaves the list. Read here alone,
  /// so it answers offline. A phone's sync screen lists them and never
  /// says synced while one is held (Grey 2026-12-18). Each is also among
  /// [waitingToSend], the changes not yet on the main server: list them
  /// apart, not added together. Fails with [ArgumentError] for an address
  /// that is not a main server's.
  Future<List<SyncRefusal>> refusedChanges({
    required String mainServer,
  }) async =>
      db.syncRefused('${_peerOf(mainServer)}');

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
  PersonSignInFailure(
    this.message, {
    this.reason = PersonSignInReason.other,
    this.status,
    this.people = const {},
  });

  /// Why, in words.
  final String message;

  /// Why, for a phone to act on without reading [message].
  final PersonSignInReason reason;

  /// The main server's HTTP status, when it answered with one.
  final int? status;

  /// For a sync no one on the phone could start: each person's failure,
  /// by person id.
  final Map<String, PersonSignInFailure> people;

  @override
  String toString() => message;
}

/// Why a person could not be signed in at the main server.
enum PersonSignInReason {
  /// The main server waits for an administrator to approve them on this
  /// phone.
  waiting,

  /// An administrator refused them on this phone.
  refused,

  /// Their account there is deactivated, or there is none.
  deactivated,

  /// The main server does not know this phone (RFC 6749 §5.2
  /// `invalid_client`): it is not joined, or was removed.
  unknownPhone,

  /// They signed out of this phone while the sync ran.
  signedOut,

  /// Some could sign in, but none may read every record, so none can be
  /// taken down.
  cannotReadAll,

  /// Anything else: the main server unreachable, or an answer not
  /// understood.
  other;

  /// The `reason` the main server's token endpoint gives (person_grant.dart,
  /// client_credentials.dart).
  static PersonSignInReason? fromWire(Object? value) => switch (value) {
        'waiting' => waiting,
        'refused' => refused,
        'deactivated' => deactivated,
        'unknownPhone' => unknownPhone,
        _ => null,
      };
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
Future<({String token, List<String> scopes, Duration lifetime})> personGrantAt(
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
      reason: PersonSignInReason.fromWire(body?['reason']) ??
          (error == 'invalid_client'
              ? PersonSignInReason.unknownPhone
              : PersonSignInReason.other),
      status: reply.statusCode,
    );
  }
  final token = body?['access_token'];
  if (token is! String) {
    throw PersonSignInFailure('the main server sent no access token');
  }
  final granted = body?['scope'];
  // RFC 6749 §5.1: `expires_in` is RECOMMENDED; without it the token is
  // not kept past this sync ([MainServerSync.keepUntilLeft]).
  final expiresIn = body?['expires_in'];
  return (
    lifetime: Duration(
      seconds: expiresIn is int && expiresIn > 0 ? expiresIn : 0,
    ),
    token: token,
    scopes: granted is String
        ? granted.split(' ').where((s) => s.isNotEmpty).toList()
        : const <String>[],
  );
}

/// A person's sign-in kept between syncs: the token, what it grants, and
/// when it ends.
typedef _Kept = ({String token, List<String> scopes, DateTime until});
