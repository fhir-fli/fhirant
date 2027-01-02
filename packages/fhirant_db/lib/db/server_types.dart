/// Manual data classes for server-specific tables (Users, ExportJobs).
///
/// These replace Drift-generated classes so that FhirAntDb can extend FhirDb
/// without needing its own @DriftDatabase annotation or code generation.
/// Field names match the previous Drift-generated classes exactly.
library;

import 'package:drift/drift.dart';

/// A user account in the FHIR server.
class User {
  const User({
    required this.id,
    required this.accountKey,
    required this.username,
    required this.passwordHash,
    required this.salt,
    required this.role,
    required this.active,
    required this.createdAt,
    this.lastLogin,
    this.scopes,
    this.failedLoginCount = 0,
    this.lockedUntil,
    this.patientId,
    this.tokenGeneration = 0,
    this.awaitingOwnerUntil,
    this.claimSent = false,
    this.personId,
    this.canAddPeople = false,
  });

  factory User.fromRow(QueryRow row) {
    return User(
      id: row.read<int>('id'),
      accountKey: row.read<String>('account_key'),
      username: row.read<String>('username'),
      passwordHash: row.read<String>('password_hash'),
      salt: row.read<String>('salt'),
      role: row.read<String>('role'),
      active: row.read<bool>('active'),
      createdAt: row.read<DateTime>('created_at'),
      lastLogin: row.readNullable<DateTime>('last_login'),
      scopes: row.readNullable<String>('scopes'),
      failedLoginCount: row.read<int>('failed_login_count'),
      lockedUntil: row.readNullable<DateTime>('locked_until'),
      patientId: row.readNullable<String>('patient_id'),
      tokenGeneration: row.readNullable<int>('token_generation') ?? 0,
      awaitingOwnerUntil: row.readNullable<DateTime>('awaiting_owner_until'),
      claimSent: row.readNullable<String>('claim_code') != null,
      personId: row.readNullable<String>('person_id'),
      canAddPeople: row.readNullable<bool>('can_add_people') ?? false,
    );
  }
  final int id;

  /// The account's own random name, 128 bits as hex, given when the account
  /// is created and never reused. A token names its account by this (`sub`),
  /// not by [id]: ids restart at 1 in every store, so a token from another
  /// store sharing the signing secret named whoever held the same number
  /// here (fhirant REVIEW-2026-10-17, ASVS 5.0.0 V10.3.3, probe of
  /// 2026-11-21: another store's id 16, an administrator, opened this
  /// store's id 16, a clinician). A backup carries it with the account, so
  /// a token still finds its owner after a restore.
  final String accountKey;
  final String username;
  final String passwordHash;
  final String salt;
  final String role;
  final bool active;
  final DateTime createdAt;
  final DateTime? lastLogin;
  final String? scopes;
  final int failedLoginCount;
  final DateTime? lockedUntil;

  /// The logical id of the Patient this account is about, when it is a
  /// patient-facing account. The server puts it in the token's `patient`
  /// claim; patient/ scopes are confined to this compartment.
  final String? patientId;

  /// The account's token generation. Every token carries the generation it
  /// was issued under (`gen`); one from an earlier generation is refused.
  /// Bumped on a password, role, scope or activation change so that every
  /// session from before it ends (REVIEW-2026-09-17 A14).
  final int tokenGeneration;

  /// Until when the account waits for its owner to set a password, after
  /// an administrator created it or reset its password; null when the
  /// password is the owner's own. While it waits, no password opens it
  /// (OWASP ASVS 5.0.0 V6.4.1, V6.4.6; `FhirAntDb.awaitOwner`).
  final DateTime? awaitingOwnerUntil;

  /// Whether the owner has sent a password that waits for an
  /// administrator's approval (`FhirAntDb.approveClaim`).
  final bool claimSent;

  /// The person this account is, when a phone asked for it: their one id
  /// on every phone (a `urn:uuid`; `FhirAntDb.approvePersonPhone`). Null
  /// for an account made here.
  final String? personId;

  /// May add people: create and change other people's staff records
  /// (Practitioner, PractitionerRole), as a phone's person who can add
  /// people and set PINs does there (Grey 2026-12-14, 2026-12-26). Only an
  /// administrator sets it; the main server never takes a phone's word for
  /// it. It gives no deleting: whether an account deletes is its
  /// permissions' (scopes), and no role but the administrator's deletes
  /// staff records (schema 50).
  final bool canAddPeople;

  @override
  String toString() =>
      'User(id: $id, username: $username, role: $role, active: $active)';
}

/// A bulk export job tracked by the FHIR server.
class ExportJob {
  const ExportJob({
    required this.jobId,
    required this.status,
    required this.requestUrl,
    required this.transactionTime,
    required this.createdAt,
    this.completedAt,
    this.outputJson,
    this.errorJson,
    this.resourceTypes,
    this.since,
    required this.exportLevel,
    this.patientId,
    this.groupId,
    this.typeFilters,
    this.requestedBy,
    required this.fileKey,
    this.withoutTypes,
  });

  factory ExportJob.fromRow(QueryRow row) {
    return ExportJob(
      jobId: row.read<String>('job_id'),
      status: row.read<String>('status'),
      requestUrl: row.read<String>('request_url'),
      transactionTime: row.read<DateTime>('transaction_time'),
      createdAt: row.read<DateTime>('created_at'),
      completedAt: row.readNullable<DateTime>('completed_at'),
      outputJson: row.readNullable<String>('output_json'),
      errorJson: row.readNullable<String>('error_json'),
      resourceTypes: row.readNullable<String>('resource_types'),
      since: row.readNullable<DateTime>('since'),
      exportLevel: row.read<String>('export_level'),
      patientId: row.readNullable<String>('patient_id'),
      groupId: row.readNullable<String>('group_id'),
      typeFilters: row.readNullable<String>('type_filters'),
      requestedBy: row.readNullable<String>('requested_by'),
      fileKey: row.read<String>('file_key'),
      withoutTypes: row.readNullable<String>('without_types'),
    );
  }
  final String jobId;
  final String status;
  final String requestUrl;
  final DateTime transactionTime;
  final DateTime createdAt;
  final DateTime? completedAt;
  final String? outputJson;
  final String? errorJson;
  final String? resourceTypes;
  final DateTime? since;
  final String exportLevel;
  final String? patientId;
  final String? groupId;
  final String? typeFilters;
  final String? requestedBy;

  /// Resource types the job writes nothing of, comma-separated (schema
  /// 45): the types its requester may not read whatever `_type` says, the
  /// server's access log for anyone but its administrators. Kept with the
  /// job because the worker reads the store's types when it runs, after
  /// the request was authorized.
  final String? withoutTypes;

  /// The key the job's files on disk are encrypted under, base64, held
  /// here inside the encrypted store and nowhere else (fhirant
  /// REVIEW-2026-09-17 A8).
  final String fileKey;

  @override
  String toString() =>
      'ExportJob(jobId: $jobId, status: $status, exportLevel: $exportLevel)';
}

/// An OAuth 2.0 authorization code for the authorization code flow.
class AuthorizationCode {
  const AuthorizationCode({
    required this.code,
    required this.clientId,
    required this.userId,
    required this.redirectUri,
    required this.scope,
    this.codeChallenge,
    this.codeChallengeMethod,
    required this.expiresAt,
    required this.used,
    this.tokenGeneration = 0,
  });

  factory AuthorizationCode.fromRow(QueryRow row) {
    return AuthorizationCode(
      code: row.read<String>('code'),
      clientId: row.read<String>('client_id'),
      userId: row.read<int>('user_id'),
      redirectUri: row.read<String>('redirect_uri'),
      scope: row.read<String>('scope'),
      codeChallenge: row.readNullable<String>('code_challenge'),
      codeChallengeMethod: row.readNullable<String>('code_challenge_method'),
      expiresAt: row.read<DateTime>('expires_at'),
      used: row.read<bool>('used'),
      tokenGeneration: row.readNullable<int>('token_generation') ?? 0,
    );
  }
  final String code;
  final String clientId;
  final int userId;
  final String redirectUri;
  final String scope;
  final String? codeChallenge;
  final String? codeChallengeMethod;
  final DateTime expiresAt;
  final bool used;

  /// The account's token generation when the code was issued. A code from
  /// an earlier generation opens no session, as a token from one does not.
  final int tokenGeneration;

  @override
  String toString() => 'AuthorizationCode(code: $code, clientId: $clientId, '
      'userId: $userId, used: $used)';
}

/// [FhirAntDb.createUser] refused [username] because an account already
/// has it: the users table's UNIQUE constraint, which is the one check
/// two concurrent registrations cannot both pass.
class UsernameTaken implements Exception {
  /// Creates the refusal for [username].
  const UsernameTaken(this.username);

  /// The name that is taken.
  final String username;

  @override
  String toString() => 'UsernameTaken: $username';
}

/// What an administrator's approval of an owner's password came to
/// (`FhirAntDb.approveClaim`).
enum ClaimApproval {
  /// The code matched: the password is the account's own now.
  approved,

  /// No such account.
  noAccount,

  /// The account is not waiting for its owner.
  notAwaiting,

  /// The wait ran out; the administrator resets the password again.
  expired,

  /// The owner has not sent a password yet.
  nothingSent,

  /// The code did not match; the password the owner sent was dropped.
  wrongCode,
}

/// An app registered to sign people in through `/auth/authorize`
/// (`oauth_clients`, `oauth_client_redirects`; schema 32).
class OAuthClient {
  const OAuthClient({
    required this.clientId,
    required this.name,
    required this.registered,
    required this.redirectUris,
    this.jwks,
    this.jwksUri,
    this.systemScopes = const [],
    this.device = false,
    this.auditForwarder = false,
  });

  /// The client_id the app sends.
  final String clientId;

  /// A name for people.
  final String name;

  /// When it was registered.
  final DateTime registered;

  /// Every address it may be sent back to after sign-in.
  final List<String> redirectUris;

  /// The public key set the app signs its own sign-in with (SMART Backend
  /// Services, a JWK Set as JSON), registered by value; null when none.
  final String? jwks;

  /// Where the app publishes that key set instead; null when none.
  final String? jwksUri;

  /// The `system/` scopes the app may be granted when it signs in as
  /// itself; empty for an app that only signs people in.
  final List<String> systemScopes;

  /// Whether this is a phone registered at the main server (schema 35): signed
  /// in as itself, it is held to its scopes on records and never given the
  /// server's own authority (backup, restore, export, reindex, sync, search
  /// parameters, rest-hooks), whatever `system/*` scope it holds. A phone that
  /// keeps the main server's records needs `system/*.cruds` on them; that scope
  /// alone would otherwise be the authority to overwrite the whole main server
  /// with `$restore`.
  final bool device;

  /// Whether the app may send AuditEvents naming other devices, not only
  /// itself (schema 39): the server on the ground, passing its phones'
  /// access logs on to the cloud server. IHE ITI Supplement "Add RESTful
  /// ATNA (Query and Feed)" Rev. 3.6 (2025-11-25), 3.20.4.2.4: "the Audit
  /// Record Forwarder shall: apply filtering rules ... forward all
  /// AuditEvent Resources that match filters to their configured
  /// destinations". Only an administrator grants it.
  final bool auditForwarder;

  /// Whether the app may sign in as itself (`client_credentials`): it has
  /// a key set, by value or by address.
  bool get signsInAsItself => jwks != null || jwksUri != null;
}

/// A change of the receiving server one administrator asked for, waiting
/// for another's approval (`receiver_change`,
/// `FhirAntDb.requestReceiverChange`).
class ReceiverChange {
  /// Creates a waiting change.
  const ReceiverChange({
    required this.receiver,
    required this.receiverCertificate,
    required this.requestedBy,
    required this.requestedByName,
    required this.requestedAt,
  });

  /// The receiving server asked for; null to send nowhere.
  final String? receiver;

  /// Its certificate's fingerprint, as `AuditForwarding.receiverCertificate`.
  final String? receiverCertificate;

  /// Who asked: their account's key (`User.accountKey`) and username.
  final String requestedBy;
  final String requestedByName;

  /// When they asked.
  final DateTime requestedAt;
}

/// How `FhirAntDb.approveReceiverChange` ended.
enum ReceiverApproval {
  /// The change is made.
  approved,

  /// No change waits, or another one does than the one approved.
  otherChange,

  /// The approver is not another administrator: an active one, signed
  /// in with a password or phone of their own, who did not ask.
  notAnother,
}

/// What a change to the administrators asked for does
/// (`FhirAntDb.askAdminChange`). Each gives or takes administrator control
/// of this server, so with two or more administrators a second one
/// approves it (Grey 2026-12-31).
enum AdminChangeKind {
  /// Makes an account an administrator, or makes an administrator not
  /// one ([AdminChange.detail] `role`).
  role,

  /// Switches an administrator's account on or off (`active`).
  active,

  /// Resets an administrator's password: it waits for its owner.
  reset,

  /// Approves the password an administrator's owner sent (`code`, the
  /// code they were shown).
  claim,

  /// Lets a phone sync as a person whose account here is, or is made, an
  /// administrator (`person_id`, `client_id`, `role`, `can_add_people`).
  phone,

  /// Refuses the only phone an administrator signs in by (`person_id`,
  /// `client_id`): they would count no more.
  refusePhone,

  /// Removes an app registration that is the only phone an administrator
  /// signs in by (`client_id`, `registered`: the registration it was
  /// asked for, in milliseconds).
  removePhone,

  /// Changes the registration of the only phone an administrator signs in
  /// by: a new key, which drops what the phone was approved to sync as, or
  /// no longer a device (`client_id`, `registered`, `was` and `put`: the
  /// registration before and the one asked for).
  changeClient,

  /// Changes an administrator's scopes (`scopes`, or null for the role's).
  scopes,

  /// Registers a server that sends other people's records here, gives a
  /// registration that right, or puts a new key on one that has it
  /// (`client_id`, `registered`, `was` and `put`, as [changeClient]; the
  /// first two null for a new registration).
  relay;

  /// Whether the change gives somebody a new way to sign in to the
  /// account it is about: that account's owner may approve it or refuse
  /// it, administrator or not.
  bool get isWayIn => this == claim || this == phone;
}

/// What [FhirAntDb.guardAdministrators] did with a change.
enum AdministratorsGuard {
  /// Made.
  made,

  /// Not made: it would take an administrator out of the count while two
  /// or more count; it is asked for instead.
  asks,

  /// Not made: it would leave no administrator who counts.
  lastAdministrator,
}

/// A change to the administrators one administrator asked for, waiting
/// for another's approval (`admin_change`). It ends 24 hours after it was
/// asked, as AWS Multi-party approval's sessions do ("24-hour workflow",
/// read 2026-12-31).
class AdminChange {
  /// Creates a waiting change.
  const AdminChange({
    required this.id,
    required this.kind,
    required this.targetKey,
    required this.targetName,
    required this.detail,
    required this.requestedBy,
    required this.requestedByName,
    required this.requestedAt,
  });

  /// Its number; never used again for another.
  final int id;

  final AdminChangeKind kind;

  /// The account it changes, by its key (`User.accountKey`); null for a
  /// phone's person who has no account here yet.
  final String? targetKey;

  /// That account's username, or the person's name, when it was asked.
  final String targetName;

  /// What it does, by [kind].
  final Map<String, dynamic> detail;

  /// Who asked: their account's key, or [Restorer.nobody] for a restore
  /// nobody signed in ran, and their username.
  final String requestedBy;
  final String requestedByName;

  /// When they asked.
  final DateTime requestedAt;

  /// The accounts it is about, by key: [targetKey], and every other one a
  /// phone they share signs in (`targets` in [detail]).
  Set<String> get targets => {
        if (targetKey != null) targetKey!,
        ...(detail['targets'] as List? ?? const []).cast<String>(),
      };

  /// How long a change waits before it ends unapproved.
  static const lifetime = Duration(hours: 24);
}

/// How `FhirAntDb.cancelAdminChange` ended.
enum AdminChangeCancel {
  /// Dropped.
  cancelled,

  /// None waits by that number.
  none,

  /// It is about the one cancelling and another asked for it; it still
  /// waits.
  aboutCaller,
}

/// What a restore added besides FHIR records (`FhirAntDb.restoreEncrypted`),
/// for the access log and the one who restored.
class RestoredAccess {
  /// Creates the list.
  const RestoredAccess({
    required this.accounts,
    required this.phones,
    required this.relaysHeld,
  });

  /// The accounts it added.
  final List<User> accounts;

  /// The phones' approvals, refusals and asks it added, as they stand.
  final List<PersonPhone> phones;

  /// The registrations of servers that send other people's records which
  /// it left out, by client_id: each waits for an administrator.
  final List<String> relaysHeld;
}

/// How `FhirAntDb.takeAdminChange` ended.
enum AdminChangeTake {
  /// Taken: it no longer waits, and the approver makes it.
  taken,

  /// None waits by that number (never asked, cancelled, approved, or
  /// ended after [AdminChange.lifetime]).
  none,

  /// The approver is not another administrator (as
  /// [ReceiverApproval.notAnother]); it still waits.
  notAnother,
}

/// Who ran a restore, for `FhirAntDb.restoreEncrypted`: an administrator
/// account brought by the backup, or a phone let sync as an
/// administrator, waits for an administrator here unless the one who
/// restored could have made it alone (`AdminChange`).
class Restorer {
  const Restorer({
    required this.accountKey,
    required this.name,
  });

  /// [accountKey] of a restore no account here ran.
  static const nobody = 'nobody';

  /// Their account's key, or [nobody].
  final String accountKey;

  /// Their username, or what to call a restore no account ran.
  final String name;
}

/// Where this device sends its access log (`audit_forwarding`, schema 34)
/// and how far it has got.
class AuditForwarding {
  const AuditForwarding({
    required this.receiver,
    required this.sentThrough,
    this.receiverCertificate,
    this.lastAttempt,
    this.lastSuccess,
    this.lastError,
    this.recordsLastAttempt,
    this.recordsLastSuccess,
    this.recordsLastError,
  });

  /// When the automatic upload of records to the receiving server was last
  /// tried, when one last got through, and why the last one stopped (null
  /// when it got through).
  final DateTime? recordsLastAttempt;
  final DateTime? recordsLastSuccess;
  final String? recordsLastError;

  /// The receiving server's base URL.
  final String receiver;

  /// SHA-256 fingerprint of the receiving server's certificate, colon-separated
  /// hex, when that certificate is its own (a phone's); null when an authority
  /// the device trusts signed it.
  final String? receiverCertificate;

  /// The place (`audit_outbox.seq`) of the last AuditEvent the receiving
  /// server accepted, or passed over; the next send starts after it.
  final int sentThrough;

  /// When a send was last tried, and when one last got through.
  final DateTime? lastAttempt;
  final DateTime? lastSuccess;

  /// Why the last try failed; null when it got through.
  final String? lastError;
}

/// One stored resource, as written: for reading a type in the order it
/// was written.
class StoredResource {
  const StoredResource(
    this.id,
    this.lastUpdated,
    this.json, {
    this.seq = 0,
  });

  final String id;

  /// Its place in the order written (`audit_outbox.seq`).
  final int seq;

  /// Milliseconds since 1970.
  final int lastUpdated;

  /// The resource's JSON as stored.
  final String json;
}

/// The zone value that names the person whose writes these are: a save
/// made inside a zone carrying it records them as the saver of the new
/// version (`FhirAntDb.versionSavers`).
const Symbol savedByZoneKey = #fhirant.savedBy;

/// Where a phone's ask to sync as a person stands at the main server
/// (`FhirAntDb.askPersonOnPhone`).
enum PersonPhoneStatus {
  /// Asked; no administrator has decided.
  waiting,

  /// An administrator approved it: the phone may sync as the person.
  approved,

  /// An administrator refused it.
  refused,
}

/// One phone's ask to sync as one person (`person_phones`).
class PersonPhone {
  const PersonPhone({
    required this.personId,
    required this.clientId,
    required this.name,
    required this.status,
    required this.asked,
    this.decided,
    this.username,
  });

  /// The person's one id on every phone (a `urn:uuid`).
  final String personId;

  /// The phone's client_id at this server.
  final String clientId;

  /// The person's name, as the phone last gave it.
  final String name;

  /// Where the ask stands.
  final PersonPhoneStatus status;

  /// When the phone first asked.
  final DateTime asked;

  /// When an administrator decided, or null.
  final DateTime? decided;

  /// The username of the person's account here, once there is one.
  final String? username;
}

/// Where the last `$sync` with a peer left one record (`sync_pairs`):
/// [local], the version here it went through; [remote], the peer's
/// version the next version sent builds on (`$sync-up` `base`: the peer's
/// version of what this side sent); [took], on a server, the peer's newest
/// version whose history this side holds through (`$sync-down` `since`).
/// They differ when the peer kept what was sent as a copy, or had saved
/// versions this side has not taken yet: those come down from [took].
typedef SyncPair = ({String? local, String? remote, String? took});
