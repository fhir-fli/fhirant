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

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/auth/device_join.dart';
import 'package:fhirant_server/src/auth/person_grant.dart' show personGrantType;
import 'package:fhirant_server/src/auth/request_authorization.dart'
    show wholeHistoryIsOwnBy;
import 'package:fhirant_server/src/handlers/sync_handler.dart'
    show syncPeerKey, syncPeerProblem;
import 'package:fhirant_server/src/live/live_updates.dart' show LiveUpdates;
import 'package:fhirant_server/src/middlewares/auth_middleware.dart'
    show appRole;
import 'package:fhirant_server/src/services/storage_floor.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/live_client.dart';
import 'package:fhirant_server/src/sync/nudge_client.dart';
import 'package:fhirant_server/src/sync/people_remote.dart';
import 'package:fhirant_server/src/sync/person_sign_in_reason.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart' show DownRecord;
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

export 'package:fhirant_server/src/sync/live_client.dart'
    show
        LiveApplied,
        LiveClosed,
        LiveConnected,
        LiveEvent,
        LiveSyncNeeded,
        LiveSyncReason,
        LiveSynced;
export 'package:fhirant_server/src/sync/nudge_client.dart'
    show NudgeChanged, NudgeConnected, NudgeEnded, NudgeEvent;
export 'package:fhirant_server/src/sync/person_sign_in_reason.dart';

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
    HttpClient Function(String? certificate)? socketClient,
    DateTime Function()? now,
    this.liveQuiet = const Duration(
      seconds: LiveUpdates.heartbeatSeconds * 2 + 30,
    ),
    this.liveHandshakeWithin = const Duration(seconds: 30),
    this.liveRenewBefore = const Duration(minutes: 5),
  })  : jobs = jobs ?? SyncJobs(),
        _client = client ?? AuditForwarder.pinnedClient,
        _socketClient = socketClient ?? AuditForwarder.pinnedHttpClient,
        _now = now ?? DateTime.now;

  /// How long live updates go with nothing from the main server before
  /// the line counts as gone ([LiveSyncReason.heartbeatsMissed]): two
  /// heartbeats missed, and half a minute for a slow network.
  final Duration liveQuiet;

  /// How long the main server has to answer a live bind.
  final Duration liveHandshakeWithin;

  /// How long before a live binding ends the phone binds again.
  final Duration liveRenewBefore;

  final HttpClient Function(String? certificate) _socketClient;

  /// The live updates running, by main server and person ([live]).
  final Map<String, ({LiveRun run, Uri peer, String? certificate})> _lives = {};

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
  /// A sync running now keeps none it gets for them after this. Their live
  /// updates end ([LiveClosed]) and the Subscription this phone made for
  /// them is deleted at the main server, while the sign-in kept still
  /// lets it; one left (offline) is bound again at their next sign-in.
  void forget([String? personId]) {
    _forgets++;
    _endLive(personId);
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
    // Who had left this phone when this run began: it records nobody who
    // left after (FhirAntDb.setPersonScopes), whichever process they left
    // through.
    final leftMark = await db.leftMark();
    final identity = await DeviceIdentity.load(db);
    String keyOf(String personId) =>
        _keptKey(peer, certificate, identity.clientId, personId);
    // What each person's sign-in grants is their reach on this phone at
    // once (FhirAntDb.setPersonScopes): a run that fails takes nothing off
    // the phone that its people may read (fourth review of 2026-12-26).
    Future<void> recordScopes(String personId, List<String> scopes) =>
        db.setPersonScopes('$peer', personId, scopes: scopes, since: leftMark);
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
    // What each person's sign-in grants, as it stands now.
    final granted = <String, List<String>>{};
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
        granted[person.id] = grant.scopes;
        await recordScopes(person.id, grant.scopes);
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
      report?.people[person.id] = (
        name: person.name,
        signedIn: false,
        why: why,
        reason: failure.reason,
      );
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
        granted[person.id] = kept.scopes;
        await recordScopes(person.id, kept.scopes);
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
    Future<PhonePerson?> firstReader() async {
      PhonePerson? first;
      for (final p in people) {
        final e = await endpointFor(p);
        if (first == null && e != null && readsAll.contains(p.id)) first = p;
      }
      return first;
    }

    // Every person named is signed in first, so the report says for each
    // whether they could. Records come down as the first who may read
    // every record there; when none may, as each who signed in, each taking
    // what they may read (Grey 2026-12-26; FHIR Bulk Data STU2 export.html,
    // read 2026-12-26: "The FHIR server SHALL limit the data returned to
    // only those FHIR resources for which the client is authorized"). It
    // used to stop here, so a registration clerk's phone never synced.
    final List<PhonePerson> downPeople;
    try {
      var first = await firstReader();
      // What a kept sign-in granted may be out of date (a role widened
      // since): before taking down as people who may not read every
      // record, sign those in again.
      if (first == null && fromKept.isNotEmpty) {
        for (final id in fromKept) {
          _kept.remove(keyOf(id));
          signedIn.remove(id);
          readsAll.remove(id);
        }
        fromKept.clear();
        first = await firstReader();
      }
      final able = [
        for (final p in people)
          if (signedIn.containsKey(p.id) && !refused.containsKey(p.id)) p,
      ];
      if (able.isEmpty) {
        // Those who lost their access there keep nothing on the phone,
        // though nobody could sync.
        await _forgetLostAccess('$peer', failures);
        // The reason of the whole: everyone's, when they all agree.
        final reasons = {for (final f in failures.values) f.reason};
        throw PersonSignInFailure(
          'Nobody on this phone can sync with $peer yet: '
          '${[for (final p in people) refused[p.id]].join('; ')}.',
          reason:
              reasons.length == 1 ? reasons.single : PersonSignInReason.other,
          people: Map.unmodifiable(failures),
        );
      }
      downPeople = first != null ? [first] : able;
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

    // Each person's place in the main server's history, kept with what
    // they could do there (FhirAntDb.personReach): one who may now read
    // more than when they last synced starts from the beginning, so what
    // they may newly read comes down whatever its age.
    final syncing = [
      for (final p in people)
        if (signedIn.containsKey(p.id) && !refused.containsKey(p.id)) p,
    ];
    // Read after their scopes were recorded: a place kept under other
    // scopes was set back to the beginning there.
    final before = {
      for (final p in syncing) p.id: await db.personReach('$peer', p.id),
    };
    DownAs downAs(PhonePerson p) => (
          personId: p.id,
          client: SyncClient(signedIn[p.id]!),
          since: before[p.id]?.remoteSince,
          scopes: List.of(granted[p.id] ?? const <String>[]),
          scopesNow: () => granted[p.id] ?? const <String>[],
        );
    final remote = PeopleRemote(
      [for (final p in downPeople) downAs(p)],
      fallback: [for (final p in syncing) downAs(p)],
      isRefused: refused.containsKey,
    );
    // Each person's place, kept with the scopes it was read under
    // (FhirAntDb.setPersonPlace): one whose role changed after their
    // history was read starts again from the beginning, so nothing they
    // may now read is passed over.
    Future<void> placesMoved() async {
      for (final p in syncing) {
        // Refused during the run (their sign-in made again and refused),
        // or signed out or left the phone: their place stays as it was.
        if (refused.containsKey(p.id) || _forgottenSince(mark, p.id)) {
          continue;
        }
        if (!remote.latest.containsKey(p.id)) continue;
        await db.setPersonPlace(
          '$peer',
          p.id,
          remoteSince: remote.latest[p.id],
          readWith: remote.readWith[p.id] ?? const [],
          since: leftMark,
        );
      }
    }

    final job = await jobs.start(
      db: db,
      peer: '$peer',
      local: _localAs(identity),
      remote: remote,
      upAs: upAs,
      alsoSkipped: deviceSkippedTypes,
      floor: floor,
      shouldStop: shouldStop,
      onDone: client.close,
      onCursorsMoved: placesMoved,
      // Whether the run went through or not, holding the lease: one found
      // refused for good during it keeps nothing on the phone, and what
      // none of the people left may read is taken off, a take-off a
      // person's leaving could not make while this ran included.
      onEnd: () => _forgetLostAccess('$peer', failures, underLease: true),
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
        reason: failures[p.id]?.reason,
      );
    }
    return job;
  }

  /// Takes off this phone what none of its people may read at [peer]
  /// (each as they last synced there, FhirAntDb.peopleReach), as Couchbase
  /// Lite does by default when a user loses access to a channel (Couchbase
  /// Lite 4.1 replication.html, "Auto-purge on Channel Access Revocation",
  /// read 2026-12-26: "auto-purged from the local database"): a clinician
  /// made a registration clerk keeps no clinical record on the phone. Not
  /// what the phone keeps for itself (its access log, [syncSkippedTypes],
  /// [deviceSkippedTypes]), not a person's own staff records, and not a
  /// record whose newest version here has not gone up (saved here and
  /// not sent, held back or refused): those stay, and are reported until
  /// they go up. Nothing is recorded as deleted: the main server keeps
  /// them as they are.
  ///
  /// Whether a staff record (Practitioner, PractitionerRole) is one of
  /// the phone's people's own is judged on the versions the phone holds
  /// ([_isOwnStaffOf]). Not by asking the main server: it answers a record
  /// that is someone else's and one it does not hold alike (404), and a
  /// clerk's only copy of their own record was taken off when the main
  /// server had lost it (third review of 2026-12-26). A record that stops
  /// being a person's own at the main server stays on the phone as it was
  /// when theirs: nothing they could not read before.
  Future<void> _takeOffUnreadable(String peer) async {
    final reach = await db.peopleReach(peer);
    bool readable(String type) => reach.values
        .any((scopes) => SmartScopeEnforcer.isAuthorized(scopes, type, 'r'));
    final types = {
      for (final type in fhir.R4ResourceType.values)
        if (!syncSkippedTypes.contains('$type') &&
            !deviceSkippedTypes.contains('$type') &&
            !readable('$type'))
          '$type',
    };
    final keys = (await db.keysOfTypes(types)).toList()..sort();
    if (keys.isEmpty) return;
    // Whether a key's newest version here has gone up, as the store holds
    // it now.
    Future<Set<String>> sent(List<String> keys) async {
      final pairs = await db.syncPairs(peer, keys);
      final waiting = await db.syncWaiting(peer);
      return {
        for (final key in keys)
          if (!waiting.contains(key) &&
              pairs[key] != null &&
              pairs[key]!.local ==
                  await db.latestVersionId(
                    key.substring(0, key.indexOf('/')),
                    key.substring(key.indexOf('/') + 1),
                  ))
            key,
      };
    }

    bool isStaff(String key) =>
        key.startsWith('Practitioner/') || key.startsWith('PractitionerRole/');
    // Staff records are settled first, outside the transaction.
    final staffGone = <String>{};
    for (final key in await sent(keys)) {
      if (!isStaff(key)) continue;
      final slash = key.indexOf('/');
      if (!await _isOwnStaffOf(
        key.substring(0, slash),
        key.substring(slash + 1),
        reach.keys.toSet(),
      )) {
        staffGone.add(key);
      }
    }
    // Then, in one transaction, what has still gone up is taken off: a
    // save made here since the look above stays (second review of
    // 2026-12-26).
    await db.transaction(() async {
      final stillSent = await sent(keys);
      final gone = [
        for (final key in keys)
          if (stillSent.contains(key) &&
              (!isStaff(key) || staffGone.contains(key)))
            key,
      ];
      await db.removeLocally(gone);
    });
  }

  /// The people a main server refused at this sign-in for good, not for a
  /// while: deactivated there, or refused on this phone. What they could
  /// read no longer keeps anything on the phone ([_takeOffUnreadable]).
  /// Not one waiting for approval, one who signed out, a phone the main
  /// server does not know (the phone's own removal, which the app handles),
  /// or an answer not understood.
  static bool _lostAccess(PersonSignInFailure failure) =>
      failure.reason == PersonSignInReason.deactivated ||
      failure.reason == PersonSignInReason.refused;

  /// Drops the place and reach at [peer] of each person [failures] says
  /// lost their access there for good ([_lostAccess]), then takes off what
  /// none of the people left may read: at once [underLease] (from inside a
  /// sync run), else once any sync running has ended. (A deactivated
  /// person's old reach kept every record they could read on the phone:
  /// second review of 2026-12-26.)
  Future<void> _forgetLostAccess(
    String peer,
    Map<String, PersonSignInFailure> failures, {
    bool underLease = false,
  }) async {
    final lost = [
      for (final MapEntry(:key, :value) in failures.entries)
        if (_lostAccess(value)) key,
    ];
    for (final id in lost) {
      await db.personLeft(id, peer: peer);
    }
    if (underLease) {
      await _takeOffUnreadable(peer);
    } else if (lost.isNotEmpty) {
      await _takeOffOutsideRun(peer);
    }
  }

  /// [personId] left this phone (their account taken off it, not a sign-out,
  /// which is [forget]): what none of the people left may read at any main
  /// server it synced with is taken off it ([_takeOffUnreadable]), as
  /// Couchbase Lite does for a user who loses access (Couchbase Lite 4.1
  /// replication.html, read 2026-12-26). Their saves not yet sent stay.
  /// A phone with nobody left keeps only what has not gone up.
  Future<void> personLeftPhone(String personId) async {
    forget(personId);
    await db.personLeft(personId);
    for (final p in await db.syncPeers()) {
      await _takeOffOutsideRun(p.peer);
    }
  }

  /// [_takeOffUnreadable] for [peer] holding the store's sync lease, so no
  /// sync, in this process or another, takes records down between the
  /// look and the removal and then records its place past them (third
  /// review of 2026-12-26). When a sync holds it, that sync's end makes
  /// the take-off ([SyncJobs.start] onEnd), with the people's reach as it
  /// stands then.
  ///
  /// When the lease cannot be had now (a sync of this store running, here
  /// or in another process, or the lease of one killed not yet stale), it
  /// is tried again each [SyncJobs.staleAfter] until it is made, so a phone
  /// that does not sync again is not left holding them; any sync's end
  /// makes it first.
  Future<void> _takeOffOutsideRun(String peer) async {
    if (await jobs.whileHolding(db, peer, () => _takeOffUnreadable(peer))) {
      return;
    }
    _retryTakeOff[peer]?.cancel();
    _retryTakeOff[peer] = Timer(jobs.staleAfter, () {
      _retryTakeOff.remove(peer);
      unawaited(
        _takeOffOutsideRun(peer).catchError((Object e, StackTrace st) {
          FhirantLogging().logWarning('take-off at $peer not made', e, st);
        }),
      );
    });
  }

  // A take-off outside a run waiting for the lease, by main server.
  final Map<String, Timer> _retryTakeOff = {};

  /// Cancels any take-off waiting for the lease ([personLeftPhone]); call
  /// before the store is closed. What it would have taken off is taken off
  /// at the end of the next sync of this store.
  void cancelWaitingTakeOffs() {
    for (final t in _retryTakeOff.values) {
      t.cancel();
    }
    _retryTakeOff.clear();
  }

  /// Whether [type]/[id], as this phone holds it, is the own staff record
  /// of one of [people]: the main server's rule ([wholeHistoryIsOwnBy]) on
  /// the versions this phone holds.
  Future<bool> _isOwnStaffOf(String type, String id, Set<String> people) async {
    for (final person in people) {
      if (await wholeHistoryIsOwnBy(
            person,
            type,
            id,
            db,
            byTime: false,
            toRead: true,
          ) ??
          false) {
        return true;
      }
    }
    return false;
  }

  /// Live updates for [person], the person signed in on this phone now,
  /// from [mainServer] (https; [certificate] its SHA-256 fingerprint when
  /// no authority signed it): each record they may read there, written,
  /// changed or deleted, taken into this phone's store as it happens
  /// (SYNC-PLAN F2; live_client.dart).
  ///
  /// Listening starts it: it makes the person's Subscription there the
  /// first time (one per person per phone, kept here), binds a socket,
  /// syncs once ([startAsPeople] for [person]; [LiveSynced]), then takes
  /// each update as a sync takes a record down: a record changed here
  /// since it last went up stays, and goes up at the next sync. It never
  /// reconnects by itself: it ends with [LiveSyncNeeded] when the line
  /// breaks, a number is skipped or the main server refuses, and with
  /// [LiveClosed] when [forget] signs the person out or live updates are
  /// started for them again. Cancelling it closes the socket and stops
  /// the sync it started; the cancel completes once nothing of it is
  /// writing and the store's sync lease is released.
  ///
  /// Throws [ArgumentError] for an address that is not a main server's.
  Stream<LiveEvent> live({
    required String mainServer,
    String? certificate,
    required PhonePerson person,
  }) {
    final peer = _peerOf(mainServer);
    final key = '$peer\n${person.id}';
    final mark = _forgets;
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    final client = AnswerWithin(_client(certificate), liveHandshakeWithin);
    final socketClient = _socketClient(certificate);
    late final LiveRun run;
    run = LiveRun(
      base: base,
      client: client,
      socketClient: socketClient,
      reason: 'Live updates to a phone for ${person.name}',
      quiet: liveQuiet,
      handshakeWithin: liveHandshakeWithin,
      renewBefore: liveRenewBefore,
      clock: _now,
      token: ({fresh = false}) async {
        final identity = await DeviceIdentity.load(db);
        return _personToken(
          peer,
          certificate,
          identity,
          person,
          client,
          mark,
          fresh: fresh,
        );
      },
      subscriptionHere: () => db.liveHereOf('$peer', person.id),
      keepSubscription: (id) => id == null
          ? db.forgetLiveHere(person.id, peer: '$peer')
          : db.setLiveHere('$peer', person.id, id),
      sync: (shouldStop) async {
        Future<SyncJob?> start() => startAsPeople(
              mainServer: mainServer,
              certificate: certificate,
              people: [person],
              shouldStop: shouldStop,
            );
        final job = await start();
        if (job != null) return job;
        // One running in this process: once it ends, this one runs.
        final running = jobs.current;
        if (running == null || !running.running) return null;
        await running.done;
        return start();
      },
      take: (records) => _takeLive(peer, records),
      // Ended or cancelled, with nothing of it under way.
      onFinished: () {
        if (identical(_lives[key]?.run, run)) _lives.remove(key);
        client.close();
        socketClient.close(force: true);
      },
    );
    final before = _lives.remove(key);
    if (before != null) unawaited(before.run.close());
    _lives[key] = (run: run, peer: peer, certificate: certificate);
    return run.stream;
  }

  /// What another part of the app needs to reach [mainServer] as [person],
  /// the person signed in on this phone now: its address, an HTTP client
  /// and a socket client pinned to [certificate] as this phone's syncs
  /// are, and [MainServerAccess.token], their access token there.
  ///
  /// The token is the one this phone's syncs and live updates use
  /// ([_personToken]: auth/person_grant.dart on the main server, RFC 7523
  /// section 2.1), kept in memory while it has [keepUntilLeft] to run and
  /// fetched again after; no password and no new secret. Once [forget]
  /// signs [person] out, the token is refused with
  /// [PersonSignInReason.signedOut]: a person reaches the main server only
  /// while signed in (Grey 2026-12-18). Made for Tremulator's messaging
  /// (tremulator docs/F01-PLAN.md, Grey 2026-12-25: "yes"). Close it when
  /// done.
  ///
  /// It notes sign-outs from when it is made, so pass the person signed in
  /// now, as [startAsPeople]'s callers do: one signed out before the call
  /// is not caught by it. Throws [ArgumentError] for an address that is
  /// not a main server's.
  MainServerAccess access({
    required String mainServer,
    String? certificate,
    required PhonePerson person,
  }) {
    final peer = _peerOf(mainServer);
    final mark = _forgets;
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    final client = _client(certificate);
    final socketClient = _socketClient(certificate);
    return MainServerAccess._(
      base: base,
      client: client,
      socketClient: socketClient,
      token: ({fresh = false}) async => _personToken(
        peer,
        certificate,
        await DeviceIdentity.load(db),
        person,
        client,
        mark,
        fresh: fresh,
      ),
    );
  }

  /// This phone, signed in as itself at [mainServer], listening for any
  /// change to who may sign in on it there: an administrator approving or
  /// refusing a person on it, or activating or deactivating the account of
  /// one it asked for (live_updates.dart,
  /// [LiveUpdates.phonePeopleTopicUrl]; Grey 2026-12-24). Nothing else
  /// travels: on [NudgeConnected] and on each [NudgeChanged] the phone
  /// signs in again each person waiting, and that answer says what was
  /// decided. Listen while anyone on the phone waits; cancel when no one
  /// does, or at lock.
  ///
  /// It never reconnects by itself: it ends with [NudgeEnded] when the
  /// line breaks, heartbeats stop or the main server refuses (the phone
  /// not registered there, or removed: [LiveSyncReason.refused] or
  /// [LiveSyncReason.accessEnded]). Throws [ArgumentError] for an address
  /// that is not a main server's.
  Stream<NudgeEvent> watchApprovals({
    required String mainServer,
    String? certificate,
  }) =>
      _watch(
        mainServer: mainServer,
        certificate: certificate,
        topic: LiveUpdates.phonePeopleTopicUrl,
        reason: 'Approvals for a phone',
      );

  /// This server, signed in as itself at [mainServer] (the ground server
  /// at the cloud server), listening for any change to the records there
  /// it did not make itself ([LiveUpdates.topicUrl], content `empty`). On
  /// [NudgeConnected] and each [NudgeChanged] it syncs
  /// (records_upload.dart), which brings every version. Ends with
  /// [NudgeEnded], [LiveSyncReason.refused], when its registration there
  /// does not keep its records ([keepsRecords]): the Subscription is
  /// refused.
  Stream<NudgeEvent> watchRecords({
    required String mainServer,
    String? certificate,
  }) =>
      _watch(
        mainServer: mainServer,
        certificate: certificate,
        topic: LiveUpdates.topicUrl,
        reason: 'Changes for a server that keeps these records',
      );

  Stream<NudgeEvent> _watch({
    required String mainServer,
    required String? certificate,
    required String topic,
    required String reason,
  }) {
    final peer = _peerOf(mainServer);
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    final client = AnswerWithin(_client(certificate), liveHandshakeWithin);
    final socketClient = _socketClient(certificate);
    String? held;
    return NudgeRun(
      base: base,
      client: client,
      socketClient: socketClient,
      topic: topic,
      reason: reason,
      quiet: liveQuiet,
      handshakeWithin: liveHandshakeWithin,
      renewBefore: liveRenewBefore,
      clock: _now,
      token: ({fresh = false}) async {
        if (!fresh && held != null) return held!;
        final identity = await DeviceIdentity.load(db);
        // A server that does not keep the records there is refused its
        // Subscription (request_authorization.dart, storeRefusal).
        final grant = await deviceGrant(client, base, identity, scopes: scopes);
        return held = grant.token;
      },
      onFinished: () {
        client.close();
        socketClient.close(force: true);
      },
    ).stream;
  }

  /// [person]'s access token at [peer]: the sign-in kept, while it has
  /// [keepUntilLeft] to run and [fresh] is false, or a new one, kept.
  Future<String> _personToken(
    Uri peer,
    String? certificate,
    DeviceIdentity identity,
    PhonePerson person,
    http.Client client,
    int mark, {
    bool fresh = false,
  }) async {
    if (_forgottenSince(mark, person.id)) {
      throw PersonSignInFailure(
        '${person.name} signed out of this phone',
        reason: PersonSignInReason.signedOut,
      );
    }
    final key = _keptKey(peer, certificate, identity.clientId, person.id);
    final held = _kept[key];
    if (!fresh &&
        held != null &&
        held.until.difference(_now()) > keepUntilLeft) {
      return held.token;
    }
    final base = Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
    final at = _now();
    try {
      final grant = await personGrantAt(client, base, identity, person);
      // A sign-out that came while the grant was on its way: the token is
      // neither kept nor handed on (fhirant session review of #212: a
      // caller of [access] would otherwise get a token for someone just
      // signed out).
      if (_forgottenSince(mark, person.id)) {
        throw PersonSignInFailure(
          '${person.name} signed out of this phone',
          reason: PersonSignInReason.signedOut,
        );
      }
      _kept[key] = (
        token: grant.token,
        scopes: grant.scopes,
        until: at.add(grant.lifetime),
      );
      return grant.token;
    } on PersonSignInFailure {
      _kept.remove(key);
      rethrow;
    }
  }

  static final Random _random = Random.secure();

  /// Takes [records], live updates from [peer], into this store under the
  /// store's sync lease, as a sync's down step takes them
  /// ([Synchronizer.takeLive]). A sync running in this process is waited
  /// for; null when another holds the lease.
  Future<SyncReport?> _takeLive(Uri peer, List<DownRecord> records) async {
    final running = jobs.current;
    if (running != null && running.running) await running.done;
    final holder = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    if (!await db.claimSyncLease(
      holder,
      '$peer',
      staleAfter: jobs.staleAfter,
    )) {
      return null;
    }
    try {
      final identity = await DeviceIdentity.load(db);
      final local = _localAs(identity);
      final report = SyncReport();
      await Synchronizer(
        db: db,
        peer: '$peer',
        local: local,
        // Taking a record asks nothing of the level above.
        remote: local,
        report: report,
        floor: floor,
        alsoSkipped: deviceSkippedTypes,
        // A phone's: a live update sends nothing up.
        upAs: (_) async => (
          client: null,
          why: 'a live update sends nothing up',
          who: 'nobody',
        ),
      ).takeLive(records);
      return report;
    } finally {
      await db.releaseSyncLease(holder);
    }
  }

  /// Ends the live updates of [personId], or of everyone when null, and
  /// deletes each one's Subscription at its main server while the sign-in
  /// kept lets it.
  void _endLive(String? personId) {
    final ending = [
      for (final MapEntry(:key, :value) in _lives.entries)
        if (personId == null || key.endsWith('\n$personId')) (key, value),
    ];
    for (final (key, live) in ending) {
      _lives.remove(key);
      final person = key.substring(key.indexOf('\n') + 1);
      final kept = [
        for (final MapEntry(key: k, value: v) in _kept.entries)
          if (k.startsWith('${live.peer}\n${live.certificate ?? ''}\n') &&
              k.endsWith('\n$person') &&
              v.until.isAfter(_now()))
            v.token,
      ];
      unawaited(
        live.run.close().then((_) async {
          final id = live.run.subscriptionId;
          if (id == null || kept.isEmpty) return;
          await _deleteLive(
            live.peer,
            live.certificate,
            person,
            id,
            kept.first,
          );
        }),
      );
    }
  }

  /// Deletes the Subscription [id] this phone made at [peer] for
  /// [person], as them; forgets it here once the main server has no such
  /// Subscription. Never throws: one left is bound again at their next
  /// sign-in.
  Future<void> _deleteLive(
    Uri peer,
    String? certificate,
    String person,
    String id,
    String token,
  ) async {
    final client = _client(certificate);
    try {
      final base =
          Uri.parse(peer.toString().endsWith('/') ? '$peer' : '$peer/');
      final reply = await client.delete(
        base.resolve('Subscription/$id'),
        headers: {'Authorization': 'Bearer $token'},
      );
      if (reply.statusCode == 200 ||
          reply.statusCode == 204 ||
          reply.statusCode == 404 ||
          reply.statusCode == 410) {
        if (await db.liveHereOf('$peer', person) == id) {
          await db.forgetLiveHere(person, peer: '$peer');
        }
      }
    } on Object catch (e, st) {
      FhirantLogging().logWarning('Live Subscription not deleted', e, st);
    } finally {
      client.close();
    }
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

  /// When a sync with [mainServer] last completed, or null when none has:
  /// a run that left nothing failed and nothing put off for next time
  /// (its cursor moved, [FhirAntDb.setSyncCursor]), a run with nothing to
  /// send or fetch included. Changes the main server refused
  /// ([refusedChanges]) and changes held for a person not signed in
  /// ([waitingToSend]) do not stop a run completing: a screen says synced
  /// only when both are empty too. Whole seconds, UTC. Read here alone, so
  /// it answers offline. Fails with [ArgumentError] for an address that is
  /// not a main server's.
  Future<DateTime?> lastCompleted({required String mainServer}) =>
      db.syncLastRun('${_peerOf(mainServer)}');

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
      // record by record, so it stops here and says what to change.
      if (!keepsRecords(grant.scopes)) throw _notKeepingRecords(peer);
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

/// Why [peer] refuses this server's records: its registration there is for
/// the access log alone.
DeviceSignInFailure _notKeepingRecords(Uri peer) => DeviceSignInFailure(
      '$peer lets this device send its access log but not keep its '
      "records: its administrator ticks \"Keeps this server's records\" "
      "on this device's registration there (Apps tab).",
    );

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

/// A way for another part of the app to reach the main server as the
/// person signed in on this phone ([MainServerSync.access]).
class MainServerAccess {
  MainServerAccess._({
    required this.base,
    required this.client,
    required this.socketClient,
    required Future<String> Function({bool fresh}) token,
  }) : _token = token;

  /// The main server's address, ending in `/`.
  final Uri base;

  /// An HTTP client pinned to the main server's certificate.
  final http.Client client;

  /// A client for the main server's websocket, pinned the same way.
  final HttpClient socketClient;

  final Future<String> Function({bool fresh}) _token;

  /// The person's access token at the main server, for an
  /// `Authorization: Bearer` header. Kept while it has
  /// [MainServerSync.keepUntilLeft] to run; [fresh] fetches a new one (after
  /// a 401). Throws [PersonSignInFailure]: refused there (waiting, refused,
  /// deactivated, the phone unknown), or the person signed out of the phone.
  Future<String> token({bool fresh = false}) => _token(fresh: fresh);

  /// Closes both clients.
  void close() {
    client.close();
    socketClient.close(force: true);
  }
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
      reason: PersonSignInReason.fromWire(body?['fhirant_reason']) ??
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
