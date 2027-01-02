import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/account_rules.dart' as rules;
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/utils/breached_passwords.dart';
import 'package:shelf/shelf.dart';

/// The account work an administrator does on the phone itself, through the
/// server's own routes, in this process, with no network (Grey 2026-11-21:
/// "anything requiring the command line is wrong for this app").
///
/// Every call goes through the same pipeline a client's request does: the
/// credential rate limit and lockout at sign-in, the token check, the
/// administrator check, the last-administrator rules, the password policy
/// and breach check, and the audit trail. Nothing here decides anything a
/// route already decides; each method is one request. The pipeline is
/// While this process's server is running ([running]), each request goes
/// through that server's own pipeline, so a write here reaches the
/// websockets and rest-hooks bound to it and counts against its limits like
/// a client's. Otherwise the console uses a pipeline of its own, built
/// without listening on a port, over the same store and signing secret: a
/// second pipeline holds its own subscriptions, so a write through it while
/// the server ran pinged none of the server's websockets (measured
/// 2026-11-29, console_write_reaches_subscribers_test.dart).
///
/// The requests carry the loopback address, which is what the audit trail
/// records as where they came from.
class DeviceConsole {
  /// [exportDir] is the app's export directory: the storage floor measures
  /// the disk there, and on a path that does not exist it cannot measure
  /// and lets every write through. [syncJobs] is the app's one record of
  /// the running sync, shared by every console it opens, so a sync started
  /// here outlives this console's session. [running] answers the server
  /// this process runs, or null; it is asked at every request, so a server
  /// started or stopped during a session is followed. The app passes the same
  /// [syncJobs] and [passwordWatch] to that server.
  DeviceConsole(
    FhirAntDb db, {
    required String jwtSecret,
    String? exportDir,
    SyncJobs? syncJobs,
    BreachedPasswordLookup? breachedPasswords = hibpBreachLookup,
    FhirAntServer? Function()? running,
    PasswordWatch? passwordWatch,
  })  : _running = running,
        _server = FhirAntServer(
          db,
          jwtSecret: jwtSecret,
          exportDir: exportDir,
          syncJobs: syncJobs,
          breachedPasswords: breachedPasswords,
          passwordWatch: passwordWatch,
        ) {
    _handler = _server.createHandler(_server.createRouter());
  }

  final FhirAntServer _server;
  final FhirAntServer? Function()? _running;
  late final Handler _handler;

  /// The server a request goes to now, and its pipeline.
  (FhirAntServer, Handler) get _target {
    final live = _running?.call();
    final handler = live?.handler;
    return live != null && handler != null
        ? (live, handler)
        : (_server, _handler);
  }

  /// The roles an account can have.
  static const Set<String> roles = rules.validRoles;

  /// The address an on-device request is recorded under.
  static const deviceAddress = '127.0.0.1';

  /// One request through the pipeline.
  Future<ConsoleReply> send(
    String method,
    String path, {
    String? token,
    Map<String, dynamic>? body,
  }) async {
    final response = await _target.$2(
      Request(
        method,
        Uri.parse('http://localhost$path'),
        // The connection is this device's own: the server's first step
        // takes the address from it, as from a socket, and the audit trail
        // records it.
        context: const {'shelf.io.connection_info': _OnDevice()},
        headers: {
          if (token != null) 'authorization': 'Bearer $token',
          if (body != null) 'content-type': 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
    final text = await response.readAsString();
    Object? json;
    try {
      json = text.isEmpty ? null : jsonDecode(text);
    } on FormatException {
      json = null;
    }
    return ConsoleReply(
      response.statusCode,
      json is Map<String, dynamic> ? json : const {},
      text,
      headers: response.headers,
    );
  }

  /// Signs in with a username and password (`POST /auth/login`).
  Future<ConsoleResult<DeviceSession>> signIn(
    String username,
    String password,
  ) async {
    final r = await send(
      'POST',
      '/auth/login',
      body: {'username': username, 'password': password},
    );
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      DeviceSession(
        username: r.json['username'] as String? ?? username,
        role: r.json['role'] as String? ?? '',
        token: r.json['token'] as String,
        refreshToken: r.json['refresh_token'] as String?,
      ),
    );
  }

  /// Ends [session] (`POST /auth/logout`): both its tokens are revoked.
  Future<void> signOut(DeviceSession session) async {
    await send(
      'POST',
      '/auth/logout',
      token: session.token,
      body: {
        if (session.refreshToken != null) 'refresh_token': session.refreshToken,
      },
    );
  }

  /// Every account (`GET /admin/users`).
  Future<ConsoleResult<List<Account>>> accounts(DeviceSession session) async {
    final r = await send('GET', '/admin/users', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    final users = (r.json['users'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(Account.fromJson)
        .toList();
    return ConsoleResult.ok(users);
  }

  /// The people phones ask to sync as, those waiting first
  /// (`GET /admin/phone-people`; auth/person_grant.dart).
  Future<ConsoleResult<List<PhonePersonAsk>>> phonePeople(
    DeviceSession session,
  ) async {
    final r = await send('GET', '/admin/phone-people', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (r.json['people'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PhonePersonAsk.fromJson)
          .toList(),
    );
  }

  /// Lets the phone [clientId] sync as [personId]; the first approval
  /// makes the person's account, with [role]
  /// (`POST /admin/phone-people/approve`). [AdminStep.waits] when it lets
  /// a phone sync as an administrator while two or more count: another
  /// administrator approves it ([adminChanges]).
  Future<ConsoleResult<AdminStep>> approvePhonePerson(
    DeviceSession session,
    String personId,
    String clientId, {
    required String role,
    bool canAddPeople = false,
  }) =>
      _step(
        send(
          'POST',
          '/admin/phone-people/approve',
          token: session.token,
          body: {
            'person_id': personId,
            'client_id': clientId,
            'role': role,
            'can_add_people': canAddPeople,
          },
        ),
      );

  /// Refuses the phone [clientId]'s ask to sync as [personId]
  /// (`POST /admin/phone-people/refuse`).
  Future<ConsoleResult<void>> refusePhonePerson(
    DeviceSession session,
    String personId,
    String clientId,
  ) =>
      _done(
        send(
          'POST',
          '/admin/phone-people/refuse',
          token: session.token,
          body: {'person_id': personId, 'client_id': clientId},
        ),
      );

  /// The values that lost to a later save in a sync, for review: those not
  /// yet reviewed and how many (`GET /admin/sync-clashes`).
  Future<ConsoleResult<List<SyncClashRow>>> syncClashes(
    DeviceSession session,
  ) async {
    final r = await send('GET', '/admin/sync-clashes', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (r.json['clashes'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(SyncClashRow.fromJson)
          .toList(),
    );
  }

  /// Marks the clash [id] reviewed
  /// (`POST /admin/sync-clashes/<clashId>/reviewed`).
  Future<ConsoleResult<void>> markSyncClashReviewed(
    DeviceSession session,
    int id,
  ) =>
      _done(
        send(
          'POST',
          '/admin/sync-clashes/$id/reviewed',
          token: session.token,
          body: const <String, dynamic>{},
        ),
      );

  /// Creates an account that waits for its owner (`POST /auth/register`).
  /// [patient] is a Patient id or `Patient/<id>`, for a patient's own
  /// account; [scopes] null takes the role's defaults.
  Future<ConsoleResult<void>> create(
    DeviceSession session, {
    required String username,
    required String role,
    String? patient,
    List<String>? scopes,
  }) =>
      _done(
        send(
          'POST',
          '/auth/register',
          token: session.token,
          body: {
            'username': username,
            'role': role,
            if (patient != null && patient.isNotEmpty) 'patient': patient,
            if (scopes != null) 'scopes': scopes,
          },
        ),
      );

  /// Approves the password the owner sent, with the code they were shown.
  /// [AdminStep.waits] for an administrator's, while two or more
  /// administrators count.
  Future<ConsoleResult<AdminStep>> approve(
    DeviceSession session,
    int userId,
    String code,
  ) =>
      _step(
        send(
          'POST',
          '/admin/users/$userId/approve',
          token: session.token,
          body: {'code': code},
        ),
      );

  /// Resets an account's password: it waits for its owner again.
  /// [AdminStep.waits] for an administrator's, while two or more
  /// administrators count.
  Future<ConsoleResult<AdminStep>> reset(DeviceSession session, int userId) =>
      _step(
        send('POST', '/admin/users/$userId/password', token: session.token),
      );

  /// Switches an account on or off. [AdminStep.waits] for an
  /// administrator's, while two or more administrators count.
  Future<ConsoleResult<AdminStep>> setActive(
    DeviceSession session,
    int userId, {
    required bool active,
  }) =>
      _step(
        send(
          'POST',
          '/admin/users/$userId/${active ? 'activate' : 'deactivate'}',
          token: session.token,
        ),
      );

  /// Changes an account's role. [AdminStep.waits] when it makes an
  /// account an administrator or an administrator not one, while two or
  /// more administrators count.
  Future<ConsoleResult<AdminStep>> setRole(
    DeviceSession session,
    int userId,
    String role,
  ) =>
      _step(
        send(
          'PUT',
          '/admin/users/$userId/role',
          token: session.token,
          body: {'role': role},
        ),
      );

  /// Whether an account may add people: write other people's staff
  /// records (`PUT /admin/users/<id>/can-add-people`).
  Future<ConsoleResult<void>> setCanAddPeople(
    DeviceSession session,
    int userId, {
    required bool canAddPeople,
  }) =>
      _done(
        send(
          'PUT',
          '/admin/users/$userId/can-add-people',
          token: session.token,
          body: {'can_add_people': canAddPeople},
        ),
      );

  /// Changes an account's permissions; null returns it to its role's.
  Future<ConsoleResult<AdminStep>> setScopes(
    DeviceSession session,
    int userId,
    List<String>? scopes,
  ) =>
      _step(
        send(
          'PUT',
          '/admin/users/$userId/scopes',
          token: session.token,
          body: {'scopes': scopes},
        ),
      );

  /// Unlocks an account locked by failed sign-ins.
  Future<ConsoleResult<void>> unlock(DeviceSession session, int userId) =>
      _done(send('POST', '/admin/unlock/$userId', token: session.token));

  /// The owner of a waiting account sends their own password
  /// (`POST /auth/claim`); the result is the code to show the
  /// administrator. The answer is the same for an account that does not
  /// wait (the route's rule), so a code is not proof the account exists.
  Future<ConsoleResult<String>> claim(
    String username,
    String newPassword,
  ) async {
    final r = await send(
      'POST',
      '/auth/claim',
      body: {'username': username, 'new_password': newPassword},
    );
    if (r.status != 202) return ConsoleResult.failed(r);
    return ConsoleResult.ok(r.json['code'] as String);
  }

  /// The signed-in person changes their own password; the session the
  /// change hands back replaces [session].
  Future<ConsoleResult<DeviceSession>> changeOwnPassword(
    DeviceSession session,
    String current,
    String next,
  ) async {
    final r = await send(
      'POST',
      '/auth/password',
      token: session.token,
      body: {'current_password': current, 'new_password': next},
    );
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      DeviceSession(
        username: session.username,
        role: session.role,
        token: r.json['token'] as String,
        refreshToken: r.json['refresh_token'] as String?,
      ),
    );
  }

  /// Every registered app (`GET /admin/clients`).
  Future<ConsoleResult<List<RegisteredApp>>> apps(DeviceSession session) async {
    final r = await send('GET', '/admin/clients', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (r.json['apps'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(RegisteredApp.fromJson)
          .toList(),
    );
  }

  /// Registers the app [clientId], or changes it: its [name] and every
  /// address it may be sent back to (`PUT /admin/clients/<clientId>`).
  /// A device that signs in as itself (another phone sending its access
  /// log here) gives its public key set [jwks] and [systemScopes].
  Future<ConsoleResult<AdminStep>> putApp(
    DeviceSession session,
    String clientId, {
    required String name,
    required List<String> redirectUris,
    Map<String, dynamic>? jwks,
    List<String> systemScopes = const [],
    bool device = false,
    bool auditForwarder = false,
  }) =>
      _step(
        send(
          'PUT',
          '/admin/clients/${Uri.encodeComponent(clientId)}',
          token: session.token,
          body: {
            'name': name,
            'redirect_uris': redirectUris,
            if (jwks != null) 'jwks': jwks,
            if (jwks != null) 'system_scopes': systemScopes,
            if (device) 'device': true,
            if (auditForwarder) 'audit_forwarder': true,
          },
        ),
      );

  /// A one-time code that lets one phone join this server as a device
  /// named [name] (`POST /admin/device-invitations`): the code, and when it
  /// stops working. The screen puts it in a QR code with this server's
  /// address (`DeviceInvitation.toQr`).
  Future<ConsoleResult<({String code, DateTime expires})>> inviteDevice(
    DeviceSession session,
    String name,
  ) async {
    final r = await send(
      'POST',
      '/admin/device-invitations',
      token: session.token,
      body: {'name': name},
    );
    if (r.status != 201) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (
        code: r.json['code'] as String,
        expires: DateTime.parse(r.json['expires'] as String),
      ),
    );
  }

  // ── Access log sent to a receiving server ───────────────────────────────

  /// Where this phone's access log goes and how far it has got
  /// (`GET /admin/audit-forwarding`).
  Future<ConsoleResult<AuditForwardingState>> auditForwarding(
    DeviceSession session,
  ) async {
    final r =
        await send('GET', '/admin/audit-forwarding', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(AuditForwardingState.fromJson(r.json));
  }

  /// Sends the access log to [receiver] from now on; null stops sending
  /// (`PUT /admin/audit-forwarding`). [certificate] is the SHA-256
  /// fingerprint the receiving server shows, for one whose certificate no
  /// authority signed.
  Future<ConsoleResult<AuditForwardingState>> setAuditForwardingReceiver(
    DeviceSession session,
    String? receiver, {
    String? certificate,
  }) async {
    final r = await send(
      'PUT',
      '/admin/audit-forwarding',
      token: session.token,
      body: {
        'receiver': receiver,
        if (certificate != null && certificate.isNotEmpty)
          'receiver_certificate': certificate,
      },
    );
    if (r.status != 200 && r.status != 202) return ConsoleResult.failed(r);
    return ConsoleResult.ok(AuditForwardingState.fromJson(r.json));
  }

  /// Approves the change of the receiving server that waits, as this
  /// administrator saw it in [AuditForwardingState.pendingChange]
  /// (`POST /admin/audit-forwarding/change/approve`): another
  /// administrator than the one who asked.
  Future<ConsoleResult<AuditForwardingState>> approveReceiverChange(
    DeviceSession session,
    PendingReceiverChange change,
  ) async {
    final r = await send(
      'POST',
      '/admin/audit-forwarding/change/approve',
      token: session.token,
      body: {
        'receiver': change.receiver,
        if (change.receiverCertificate != null)
          'receiver_certificate': change.receiverCertificate,
      },
    );
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(AuditForwardingState.fromJson(r.json));
  }

  /// Drops the change of the receiving server that waits
  /// (`DELETE /admin/audit-forwarding/change`).
  Future<ConsoleResult<AuditForwardingState>> cancelReceiverChange(
    DeviceSession session,
  ) async {
    final r = await send(
      'DELETE',
      '/admin/audit-forwarding/change',
      token: session.token,
    );
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(AuditForwardingState.fromJson(r.json));
  }

  /// Sends what waits now (`POST /admin/audit-forwarding/send`); the state
  /// after it.
  Future<ConsoleResult<AuditForwardingState>> sendAuditLog(
    DeviceSession session,
  ) async {
    final r = await send(
      'POST',
      '/admin/audit-forwarding/send',
      token: session.token,
    );
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      AuditForwardingState.fromJson(r.json['status'] as Map<String, dynamic>),
    );
  }

  /// Removes the app [clientId]; its sessions end
  /// (`DELETE /admin/clients/<clientId>`).
  Future<ConsoleResult<void>> removeApp(
    DeviceSession session,
    String clientId,
  ) =>
      _done(
        send(
          'DELETE',
          '/admin/clients/${Uri.encodeComponent(clientId)}',
          token: session.token,
        ),
      );

  // ── Search index ────────────────────────────────────────────────────────

  /// Every stored `SearchParameter` and where the store's indexing by it
  /// stands (`GET /admin/search-parameters`).
  Future<ConsoleResult<SearchIndexReport>> searchParameters(
    DeviceSession session,
  ) async {
    final r =
        await send('GET', '/admin/search-parameters', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(SearchIndexReport.fromJson(r.json));
  }

  // ── Sync ────────────────────────────────────────────────────────────────

  /// The servers a sync completed with, newest first
  /// (`GET /admin/sync-peers`).
  Future<ConsoleResult<List<SyncedPeer>>> syncPeers(
    DeviceSession session,
  ) async {
    final r = await send('GET', '/admin/sync-peers', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (r.json['peers'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(SyncedPeer.fromJson)
          .toList(),
    );
  }

  /// Starts a sync now with the server above this one, the receiving
  /// server stored here (`POST /$sync`): what was saved here goes up, that
  /// server settles any clash, and its current records come down. This
  /// server signs in there as itself, as its automatic upload does.
  Future<ConsoleResult<void>> startSync(DeviceSession session) async {
    final r = await send('POST', r'/$sync', token: session.token);
    if (r.status != 202) return ConsoleResult.failed(r);
    return const ConsoleResult.ok(null);
  }

  /// Where the sync stands (`GET /$sync-status`).
  Future<ConsoleResult<SyncStatus>> syncStatus(DeviceSession session) async {
    final r = await send('GET', r'/$sync-status', token: session.token);
    switch (r.status) {
      case 404:
        return const ConsoleResult.ok(SyncStatus.none());
      case 202:
        return ConsoleResult.ok(
          SyncStatus.running(r.headers['x-progress'] ?? 'Syncing'),
        );
      case 200:
        return ConsoleResult.ok(SyncStatus.fromParameters(r.json));
      case 500:
        return ConsoleResult.ok(SyncStatus.failed(r.message));
    }
    return ConsoleResult.failed(r);
  }

  /// Writes what the calls queued for the audit trail.
  Future<void> close() async {
    await _server.auditQueue.drain();
    await _running?.call()?.auditQueue.drain();
  }

  static Future<ConsoleResult<void>> _done(Future<ConsoleReply> reply) async {
    final r = await reply;
    return r.status >= 200 && r.status < 300
        ? const ConsoleResult.ok(null)
        : ConsoleResult.failed(r);
  }

  /// As [_done], telling a change made from one kept for another
  /// administrator (202).
  static Future<ConsoleResult<AdminStep>> _step(
    Future<ConsoleReply> reply,
  ) async {
    final r = await reply;
    if (r.status == 202) return const ConsoleResult.ok(AdminStep.waits);
    return r.status >= 200 && r.status < 300
        ? const ConsoleResult.ok(AdminStep.done)
        : ConsoleResult.failed(r);
  }

  /// The changes to the administrators that wait for another
  /// administrator's approval (`GET /admin/changes`).
  Future<ConsoleResult<List<PendingAdminChange>>> adminChanges(
    DeviceSession session,
  ) async {
    final r = await send('GET', '/admin/changes', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (r.json['changes'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PendingAdminChange.fromJson)
          .toList(),
    );
  }

  /// Approves the change [id], which another administrator asked for: it
  /// is made now (`POST /admin/changes/<id>/approve`).
  Future<ConsoleResult<void>> approveAdminChange(
    DeviceSession session,
    int id,
  ) =>
      _done(
        send(
          'POST',
          '/admin/changes/$id/approve',
          token: session.token,
          body: const <String, dynamic>{},
        ),
      );

  /// Drops the change [id] (`DELETE /admin/changes/<id>`).
  Future<ConsoleResult<void>> cancelAdminChange(
    DeviceSession session,
    int id,
  ) =>
      _done(send('DELETE', '/admin/changes/$id', token: session.token));

  /// The new ways to sign in to the caller's own account that wait for
  /// their yes (`GET /auth/changes`).
  Future<ConsoleResult<List<PendingAdminChange>>> ownChanges(
    DeviceSession session,
  ) async {
    final r = await send('GET', '/auth/changes', token: session.token);
    if (r.status != 200) return ConsoleResult.failed(r);
    return ConsoleResult.ok(
      (r.json['changes'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PendingAdminChange.fromJson)
          .toList(),
    );
  }

  /// Says yes to one of them (`POST /auth/changes/<id>/approve`), or no
  /// (`DELETE /auth/changes/<id>`).
  Future<ConsoleResult<void>> decideOwnChange(
    DeviceSession session,
    int id, {
    required bool approve,
  }) =>
      _done(
        approve
            ? send(
                'POST',
                '/auth/changes/$id/approve',
                token: session.token,
                body: const <String, dynamic>{},
              )
            : send('DELETE', '/auth/changes/$id', token: session.token),
      );
}

/// Whether an action was made, or kept for another administrator to
/// approve ([DeviceConsole.adminChanges]).
enum AdminStep { done, waits }

/// A change to the administrators that waits for another administrator's
/// approval (`GET /admin/changes`).
class PendingAdminChange {
  const PendingAdminChange({
    required this.id,
    required this.kind,
    required this.target,
    required this.detail,
    required this.requestedBy,
    this.requestedAt,
    this.endsAt,
    this.mayCancel = true,
  });

  factory PendingAdminChange.fromJson(Map<String, dynamic> j) =>
      PendingAdminChange(
        id: j['id'] as int,
        kind: j['kind'] as String,
        target: j['target'] as String? ?? '',
        detail: j['detail'] is Map<String, dynamic>
            ? j['detail'] as Map<String, dynamic>
            : const {},
        requestedBy: j['requested_by'] as String? ?? '',
        requestedAt: DateTime.tryParse(j['requested_at'] as String? ?? ''),
        endsAt: DateTime.tryParse(j['ends_at'] as String? ?? ''),
        mayCancel: j['may_cancel'] as bool? ?? true,
      );

  final int id;

  /// The server's `AdminChangeKind`, by name.
  final String kind;

  /// The account's username, or the phone's person.
  final String target;

  /// What it does: `role`; `active`; for a phone, `role` of a new account.
  final Map<String, dynamic> detail;

  /// The username of the administrator who asked, when, and when the ask
  /// ends unapproved.
  final String requestedBy;
  final DateTime? requestedAt;
  final DateTime? endsAt;

  /// Whether the one it is shown to may cancel it: not when it is about
  /// them and another asked.
  final bool mayCancel;

  /// Whether it gives somebody a new way to sign in to an account.
  bool get isWayIn => kind == 'phone' || kind == 'claim';

  String get _admin =>
      detail['administrator'] == false ? '' : ', an administrator';

  String get _phoneName => switch (detail['registration']) {
        {'name': final String name} => 'the phone "$name"',
        _ => 'a phone',
      };

  /// What it does, in a line.
  String get describe => switch (kind) {
        'role' => detail['role'] == 'admin'
            ? 'Make $target an administrator${_phones(detail['phones'])}'
            : 'Make $target ${_roleWord(detail['role'])}, not an '
                'administrator',
        'active' => detail['active'] == true
            ? detail['restored'] == true
                ? 'Switch on $target, an administrator a restore brought'
                : 'Switch on $target, an administrator'
            : 'Switch off $target, an administrator',
        'reset' => 'Reset the password of $target, an administrator',
        'claim' => 'Approve the new password $target sent$_admin',
        'phone' => 'Let $_phoneName sync as $target$_admin',
        'scopes' => detail['scopes'] is List
            ? 'Limit $target, an administrator, to the permissions '
                '${(detail['scopes'] as List).join(' ')}'
            : 'Give $target, an administrator, the usual permissions',
        'relay' => "Let the server $target send other people's records here",
        'refusePhone' => 'Refuse the only phone $target, an administrator, '
            'signs in by',
        'removePhone' => 'Remove the only phone $target, an administrator, '
            'signs in by',
        'changeClient' => 'Change the only phone $target, an administrator, '
            'signs in by: a new key, or no longer a phone',
        _ => '$kind: $target',
      };

  /// ", who signs in by the phones …", or nothing for none.
  static String _phones(Object? phones) {
    if (phones is! List || phones.isEmpty) return '';
    return ', who signs in by the phones ${[
      for (final p in phones.whereType<Map<String, dynamic>>())
        '${p['name']} (${p['client_id']})',
    ].join(', ')}';
  }

  static String _roleWord(Object? role) => switch (role) {
        'clinician' => 'a clinician',
        'registration' => 'registration',
        'readonly' => 'read only',
        _ => '$role',
      };
}

/// The connection of an on-device request: loopback, no port.
class _OnDevice implements HttpConnectionInfo {
  const _OnDevice();
  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;
  @override
  int get remotePort => 0;
  @override
  int get localPort => 0;
}

/// A route's answer.
class ConsoleReply {
  const ConsoleReply(
    this.status,
    this.json,
    this.text, {
    this.headers = const {},
    this.fromPeer = false,
  });
  final int status;
  final Map<String, dynamic> json;
  final String text;
  final Map<String, String> headers;

  /// The answer came from a peer server, not this one (0: no answer).
  final bool fromPeer;

  /// The route's own explanation, for the screen.
  String get message {
    final who = fromPeer ? 'The other server' : 'The server';
    String said(String m) => fromPeer ? '$who: $m' : m;
    final error = json['error'];
    if (error is String && error.isNotEmpty) {
      final description = json['error_description'];
      return said(
        description is String && description.isNotEmpty ? description : error,
      );
    }
    // A FHIR route answers with an OperationOutcome.
    final issues = json['issue'];
    if (issues is List && issues.isNotEmpty) {
      final first = issues.first;
      final text = first is Map ? first['diagnostics'] : null;
      if (text is String && text.isNotEmpty) return said(text);
    }
    return '$who answered $status';
  }
}

/// A call's value, or the reply that refused it.
class ConsoleResult<T> {
  const ConsoleResult.ok(T this.value) : refusal = null;
  const ConsoleResult.failed(ConsoleReply this.refusal) : value = null;
  final T? value;
  final ConsoleReply? refusal;
  bool get ok => refusal == null;
}

/// A sign-in on the phone.
class DeviceSession {
  const DeviceSession({
    required this.username,
    required this.role,
    required this.token,
    this.refreshToken,
  });
  final String username;
  final String role;
  final String token;
  final String? refreshToken;
  bool get isAdmin => role == 'admin';
}

/// One row of `GET /admin/users`.
class Account {
  const Account({
    required this.id,
    required this.username,
    required this.role,
    required this.active,
    required this.locked,
    required this.scopes,
    this.patient,
    this.awaitingOwnerUntil,
    this.passwordSent = false,
    this.lastLogin,
    this.canAddPeople = false,
  });

  factory Account.fromJson(Map<String, dynamic> j) => Account(
        id: j['id'] as int,
        username: j['username'] as String,
        role: j['role'] as String,
        active: j['active'] as bool? ?? false,
        locked: j['locked'] as bool? ?? false,
        scopes: (j['scopes'] as List? ?? const []).cast<String>(),
        patient: j['patient'] as String?,
        awaitingOwnerUntil: DateTime.tryParse(
          j['awaiting_owner_until'] as String? ?? '',
        ),
        passwordSent: j['password_sent'] as bool? ?? false,
        lastLogin: DateTime.tryParse(j['last_login'] as String? ?? ''),
        canAddPeople: j['can_add_people'] as bool? ?? false,
      );

  final int id;
  final String username;
  final String role;
  final bool active;
  final bool locked;
  final List<String> scopes;
  final String? patient;
  final DateTime? awaitingOwnerUntil;
  final bool passwordSent;
  final DateTime? lastLogin;

  /// May write other people's staff records (`User.canAddPeople`).
  final bool canAddPeople;

  /// Waiting for its owner, and the wait has not run out.
  bool get awaitingOwner =>
      awaitingOwnerUntil != null && awaitingOwnerUntil!.isAfter(DateTime.now());
}

/// One row of `GET /admin/clients`: an app allowed to sign people in, or
/// a device that signs in as itself.
/// One value that lost to a later save in a sync
/// (`GET /admin/sync-clashes`): the record, the field, each side's value,
/// who saved it and when (null: not recorded), where it was settled
/// (`here` or the server above's address) and what sent it up.
class SyncClashRow {
  const SyncClashRow({
    required this.id,
    required this.key,
    required this.field,
    required this.keptValue,
    required this.lostValue,
    required this.settledAt,
    this.keptBy,
    this.lostBy,
    this.keptAt,
    this.lostAt,
    this.sentBy,
  });

  factory SyncClashRow.fromJson(Map<String, dynamic> json) => SyncClashRow(
        id: json['id'] as int? ?? 0,
        key: json['key'] as String? ?? '',
        field: json['field'] as String? ?? '',
        keptValue: json['keptValue'],
        lostValue: json['lostValue'],
        settledAt: json['settledAt'] as String? ?? 'here',
        keptBy: json['keptBy'] as String?,
        lostBy: json['lostBy'] as String?,
        keptAt: DateTime.tryParse(json['keptAt'] as String? ?? ''),
        lostAt: DateTime.tryParse(json['lostAt'] as String? ?? ''),
        sentBy: json['sentBy'] as String?,
      );

  final int id;

  /// The record, `Type/id`.
  final String key;

  /// The field, or `(deleted)` for a delete against an edit.
  final String field;

  /// The value kept, as JSON; null when that side had none.
  final Object? keptValue;

  /// The value that lost, as JSON; null when that side had none.
  final Object? lostValue;

  /// `here`, or the address of the server above that settled it.
  final String settledAt;

  final String? keptBy;
  final String? lostBy;
  final DateTime? keptAt;
  final DateTime? lostAt;

  /// The phone or server that sent it up, when known.
  final String? sentBy;
}

/// One phone's ask to sync as one person on it (`GET /admin/phone-people`).
class PhonePersonAsk {
  const PhonePersonAsk({
    required this.personId,
    required this.name,
    required this.clientId,
    required this.phone,
    required this.status,
    this.username,
  });

  factory PhonePersonAsk.fromJson(Map<String, dynamic> json) => PhonePersonAsk(
        personId: json['person_id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        clientId: json['client_id'] as String? ?? '',
        phone: json['phone'] as String? ?? json['client_id'] as String? ?? '',
        status: json['status'] as String? ?? '',
        username: json['username'] as String?,
      );

  /// The person's one id on every phone.
  final String personId;

  /// Their name, as the phone gave it.
  final String name;

  /// The phone's client_id.
  final String clientId;

  /// The phone's name, as registered here.
  final String phone;

  /// `waiting`, `approved` or `refused`.
  final String status;

  /// Their account's username here, once there is one.
  final String? username;
}

class RegisteredApp {
  const RegisteredApp({
    required this.clientId,
    required this.name,
    required this.registered,
    required this.redirectUris,
    this.jwks,
    this.systemScopes = const [],
    this.device = false,
    this.auditForwarder = false,
  });

  factory RegisteredApp.fromJson(Map<String, dynamic> j) => RegisteredApp(
        clientId: j['client_id'] as String,
        name: j['name'] as String? ?? '',
        registered: DateTime.parse(j['registered'] as String),
        redirectUris: (j['redirect_uris'] as List? ?? const []).cast<String>(),
        jwks: j['jwks'] as Map<String, dynamic>?,
        systemScopes: (j['system_scopes'] as List? ?? const []).cast<String>(),
        device: j['device'] == true,
        auditForwarder: j['audit_forwarder'] == true,
      );

  final String clientId;
  final String name;
  final DateTime registered;
  final List<String> redirectUris;

  /// The public key set it signs in as itself with, or null.
  final Map<String, dynamic>? jwks;

  /// The `system/` scopes it may be granted then.
  final List<String> systemScopes;

  /// Whether it is a phone registered at this server, which never has the
  /// server's own authority.
  final bool device;

  /// Whether it may pass on other devices' access logs: the server on the
  /// ground, registered at the cloud server.
  final bool auditForwarder;
}

/// `GET /admin/audit-forwarding`: this phone's identity as an app of a
/// receiving server, where its access log goes, and how far it has got.
/// A change of the receiving server that waits for another
/// administrator's approval (`pending_change` of
/// `GET /admin/audit-forwarding`).
class PendingReceiverChange {
  const PendingReceiverChange({
    required this.receiver,
    required this.requestedBy,
    this.receiverCertificate,
    this.requestedAt,
  });

  factory PendingReceiverChange.fromJson(Map<String, dynamic> j) =>
      PendingReceiverChange(
        receiver: j['receiver'] as String?,
        receiverCertificate: j['receiver_certificate'] as String?,
        requestedBy: j['requested_by'] as String? ?? '',
        requestedAt: DateTime.tryParse(j['requested_at'] as String? ?? ''),
      );

  /// The receiving server asked for; null to send nowhere.
  final String? receiver;
  final String? receiverCertificate;

  /// The username of the administrator who asked, and when.
  final String requestedBy;
  final DateTime? requestedAt;
}

class AuditForwardingState {
  const AuditForwardingState({
    required this.clientId,
    required this.jwks,
    required this.systemScopes,
    this.receiver,
    this.receiverCertificate,
    this.pendingChange,
    this.waiting,
    this.lastAttempt,
    this.lastSuccess,
    this.lastError,
    this.passesOnPhoneLogs = false,
    this.recordsLastAttempt,
    this.recordsLastSuccess,
    this.recordsLastError,
  });

  factory AuditForwardingState.fromJson(Map<String, dynamic> j) =>
      AuditForwardingState(
        clientId: j['client_id'] as String,
        jwks: j['jwks'] as Map<String, dynamic>,
        systemScopes: (j['system_scopes'] as List).cast<String>(),
        receiver: j['receiver'] as String?,
        receiverCertificate: j['receiver_certificate'] as String?,
        pendingChange: j['pending_change'] is Map<String, dynamic>
            ? PendingReceiverChange.fromJson(
                j['pending_change'] as Map<String, dynamic>,
              )
            : null,
        waiting: j['waiting'] as int?,
        lastAttempt: DateTime.tryParse(j['last_attempt'] as String? ?? ''),
        lastSuccess: DateTime.tryParse(j['last_success'] as String? ?? ''),
        lastError: j['last_error'] as String?,
        passesOnPhoneLogs: j['audit_forwarder'] == true,
        recordsLastAttempt:
            DateTime.tryParse(j['records_last_attempt'] as String? ?? ''),
        recordsLastSuccess:
            DateTime.tryParse(j['records_last_success'] as String? ?? ''),
        recordsLastError: j['records_last_error'] as String?,
      );

  /// When this server's records were last uploaded to the receiving server
  /// automatically, when an upload last got through, and why the last one
  /// stopped (null when it got through).
  final DateTime? recordsLastAttempt;
  final DateTime? recordsLastSuccess;
  final String? recordsLastError;

  /// Whether this is the server on the ground, with phones registered at
  /// it, whose sending passes their access logs on to the cloud server.
  final bool passesOnPhoneLogs;

  /// This phone's client_id, a `urn:uuid:`.
  final String clientId;

  /// Its public key set, for the receiving server's administrator to
  /// register.
  final Map<String, dynamic> jwks;

  /// The scopes it asks the receiving server for.
  final List<String> systemScopes;

  /// The receiving server, or null when the log goes nowhere.
  final String? receiver;

  /// The SHA-256 fingerprint pinned for the receiving server's
  /// certificate, or null.
  final String? receiverCertificate;

  /// A change of the receiving server that waits for another
  /// administrator's approval, or null.
  final PendingReceiverChange? pendingChange;

  /// Records not yet sent.
  final int? waiting;

  /// When a send was last tried, and when one last got through.
  final DateTime? lastAttempt;
  final DateTime? lastSuccess;

  /// Why the last send stopped, or null.
  final String? lastError;

  /// What the receiving server's administrator pastes into its Apps screen: one
  /// JSON object with everything the registration needs.
  String get registration => const JsonEncoder.withIndent('  ').convert({
        'client_id': clientId,
        'jwks': jwks,
        'system_scopes': systemScopes,
        if (passesOnPhoneLogs) 'audit_forwarder': true,
      });
}

/// One row of `GET /admin/sync-peers`: a server a sync completed with.
class SyncedPeer {
  const SyncedPeer({required this.peer, this.lastRun});

  factory SyncedPeer.fromJson(Map<String, dynamic> j) => SyncedPeer(
        peer: j['peer'] as String,
        lastRun: DateTime.tryParse(j['last_run'] as String? ?? ''),
      );

  /// Its base URL.
  final String peer;

  /// When the last sync with it completed.
  final DateTime? lastRun;
}

/// `GET /admin/search-parameters`: the stored search parameters, and the
/// codes still in the store's indexing record that no stored one has.
class SearchIndexReport {
  const SearchIndexReport({required this.parameters, required this.removed});

  factory SearchIndexReport.fromJson(Map<String, dynamic> j) =>
      SearchIndexReport(
        parameters: (j['parameters'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(StoredSearchParameter.fromJson)
            .toList(),
        removed: (j['removed'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(
              (m) => (
                code: m['code'] as String,
                indexing: IndexingRecord.fromJson(m),
              ),
            )
            .toList(),
      );

  final List<StoredSearchParameter> parameters;

  /// Codes queued for a parameter no longer stored: their index rows are
  /// being, or were, dropped.
  final List<({String code, IndexingRecord indexing})> removed;

  /// Whether any indexing is waiting or running, so the screen asks again.
  bool get busy => [
        for (final p in parameters)
          if (p.indexing != null) p.indexing!,
        for (final r in removed) r.indexing,
      ].any((i) => i.state == 'waiting' || i.state == 'running');
}

/// One stored `SearchParameter` of [SearchIndexReport].
class StoredSearchParameter {
  const StoredSearchParameter({
    required this.id,
    required this.use,
    this.code,
    this.name,
    this.url,
    this.status,
    this.reason,
    this.type,
    this.bases = const [],
    this.expression,
    this.indexing,
  });

  factory StoredSearchParameter.fromJson(Map<String, dynamic> j) =>
      StoredSearchParameter(
        id: j['id'] as String,
        use: j['use'] as String,
        code: j['code'] as String?,
        name: j['name'] as String?,
        url: j['url'] as String?,
        status: j['status'] as String?,
        reason: j['reason'] as String?,
        type: j['type'] as String?,
        bases: (j['bases'] as List? ?? const []).cast<String>(),
        expression: j['expression'] as String?,
        indexing: j['indexing'] is Map<String, dynamic>
            ? IndexingRecord.fromJson(j['indexing'] as Map<String, dynamic>)
            : null,
      );

  final String id;

  /// `indexed`, `inactive` (its status is not active) or `rejected`.
  final String use;
  final String? code;
  final String? name;
  final String? url;
  final String? status;

  /// Why the store could not register it, when [use] is `rejected`.
  final String? reason;
  final String? type;
  final List<String> bases;
  final String? expression;

  /// The store's record of indexing by its code; null when none was queued.
  final IndexingRecord? indexing;
}

/// The store's record of re-indexing one code.
class IndexingRecord {
  const IndexingRecord({
    required this.state,
    required this.interrupted,
    required this.queued,
    this.runningSince,
    this.started,
    this.finished,
    this.resourcesRead,
    this.error,
  });

  factory IndexingRecord.fromJson(Map<String, dynamic> j) => IndexingRecord(
        state: j['state'] as String,
        interrupted: j['interrupted'] as bool? ?? false,
        queued: DateTime.parse(j['queued'] as String),
        runningSince: DateTime.tryParse(j['running_since'] as String? ?? ''),
        started: DateTime.tryParse(j['started'] as String? ?? ''),
        finished: DateTime.tryParse(j['finished'] as String? ?? ''),
        resourcesRead: j['resources_read'] as int?,
        error: j['error'] as String?,
      );

  /// `waiting`, `running`, `done` or `failed`.
  final String state;

  /// A run took it and its process ended first; it runs again.
  final bool interrupted;
  final DateTime queued;
  final DateTime? runningSince;
  final DateTime? started;
  final DateTime? finished;
  final int? resourcesRead;
  final String? error;
}

/// Where the sync stands, from `GET /$sync-status`.
class SyncStatus {
  /// None was run since the app started.
  const SyncStatus.none()
      : state = SyncState.none,
        progress = null,
        error = null,
        peer = null,
        started = null,
        finished = null,
        counts = const {},
        conflicts = const [],
        retryLater = const [],
        waiting = const [],
        failures = const [];

  /// One is running; [progress] is the route's own line.
  const SyncStatus.running(String this.progress)
      : state = SyncState.running,
        error = null,
        peer = null,
        started = null,
        finished = null,
        counts = const {},
        conflicts = const [],
        retryLater = const [],
        waiting = const [],
        failures = const [];

  /// The last one stopped early.
  const SyncStatus.failed(String this.error)
      : state = SyncState.failed,
        progress = null,
        peer = null,
        started = null,
        finished = null,
        counts = const {},
        conflicts = const [],
        retryLater = const [],
        waiting = const [],
        failures = const [];

  /// The last one finished: the route's Parameters.
  factory SyncStatus.fromParameters(Map<String, dynamic> json) {
    final counts = <String, int>{};
    final lists = <String, List<String>>{};
    String? peer;
    DateTime? started;
    DateTime? finished;
    for (final p in (json['parameter'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()) {
      final name = p['name'] as String?;
      if (name == null) continue;
      if (p['valueInteger'] is int) {
        counts[name] = p['valueInteger'] as int;
      } else if (p['valueString'] is String) {
        lists.putIfAbsent(name, () => []).add(p['valueString'] as String);
      } else if (name == 'peer') {
        peer = p['valueUrl'] as String?;
      } else if (name == 'started') {
        started = DateTime.tryParse(p['valueInstant'] as String? ?? '');
      } else if (name == 'finished') {
        finished = DateTime.tryParse(p['valueInstant'] as String? ?? '');
      }
    }
    return SyncStatus._done(
      peer: peer,
      started: started,
      finished: finished,
      counts: counts,
      conflicts: lists['conflict'] ?? const [],
      retryLater: lists['retryLater'] ?? const [],
      waiting: lists['waiting'] ?? const [],
      failures: lists['failure'] ?? const [],
    );
  }

  const SyncStatus._done({
    required this.peer,
    required this.started,
    required this.finished,
    required this.counts,
    required this.conflicts,
    required this.retryLater,
    required this.waiting,
    required this.failures,
  })  : state = SyncState.done,
        progress = null,
        error = null;

  final SyncState state;
  final String? progress;
  final String? error;
  final String? peer;
  final DateTime? started;
  final DateTime? finished;

  /// considered, unchanged, writtenToPeer, writtenHere, deletedOnPeer,
  /// deletedHere.
  final Map<String, int> counts;
  final List<String> conflicts;
  final List<String> retryLater;

  /// Held back below: who saved them cannot send them up yet
  /// (`SyncReport.waiting`).
  final List<String> waiting;
  final List<String> failures;
}

/// Whether a sync was run, runs, or how it ended.
enum SyncState { none, running, done, failed }
