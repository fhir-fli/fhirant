import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/audit_feed.dart';
import 'package:fhirant_server/src/auth/person_grant.dart' show isPersonId;
import 'package:fhirant_server/src/live/live_updates.dart' show LiveUpdates;
import 'package:fhirant_server/src/middlewares/auth_middleware.dart'
    show deviceRole;
import 'package:fhirant_server/src/sync/audit_forwarder.dart' show keepsRecords;
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:shelf/shelf.dart';

/// The authenticated caller, as the middleware established it, and the one
/// set of rules that says what it may touch.
///
/// REVIEW-2026-09-08 §1: the 2026-09-06 set put the patient compartment on
/// the type-level search, the read and `$everything`, each handler asking
/// for it in its own words. Every other way of reaching a resource lacked
/// it: the root path, Bundle entries, history, system search, `$document`,
/// `$evaluate`, conditional create and delete, includes, and the body of a
/// write. So the rules live here once, and the middleware, the Bundle
/// processor and every handler ask this class the same questions:
/// [may] (the scope), [compartmentFor] (the confinement), and
/// [authorizeRequest] (a method and a path, as the middleware sees them).
/// The `auth_user` key under which the auth middleware puts this server's
/// own device id for an app that passes on other devices' access logs
/// ([Principal.forwardsAuditTo]).
const auditForwarderReceiverKey = 'audit_forwarder_receiver';

/// What a transaction or history Bundle makes of each record it writes,
/// keyed `Type/id` (bundle_handler.dart `_bundledResources`), with the
/// notes among them that were held before the Bundle began
/// ([heldBefore]). A rule that passes a record "this Bundle makes" passes
/// only one it makes new: a note held already and written again in the
/// Bundle is a held note (review 2026-12-29: a transaction carrying an
/// amendment of a held note and a staff record at its signer's id took
/// both).
class BundledRecords extends MapView<String, fhir.Resource?> {
  /// Creates them over [map], what the Bundle makes, with the keys
  /// [heldBefore].
  const BundledRecords(super.map, this.heldBefore);

  /// For a request that is no Bundle.
  static const none = BundledRecords({}, {});

  /// The `DocumentReference/id` keys among these that were held when the
  /// Bundle began.
  final Set<String> heldBefore;

  /// Whether the Bundle makes [key] new: it writes it, and it was not
  /// held before.
  bool makesNew(String key) => containsKey(key) && !heldBefore.contains(key);
}

/// A save stopped inside its own transaction by the rules asked again
/// there ([storeStillAllowed]).
class RefusedAtSave implements Exception {
  /// Creates one answering [response].
  RefusedAtSave(this.response);

  /// The refusal, as [storeRefusal] gave it.
  final Response response;
}

/// [storeRefusal] asked again inside the save's transaction
/// (`saveResourceIfStill` stillAllowed): throws [RefusedAtSave]. What a
/// write is allowed on can be another record (a staff record's id and the
/// notes that name it; a note and the one it replaces), which the first
/// answer read before the save began.
Future<void> Function() storeStillAllowed(
  Principal? principal,
  fhir.Resource resource, {
  required FhirAntDb db,
  bool creating = false,
}) =>
    () async {
      final refused =
          await storeRefusal(principal, resource, db: db, creating: creating);
      if (refused != null) throw RefusedAtSave(refused);
    };

/// The request context key the dev-mode middleware sets, and nothing
/// else does: this server runs with authentication off. It is not read
/// from `auth_user`, whose username a token supplies: an app registered
/// as `dev-mode` has that username and, as every app, the id -1.
const authenticationOffKey = 'fhirant.authentication_off';

class Principal {
  Principal({
    required this.userId,
    required this.username,
    required this.role,
    required this.scopes,
    this.patientId,
    this.clientId,
    this.forwardsAuditTo,
    this.personId,
    this.canAddPeople = false,
    this.authenticationOff = false,
  }) : _parsed = scopes.map(SmartScope.parse).whereType<SmartScope>().toList();

  /// The caller the middleware put on the request, or null when nothing
  /// authenticated it (dev mode injects a synthetic admin; a handler test
  /// calling a handler directly puts nothing).
  static Principal? of(Request request) {
    final authUser = request.context['auth_user'];
    if (authUser is! Map<String, dynamic>) return null;
    final rawScopes = authUser['scopes'];
    final scopes = rawScopes is List
        ? rawScopes.cast<String>()
        : (authUser['scope'] is String &&
                (authUser['scope'] as String).isNotEmpty)
            ? (authUser['scope'] as String).split(' ')
            : SmartScopeEnforcer.defaultScopesForRole(
                authUser['role'] as String? ?? 'readonly',
              );
    final rawId = authUser['userId'];
    return Principal(
      userId: rawId is int ? rawId : int.tryParse('$rawId') ?? -1,
      username: authUser['username'] as String? ?? '',
      role: authUser['role'] as String? ?? 'readonly',
      scopes: scopes,
      patientId: (authUser['patientId'] ?? authUser['patient']) as String?,
      clientId: authUser['client_id'] is String
          ? authUser['client_id'] as String
          : null,
      forwardsAuditTo: authUser[auditForwarderReceiverKey] is String
          ? authUser[auditForwarderReceiverKey] as String
          : null,
      authenticationOff: request.context[authenticationOffKey] == true,
      personId: authUser['person_id'] is String
          ? authUser['person_id'] as String
          : null,
      canAddPeople: authUser['can_add_people'] == true,
    );
  }

  final int userId;
  final String username;
  final String role;
  final List<String> scopes;

  /// The Patient this caller's `patient/` scopes are about, from the token's
  /// `patient` claim; null for a caller with no patient context.
  final String? patientId;

  /// The registered app this caller signed in through, from the token's
  /// `client_id` claim (RFC 9068 §2.2); null for a session signed in on the
  /// server itself. A phone is registered as an app of its own, under its
  /// device id, so this names the phone (see `audit_feed.dart`).
  final String? clientId;

  /// When the caller is an app registered to pass on other devices' access
  /// logs (OAuthClient.auditForwarder), this server's own device id, which
  /// no AuditEvent it sends may name; null for every other caller.
  final String? forwardsAuditTo;

  /// The person this caller is, their one id on every phone
  /// (`urn:uuid:...`, auth/person_grant.dart), when the account is a
  /// person's; null for every other caller.
  final String? personId;

  /// Whether the account may add people (`User.canAddPeople`): create
  /// and change other people's Practitioner and PractitionerRole. Its
  /// scopes still decide whether it writes those types at all.
  final bool canAddPeople;

  final List<SmartScope> _parsed;

  /// Whether a scope grants [permission] (one of c r u d s) on
  /// [resourceType], and this server's own rule lets it: the access log
  /// is read only by those [mayReadAuditLog] names.
  bool may(String resourceType, String permission) {
    if (resourceType == 'AuditEvent' &&
        (permission == 'r' || permission == 's') &&
        !mayReadAuditLog) {
      return false;
    }
    return SmartScopeEnforcer.isAuthorized(scopes, resourceType, permission);
  }

  /// Whether this caller may read the access log (AuditEvent): an
  /// administrator, or a client granted a scope that names AuditEvent
  /// with `r` or `s`. A scope on every type (`*`) is not enough: a
  /// clinician's `user/*.*` and a phone's `system/*.cruds` cover the
  /// record, not the log of who looked at it. Scarab ACCESS-ROLES gives
  /// reading the log to the person who can add people, not to clinicians,
  /// and HIPAA 164.312(b) asks for "audit controls" that "record and
  /// examine activity". SMART App Launch 2.2.0
  /// scopes-and-launch-context.html (read 2026-12-19): scopes are "always
  /// limited by underlying system policies and permissions". Measured
  /// 2026-12-19: each phone sync downloaded the main server's new log in
  /// its whole-server history (Grey: "We shouldn't be downloading the
  /// servers logs onto other phones").
  bool get mayReadAuditLog =>
      role == 'admin' ||
      _parsed.any(
        (s) =>
            s.resourceType == 'AuditEvent' &&
            (s.permissions.contains('r') || s.permissions.contains('s')),
      );

  /// The compartment that confines [permission] on [resourceType], or null
  /// when nothing confines it.
  ///
  /// Decided per type and permission, not per token: a type is confined
  /// when every scope that grants the permission on it is a `patient/`
  /// scope, and unconfined when a `user/` or `system/` scope grants it. A
  /// token `patient/Observation.rs user/Practitioner.rs`, the shape of an
  /// ordinary SMART patient app, reads Observations inside its patient's
  /// compartment and Practitioners anywhere. It used to be all or nothing
  /// (`isPatientOnlyContext`): one `user/` scope on any type lifted the
  /// compartment from every type (REVIEW-2026-09-08 row 3).
  ///
  /// A type no scope grants is reported confined when a patient context
  /// exists (the scope check refuses it separately); fail closed.
  CompartmentScope? compartmentFor(String resourceType, String permission) {
    final patient = patientId;
    if (patient == null) return null;
    for (final scope in _parsed) {
      if (scope.resourceType != '*' && scope.resourceType != resourceType) {
        continue;
      }
      if (!scope.permissions.contains(permission)) continue;
      if (scope.context != 'patient') return null;
    }
    return CompartmentScope('Patient', patient);
  }

  /// Whether the caller may read data a request does not name by type: a
  /// `user/` or `system/` scope on every type with `r`.
  bool get mayReadUnscoped =>
      SmartScopeEnforcer.isUnscopedDataAccessAuthorized(scopes, 'r');

  /// Whether this caller may read records of some type.
  bool get readsSomeType => _parsed.any((s) => s.permissions.contains('r'));

  /// Whether the caller holds system-level authority: the admin role or a
  /// `system/` scope.
  bool get isSystem => SmartScopeEnforcer.isSystemAuthorized(scopes, role);

  /// Who owns what this caller starts (an export job): the account's id,
  /// or for an app signed in as itself, which has no account, `app:` and
  /// its client_id. Every app's userId is -1, so by id alone each app
  /// owned every other app's jobs.
  String get ownerKey =>
      userId < 0 && clientId != null ? 'app:$clientId' : '$userId';

  /// Whether this is the caller a server with authentication off gives
  /// every request ([authenticationOffKey]): no one is signed in, so a
  /// rule about who a person is has no one to ask about.
  final bool authenticationOff;

  /// Whether this is the synthetic caller dev mode injects.
  bool get isDevMode => authenticationOff;

  /// The types among [resourceTypes] this caller may not [permission].
  List<String> unauthorizedTypes(
    Iterable<String> resourceTypes,
    String permission,
  ) =>
      resourceTypes.where((t) => !may(t, permission)).toSet().toList()..sort();
}

/// Authorizes [method] on [path] for [principal] the way the middleware
/// does for a request, and the way a Bundle entry must be authorized too:
/// an entry `PUT Patient/p2` is the request `PUT /Patient/p2` and gets the
/// same answer (REVIEW-2026-09-08 row 2). Returns null when allowed, or the
/// 401/403 response that refuses it.
///
/// [path] is the URL path without a leading slash and without its query;
/// [isEntry] is true for a Bundle entry, where the root path and the root
/// operations do not occur.
Response? authorizeRequest(
  Principal principal,
  String method,
  String path,
) {
  final scopes = principal.scopes;
  // Privileged root-level system operations ($backup/$restore/$export)
  // carry no resource type, so the resource-scope check below never
  // covers them: admin role or an explicit system/ scope.
  if (SmartScopeEnforcer.isPrivilegedSystemOperation(path)) {
    if (!principal.isSystem) {
      return forbidden(
        'This operation requires system-level (admin) privilege.',
      );
    }
  }

  // A patient-context scope with no patient context has nothing to be
  // confined to: refused before anything else, at the root as at a type.
  // It used to be refused only on a typed path, so `GET /?_type=Patient`
  // returned every patient (REVIEW-2026-09-17 A1).
  if (SmartScopeEnforcer.hasPatientScopes(scopes) &&
      principal.patientId == null) {
    return forbidden(
      'patient/ scopes require a patient context (patient claim in JWT)',
    );
  }

  final permission = SmartScopeEnforcer.methodToPermission(method, path);
  final resourceType = SmartScopeEnforcer.resourceTypeFromPath(path);

  // The audit trail records what every caller did; nobody it records may
  // change it. Every change to an AuditEvent by a client (update, patch,
  // delete, `$meta-add`, `$meta-delete`, conditional or not, REST or Bundle
  // entry) is refused, the administrator's included: the server writes its
  // own records straight to the store (REVIEW-2026-09-17 A2). The one
  // write a client may make is to add a device's own log, signed in as
  // that device (audit_feed.dart, IHE ITI-20); which device an entry names
  // is checked against the resource itself, in [storeRefusal].
  if (resourceType == 'AuditEvent' &&
      permission != null &&
      permission != 'r' &&
      permission != 's' &&
      !(permission == 'c' && principal.clientId != null)) {
    return forbidden(
      permission == 'c'
          ? auditFeedNoDevice
          : 'AuditEvent cannot be changed or deleted by a client; a log '
              'entry, once kept, stays as it was.',
    );
  }

  // Deleting a SearchParameter stops the indexing it defined, for every
  // later write of its base types: system authority, as creating one is
  // (storeRefusal). Decided here so the conditional delete and a Bundle
  // entry answer as the instance delete does; the check used to live in
  // the instance delete handler alone (REVIEW-2026-09-17 A6).
  if (resourceType == 'SearchParameter' &&
      permission == 'd' &&
      !principal.isSystem) {
    return forbidden(
      'A SearchParameter changes what this server indexes; deleting one '
      'requires system-level (admin) privilege.',
    );
  }

  // Root-level operations that read stored data the request does not name
  // ($fhirpath, $cql, $immds-forecast): a user- or system-context scope
  // covering all resource types, deny-by-default. The export status and
  // file routes are authorized by their handlers against the job's owner;
  // $sync-up and $sync-down record by record as the caller.
  // $sync-up and $sync-down still ask for a read of some type: a sign-in
  // that reads nothing (a phone's own, for its access log alone) has no
  // record to sync.
  if (SmartScopeEnforcer.isRecordCheckedOperation(path) &&
      !principal.readsSomeType) {
    return forbidden(
      'A sync sends and takes records the caller may read; this sign-in may '
      'read none.',
    );
  }
  if (SmartScopeEnforcer.isRootDataOperation(path) &&
      !SmartScopeEnforcer.isOwnerCheckedOperation(path) &&
      !SmartScopeEnforcer.isRecordCheckedOperation(path)) {
    if (!SmartScopeEnforcer.isUnscopedDataAccessAuthorized(
      scopes,
      permission ?? 'r',
    )) {
      return forbidden(
        'This operation can return data the request does not name, so it '
        'requires a user- or system-context scope covering all resource '
        'types.',
      );
    }
  }

  if (permission != null) {
    // Only enforce scopes for resource-targeted requests. `_history` and
    // `_search` at the root name no type; their handlers check each type
    // they touch.
    if (resourceType != null &&
        resourceType != '_history' &&
        resourceType != '_search') {
      if (!principal.may(resourceType, permission) &&
          !mayCreateOwnLiveSubscription(principal, method, path) &&
          !mayDeleteOwnLiveSubscription(principal, method, path) &&
          !mayBindOwnLiveSubscription(principal, method, path) &&
          !mayWatchAsDevice(principal, method, path)) {
        return forbidden('Insufficient scope for $permission on $resourceType');
      }
    }
  }
  return null;
}

/// Whether [principal], who may not create Subscriptions, may still ask to
/// create one by `POST [base]/Subscription` ([method], [path]): anyone who
/// may read records of some type ([Principal.readsSomeType]), a
/// registration clerk too, for their own live updates alone. Grey
/// 2026-12-22: "If you can read something, they should be able to see
/// updates". (It asked for a read of Subscriptions, which every role had
/// until a clerk's did not, 2026-12-26.) The resource itself is checked when it
/// is stored ([storeRefusal] with `creating`): a websocket Subscription
/// on the live topic ([LiveUpdates.topicUrl]) and nothing else, made by a
/// person (an app's token owns none, so it may not). Medplum's
/// access-policy guide asks the same for every user of its websocket
/// subscriptions: create on `Subscription?type=websocket&author=%profile`,
/// "so that users can only manage their own subscriptions" (docs/access/
/// access-policies.md, "WebSocket Subscriptions", read 2026-12-22); there
/// an administrator grants it, here every reader has it. What it may hear
/// is still only what it may read (live/live_updates.dart, at every
/// send), and the server keeps one per person per phone
/// ([LiveUpdates.recordOwner]).
bool mayCreateOwnLiveSubscription(
  Principal principal,
  String method,
  String path,
) {
  final bare = path.startsWith('/') ? path.substring(1) : path;
  return method.toUpperCase() == 'POST' &&
      bare.replaceFirst(RegExp(r'/+$'), '') == 'Subscription' &&
      principal.readsSomeType;
}

/// Whether [principal], who may not delete Subscriptions, may still ask to
/// delete one by `DELETE [base]/Subscription/[id]` ([method], [path]): a
/// person who may read records of some type, for the live-update one they
/// made,
/// which a phone deletes when the person signs out on it
/// (sync/live_client.dart). Which one is theirs is checked against the
/// owner recorded at its making ([lookupStoredFor], StoredNotOwned).
bool mayDeleteOwnLiveSubscription(
  Principal principal,
  String method,
  String path,
) {
  final parts = (path.startsWith('/') ? path.substring(1) : path)
      .replaceFirst(RegExp(r'/+$'), '')
      .split('/');
  return method.toUpperCase() == 'DELETE' &&
      parts.length == 2 &&
      parts[0] == 'Subscription' &&
      parts[1].isNotEmpty &&
      principal.userId >= 0 &&
      principal.readsSomeType;
}

/// Whether [principal], a person who may not read Subscriptions, may still
/// ask for a binding token (`$get-ws-binding-token`, [method] GET or POST
/// on [path]) to hear their own live updates: one who may read records of
/// some type, as [mayCreateOwnLiveSubscription]. That it is theirs is
/// checked against the owner recorded at its making ([lookupStoredFor],
/// StoredNotOwned).
bool mayBindOwnLiveSubscription(
  Principal principal,
  String method,
  String path,
) {
  final bare = (path.startsWith('/') ? path.substring(1) : path)
      .replaceFirst(RegExp(r'/+$'), '');
  final verb = method.toUpperCase();
  return principal.userId >= 0 &&
      principal.readsSomeType &&
      (verb == 'POST' || verb == 'GET') &&
      RegExp(r'^Subscription/[A-Za-z0-9\-.]{1,64}/\$get-ws-binding-token$')
          .hasMatch(bare);
}

/// Whether [principal], a phone or server signed in as itself
/// ([deviceRole]), may make [method] on [path] to hear its own topic
/// (live/live_updates.dart, Grey 2026-12-24): `POST [base]/Subscription`,
/// and `$get-ws-binding-token` on one. A device holds no scope on
/// Subscription. What it may make is checked when it is stored
/// ([storeRefusal] with `creating`) and activated: a websocket
/// Subscription with content `empty`, on the approvals topic, or on the
/// records topic when the device keeps this server's records. A token is
/// given only to the device that made it ([LiveUpdates.issue]).
bool mayWatchAsDevice(Principal principal, String method, String path) {
  if (principal.userId >= 0 || principal.role != deviceRole) return false;
  final bare = (path.startsWith('/') ? path.substring(1) : path)
      .replaceFirst(RegExp(r'/+$'), '');
  final verb = method.toUpperCase();
  if (bare == 'Subscription') return verb == 'POST';
  return (verb == 'POST' || verb == 'GET') &&
      RegExp(r'^Subscription/[A-Za-z0-9\-.]{1,64}/\$get-ws-binding-token$')
          .hasMatch(bare);
}

/// Why [principal] may not store [resource], or null. A `Subscription` with
/// a rest-hook channel makes this server PUT every matching resource to a
/// URL of the subscriber's choosing, with headers of the subscriber's
/// choosing, from inside the network, on every write: an outbound feed of
/// the record. Creating or changing one is system authority (the admin
/// role or a `system/` scope); a websocket subscription, which the client
/// dials in for, stays open to anyone who may create Subscriptions. Any
/// account with `c` on Subscription could register a rest-hook
/// (REVIEW-2026-09-08 row 18).
///
/// [creating] is true for a create: an account that may not create
/// Subscriptions creates its own live-update one and nothing else
/// ([mayCreateOwnLiveSubscription]).
///
/// [bundled]: what a transaction or history Bundle being applied makes of
/// each record it writes, keyed `Type/id` (a DELETE: null), so a record
/// checked against another one sees it as the Bundle leaves it, whatever
/// the entries' order (R4B http.html: "The outcome of processing the
/// transaction SHALL NOT depend on the order of the resources in the
/// transaction").
Future<Response?> storeRefusal(
  Principal? principal,
  fhir.Resource resource, {
  required FhirAntDb db,
  bool creating = false,
  BundledRecords bundled = BundledRecords.none,
}) async {
  if (principal == null) return null;
  final records = await _recordRefusal(
    principal,
    resource,
    db,
    creating: creating,
    bundled: bundled,
  );
  if (records != null) return forbidden(records);
  if (resource is fhir.AuditEvent) {
    final refused = auditFeedRefusal(principal, resource);
    if (refused != null) return forbidden(refused);
  }
  // A SearchParameter changes what this server indexes on every write of
  // its base types, and its expression runs inside every one of those
  // saves; the Azure FHIR service and HAPI treat defining one as an
  // administrator's act. System authority, like a rest-hook Subscription.
  if (resource is fhir.SearchParameter && !principal.isSystem) {
    return forbidden(
      'A SearchParameter changes what this server indexes; creating or '
      'changing one requires system-level (admin) privilege.',
    );
  }
  if (resource is! fhir.Subscription) return null;
  final channel = resource.channel.type.valueString;
  final criteria = resource.criteria.valueString?.trim();
  // A device signed in as itself creates its own live Subscription:
  // websocket, on the approvals topic, or on the records topic when it
  // keeps this server's records. Anything else is refused below, as for
  // any caller who may not create Subscriptions.
  if (creating &&
      principal.userId < 0 &&
      principal.role == deviceRole &&
      channel == 'websocket' &&
      (criteria == LiveUpdates.phonePeopleTopicUrl ||
          (criteria == LiveUpdates.topicUrl &&
              keepsRecords(principal.scopes)))) {
    return null;
  }
  if (creating &&
      !principal.may('Subscription', 'c') &&
      (principal.userId < 0 ||
          channel != 'websocket' ||
          criteria != LiveUpdates.topicUrl)) {
    return forbidden(
      'Insufficient scope for c on Subscription: a person who may not '
      'create records creates only their own live-update Subscription '
      '(websocket, criteria ${LiveUpdates.topicUrl}); a device signed in as '
      'itself only its own on ${LiveUpdates.phonePeopleTopicUrl}, or on '
      "${LiveUpdates.topicUrl} when it keeps this server's records.",
    );
  }
  if (channel == 'rest-hook' && !principal.isSystem) {
    return forbidden(
      'A rest-hook Subscription sends resources out of this server; creating '
      'or changing one requires system-level (admin) privilege.',
    );
  }
  return null;
}

/// The identifier system of a person's id (`urn:uuid:...`) on their
/// Practitioner. R4B Identifier.value, comment (profiles-types.json): "If
/// the value is a full URI, then the system SHALL be urn:ietf:rfc:3986."
/// Scarab writes it so (PersonId.identifier).
const personIdSystem = 'urn:ietf:rfc:3986';

/// Why [principal], who is not system authority, may not store [resource]
/// as it is, or null (role_scopes.dart, Grey 2026-12-26). [creating]: a
/// create, whose id the server assigns, so nothing stored is replaced.
/// - a Patient whose links to other Patient records differ in any way
///   from the stored one's. R4B Patient.link (profiles-resources.json):
///   "Link to another patient resource that concerns the same actual
///   patient." Linking or unlinking merges or splits patients, a data
///   manager's or supervisor's act (OpenEvidence 2026-12-26; HL7 RBAC R2
///   Table 8, master patient index, PAD-021);
/// - a Practitioner that is not the caller's own (carrying their person
///   id and no one else's), that was ever someone else's or no one's
///   ([wholeHistoryIsOwn]: a delete does not end what a record was, so
///   no one takes over a deleted record's id and with it its history);
///   a second one carrying their id cannot be: a record carrying a person
///   id is kept at that id ([staffRecordIdRefusal], which holds every
///   caller, an administrator and a relaying server too);
/// - a PractitionerRole whose practitioner is not the caller's own
///   Practitioner, or that was ever not theirs.
///
/// A caller who may add people ([Principal.canAddPeople]) writes anyone's
/// Practitioner and PractitionerRole, as Scarab's person who can add
/// people does on a phone (Grey 2026-12-26). OpenMRS keeps "Add Users",
/// "Edit Users" and "Manage Providers" apart from its administrator
/// (PrivilegeConstants), and DHIS2 has F_USER_ADD_WITHIN_MANAGED_GROUP.
/// Two things stay: a Practitioner carries at most one person id, at that
/// person's id ([staffRecordIdRefusal]), and the person id on a stored
/// one does not change, so no one's record is handed to someone else.
Future<String?> _recordRefusal(
  Principal principal,
  fhir.Resource resource,
  FhirAntDb db, {
  required bool creating,
  BundledRecords bundled = BundledRecords.none,
}) async {
  // Before system authority and the servers that relay records: an
  // administrator, and a copy of what another server took, are held to
  // part of it too.
  final staffId = staffRecordIdRefusal(resource, creating: creating);
  if (staffId != null) return staffId;
  final whose = await _whoseRecordRefusal(
    principal,
    resource,
    db,
    creating: creating,
    bundled: bundled,
  );
  if (whose != null) return whose;
  // After whose record it is: a caller who may not write a colleague's
  // record is told so whether or not one is kept, so a create does not
  // tell them which staff records exist (review 2026-12-29: one who
  // cannot read staff records got one answer for a person whose record
  // was kept and another for one whose was not).
  return creating ? staffRecordKeptRefusal(resource, db) : null;
}

/// [_recordRefusal], apart from the id a staff record is kept at.
Future<String?> _whoseRecordRefusal(
  Principal principal,
  fhir.Resource resource,
  FhirAntDb db, {
  required bool creating,
  required BundledRecords bundled,
}) async {
  if (resource is fhir.DocumentReference) {
    return _noteRefusal(
      principal,
      resource,
      db,
      bundled,
      creating: creating,
    );
  }
  if (_relaysRecords(principal)) return null;
  // The id it is stored at: a create of a staff record carrying a person
  // id is given that person's ([withCreatedId]), whatever id its body
  // has. The rules below read the body's id, which a POST need not
  // carry, and a create skipped them (review 2026-12-29: by POST a person
  // took the id notes held here already named, and signed as it).
  final createdAt = creating ? _onePersonIdOf(resource) : null;
  final id =
      createdAt == null ? resource.id?.valueString : staffRecordIdOf(createdAt);
  // An administrator and one who adds people bring in the staff record of
  // a signer whose notes came ahead of it; neither makes it their own
  // (review 2026-12-29: each took the id carrying their own person id and
  // was then the signer of those notes).
  final own = principal.personId;
  if (resource is fhir.Practitioner &&
      (principal.isSystem || principal.canAddPeople) &&
      id != null &&
      own != null &&
      _carriesAsOwn(resource, own) &&
      await wholeHistoryIsOwn(principal, 'Practitioner', id, db) == null &&
      await _notesName(db, id, bundled)) {
    return 'Notes held here already name Practitioner/$id as their author '
        "or signer; it is that person's record, not your own.";
  }
  if (principal.isSystem) return null;
  Future<fhir.Resource?> stored(fhir.R4ResourceType type) async =>
      creating || id == null ? null : db.getResource(type, id);
  switch (resource) {
    case fhir.Patient():
      final before = await stored(fhir.R4ResourceType.Patient);
      final was = before is fhir.Patient ? _linksOf(before) : <String>[];
      if (!_sameLinks(_linksOf(resource), was)) {
        return 'Linking or unlinking patient records (Patient.link) merges '
            "or splits patients; it is an administrator's to do.";
      }
    case fhir.Practitioner() when principal.canAddPeople:
      // As it last stood, a delete looked through: the person id on a
      // record does not change by deleting and making it again.
      final before = id == null || creating
          ? null
          : await lastStoodAs(db, fhir.R4ResourceType.Practitioner, id);
      // Values under [personIdSystem] are compared with the record as it
      // stood: those it carried stay (a person id, or any other URI an
      // administrator gave it: R4B identifier-registry.html, read
      // 2026-12-26, gives that system "when the identifier is a URI"), and
      // at most one is added, a person id for a record that is no one's
      // yet. It counted every value as a person id, so a record carrying
      // an administrator's URI could not be edited (fourth review of
      // 2026-12-26).
      final was =
          before is fhir.Practitioner ? _personIdsOf(before) : const <String>{};
      final now = _personIdsOf(resource);
      final added = now.difference(was);
      if (was.difference(now).isNotEmpty) {
        return 'The person id on a Practitioner record does not change, nor '
            'any other identifier under $personIdSystem it carries; it is '
            "an administrator's to change.";
      }
      if (added.length > 1 ||
          (added.any(isPersonIdValue) && was.any(isPersonIdValue))) {
        return 'A Practitioner record is one person: it carries at most one '
            'person id ($personIdSystem).';
      }
      // A person id is written as accounts carry it, lower case
      // (auth/person_grant.dart): RFC 9562 §4 lets one UUID be written in
      // either case, and a copy in capitals passed the one-record check
      // (sixth review of 2026-12-26).
      if (added.any((v) => isPersonIdValue(v) && !isPersonId(v))) {
        return 'A person id on a Practitioner record is a urn:uuid in lower '
            'case, as the person signs in with.';
      }
      // A record notes held here already name is that signer's: whose it
      // is, is an administrator's to say (review 2026-12-29).
      if (added.any(isPersonIdValue) &&
          before != null &&
          id != null &&
          await _notesName(db, id, bundled)) {
        return 'Notes held here already name Practitioner/$id as their '
            "author or signer; giving it a person id is an administrator's "
            'to do.';
      }
    case fhir.PractitionerRole() when principal.canAddPeople:
      return null;
    case fhir.Practitioner():
      if (!await _isOwnPractitioner(resource, principal, db)) {
        return 'A person writes only their own Practitioner record, the one '
            "carrying their person id ($personIdSystem) and no one else's; "
            "anyone else's is an administrator's to change.";
      }
      // An id never held here that notes held here already name as their
      // author or signer is that person's record, on its way: whoever
      // made it first became the signer of those notes (review
      // 2026-12-28: a note came in by a sync ahead of its signer's
      // record, and a clinician with no record yet took the id, amended
      // the note and withdrew it). It comes in the way the notes did, by
      // a sync, a restore or an administrator.
      //
      // A record held at their id that carries no person id as it stands,
      // and never carried anyone else's, is theirs to put their id on:
      // under [staffRecordIdRefusal] no one else's id can ever go there.
      // One who adds people made a colleague's record at that id with no
      // identifier, or an administrator saved it without one, and the
      // person could send nothing that made it theirs (review
      // 2026-12-29). When it never carried theirs either, notes that name
      // it are not theirs for the taking, as with an id never held.
      final whole = id == null
          ? null
          : await wholeHistoryIsOwn(principal, 'Practitioner', id, db);
      final past = id == null || whole != false || own == null
          ? null
          : await _pastOf(db, id, own);
      final toTake = past != null && !past.others;
      if (id != null &&
          (whole == null || (toTake && !past.theirs)) &&
          await _notesName(db, id, bundled)) {
        return 'Notes held here already name Practitioner/$id as their '
            'author or signer; that record comes in with them, by a sync '
            'or from an administrator.';
      }
      // Against the record as it stood: they add no value under
      // [personIdSystem] but their own id and take none away, so no one
      // writes another person's id onto their record (fourth review of
      // 2026-12-26: one not yet an account was let on, and later blocked
      // that person's own record); and it was always theirs.
      final stood = id == null || creating
          ? null
          : await lastStoodAs(db, fhir.R4ResourceType.Practitioner, id);
      final was =
          stood is fhir.Practitioner ? _personIdsOf(stood) : const <String>{};
      final now = _personIdsOf(resource);
      if (now.difference(was).any((v) => v != principal.personId) ||
          was.difference(now).isNotEmpty ||
          (id != null && !creating && whole == false && !toTake)) {
        return 'A person writes only their own Practitioner record, the one '
            "carrying their person id ($personIdSystem) and no one else's; "
            "anyone else's is an administrator's to change.";
      }
    case fhir.PractitionerRole():
      // Its Practitioner is held: a transaction writes its roles after
      // its other records (bundle_handler.dart); a batch and a history
      // Bundle run in the order they give.
      if (!await _namesOwnPractitioner(resource, principal, db) ||
          (id != null &&
              !creating &&
              await wholeHistoryIsOwn(principal, 'PractitionerRole', id, db) ==
                  false)) {
        return 'A person writes only their own PractitionerRole, the one '
            "whose practitioner is their own Practitioner; anyone else's is "
            "an administrator's to change.";
      }
    case fhir.Provenance():
      return _copiedFromRefusal(
        principal,
        resource,
        db,
        bundled,
        creating: creating,
      );
    default:
      return null;
  }
  return null;
}

/// Whether [principal] is a server sending up the records it keeps: a
/// device whose registration has "Keeps this server's records" ticked
/// ([keepsRecords]), as the main server is at the cloud server
/// (MainServerSync.scopes). The rules above are about the person who
/// saves; that person's save was checked where they made it, and the
/// record travels as they left it. A phone is registered for its access
/// log alone (device_join.dart, deviceJoinScopes) and sends records up as
/// the person, so these rules hold for it. Sending up was refused for a
/// staff record and any Provenance (sync_chain_test, review of the
/// copied-from change, 2026-12-27).
bool _relaysRecords(Principal principal) =>
    principal.userId < 0 &&
    principal.role == deviceRole &&
    keepsRecords(principal.scopes);

/// The agent type of the one who signs a note, as a copied-from record
/// names them: provenance-participant-type `author` ("An agent that
/// originates, or significant changes to, the entity"; R4B binds
/// Provenance.agent.type to ValueSet/provenance-agent-type, which takes
/// this whole code system; read 2026-12-27).
const _participantTypeSystem =
    'http://terminology.hl7.org/CodeSystem/provenance-participant-type';

/// Why [principal], who is not system authority, may not store
/// [provenance], or null. Such a person writes one kind of Provenance:
/// when they sign their own note, the record of the notes they copied
/// text from (Grey 2026-12-27; Tsou et al. 2017, PMID 28074211,
/// recommendation 2: "Ensure the provenance of copy and paste material is
/// readily available"). Made once: clinicians change and delete none
/// (role_scopes.dart grants `cu`, `u` for the PUT a phone sends it up
/// in; a change to one held is refused below).
/// - every target is a DocumentReference that is signed (docStatus final
///   or amended, R4B CompositionStatus), not entered in error, whose
///   author or authenticator is the caller's own Practitioner, and all
///   about one patient;
/// - one agent: the caller's own Practitioner, of type `author`, acting
///   for no one else (no onBehalfOf);
/// - at least one entity, each `quotation` (R4B provenance-entity-role:
///   "The repeat of (some or all of) an entity, such as text or image, by
///   someone who might or might not be its original author"), naming a
///   DocumentReference about the same patient, with no agents of its own.
///
/// No reference names a version (`.../_history/n`). Each server numbers
/// its own versions (fhir_db assigns versionId on every save; sync keeps
/// a pair of numbers per version, sync_job.dart setSyncPair) and sync
/// does not rewrite a version inside a reference, so a phone's version 2
/// is another version on the main server: checked against it, a signed
/// note read as a draft and was refused on every sync, or a source
/// matched text that was not copied (second review, 2026-12-27). Refused
/// until sync carries a version reference across.
Future<String?> _copiedFromRefusal(
  Principal principal,
  fhir.Provenance provenance,
  FhirAntDb db,
  BundledRecords bundled, {
  required bool creating,
}) async {
  const only = 'A clinician saves one kind of Provenance: the record of the '
      'notes they copied text from, made when they sign their own note. ';
  // Made once, never changed. A phone sends what it saved up as a history
  // Bundle, every entry a PUT (bundle_handler.dart), so a PUT that makes a
  // new one is a create; one that would change a Provenance held here,
  // or make again one that was deleted, is refused, and sending the same
  // one again changes nothing and passes.
  final id = provenance.id?.valueString;
  if (!creating && id != null) {
    final history = await db.getHistory(fhir.R4ResourceType.Provenance, id);
    if (history.isNotEmpty) {
      final held = history.first;
      final stood = held.deleted ? null : held.resource;
      if (stood == null || !_sameContent(stood, provenance)) {
        return '${only}It is made once and never changed or made again.';
      }
    }
  }
  // [held]: a reference of the target note, which is held or written by
  // an entry of its own and checked there; this record's own references
  // are checked whole (review 2026-12-30: with one flag for both, a
  // colleague's person id went beside the agent's reference).
  Future<bool> isOwn(fhir.Reference? reference, {bool held = false}) =>
      _isOwnPractitionerRef(principal, db, bundled, reference, held: held);

  // The note as this Bundle leaves it, or as held here; none when the
  // reference names a version (see above).
  Future<fhir.DocumentReference?> note(String id, String? version) async {
    if (version != null) return null;
    final key = 'DocumentReference/$id';
    final r = bundled.containsKey(key)
        ? bundled[key]
        : await db.getResource(fhir.R4ResourceType.DocumentReference, id);
    return r is fhir.DocumentReference ? r : null;
  }

  String? subjectOf(fhir.DocumentReference n) =>
      _typedReference(n.subject?.reference?.valueString ?? '', 'Patient')?.id;

  if (provenance.target.isEmpty) {
    return '${only}Its target is the signed note.';
  }
  String? patient;
  for (final target in provenance.target) {
    final named = _typedReference(
      target.reference?.valueString ?? '',
      'DocumentReference',
    );
    final signed = named == null ? null : await note(named.id, named.version);
    final docStatus = signed?.docStatus?.valueString;
    if (signed == null ||
        (docStatus != 'final' && docStatus != 'amended') ||
        signed.status.valueString == 'entered-in-error' ||
        !(await _anyOwn(
          [...?signed.author, signed.authenticator],
          (r) => isOwn(r, held: true),
        ))) {
      return '${only}Its target is the signed note (DocumentReference, '
          'docStatus final or amended) whose author or authenticator is '
          'your own Practitioner.';
    }
    final about = subjectOf(signed);
    if (about == null || (patient != null && about != patient)) {
      return '${only}Its target notes are about one patient.';
    }
    patient = about;
  }
  final agents = provenance.agent;
  final agent = agents.length == 1 ? agents.single : null;
  if (agent == null ||
      agent.onBehalfOf != null ||
      !(agent.type?.coding ?? const <fhir.Coding>[]).any(
        (c) =>
            c.system?.valueString == _participantTypeSystem &&
            c.code?.valueString == 'author',
      ) ||
      !await isOwn(agent.who)) {
    return '${only}It names one agent: your own Practitioner, type author '
        '($_participantTypeSystem), acting for no one else.';
  }
  // R4B Provenance.signature.who: "The signer should match a
  // Provenance.agent" (profiles-resources.json); here, the one agent.
  for (final signature in provenance.signature ?? const <fhir.Signature>[]) {
    if (signature.onBehalfOf != null || !await isOwn(signature.who)) {
      return '${only}A signature on it is your own, for no one else.';
    }
  }
  final entities = provenance.entity ?? const <fhir.ProvenanceEntity>[];
  if (entities.isEmpty) {
    return '${only}It names the notes the text was copied from.';
  }
  for (final entity in entities) {
    final named = _typedReference(
      entity.what.reference?.valueString ?? '',
      'DocumentReference',
    );
    final source = named == null ? null : await note(named.id, named.version);
    if (entity.role.valueString != 'quotation' ||
        (entity.agent?.isNotEmpty ?? false) ||
        source == null ||
        subjectOf(source) != patient) {
      return '${only}Each source is a note (DocumentReference) about the '
          'same patient, role quotation, with no agents of its own.';
    }
  }
  return null;
}

/// Whether a note held here names Practitioner/[id] as an author or as
/// its signer: one held before this request, not one its own Bundle
/// makes new ([BundledRecords.makesNew]; a new person's first upload
/// carries their notes and their Practitioner together, and the notes
/// are written first).
Future<bool> _notesName(
  FhirAntDb db,
  String id,
  BundledRecords bundled,
) async {
  const page = 100;
  for (final parameter in ['author', 'authenticator']) {
    for (var offset = 0;; offset += page) {
      final found = await db.search(
        resourceType: fhir.R4ResourceType.DocumentReference,
        searchParameters: {
          parameter: ['Practitioner/$id'],
        },
        count: page,
        offset: offset,
        sort: ['_id'],
      );
      if (found.any(
        (n) => !bundled.makesNew('DocumentReference/${n.id?.valueString}'),
      )) {
        return true;
      }
      if (found.length < page) break;
    }
  }
  return false;
}

/// Whether [reference] names [principal]'s own Practitioner: one held
/// here that has always been theirs, or one this Bundle makes for them
/// that was never anyone's here (a new person's first upload carries both,
/// in either order; second review, 2026-12-27).
Future<bool> _isOwnPractitionerRef(
  Principal principal,
  FhirAntDb db,
  BundledRecords bundled,
  fhir.Reference? reference, {
  bool held = false,
}) async {
  final named = _typedReference(
    reference?.reference?.valueString ?? '',
    'Practitioner',
  );
  if (named == null || named.version != null) return false;
  final made = bundled['Practitioner/${named.id}'];
  final whole =
      await wholeHistoryIsOwn(principal, 'Practitioner', named.id, db);
  final person = principal.personId;
  final own = whole ??
      (made is fhir.Practitioner &&
          person != null &&
          _carriesAsOwn(made, person));
  if (!own) return false;
  // An identifier beside the reference is one that record carries: a
  // note named its writer's own record and, beside it, a colleague's
  // person id (review 2026-12-29). Source, verbatim from
  // ~/.fhir/packages/hl7.fhir.r4b.core#4.3.0/package/
  // StructureDefinition-Reference.json, element Reference.identifier,
  // comment: "When both an identifier and a literal reference are
  // provided, the literal reference is preferred. Applications processing
  // the resource are allowed - but not required - to check that the
  // identifier matches the literal reference". The display beside it is
  // free text and is not checked: a reader shows the name from the record.
  //
  // In what is being written ([held] false). A note held already is whose
  // its reference says: the staff record later dropped an identifier a
  // signed note had beside its signer, and the signer could no longer
  // amend, withdraw or resend it (review 2026-12-29).
  final beside = reference?.identifier;
  if (beside == null || held) return true;
  final record = made is fhir.Practitioner
      ? made
      : await db.getResource(fhir.R4ResourceType.Practitioner, named.id);
  return record is fhir.Practitioner &&
      (record.identifier ?? []).any(
        (i) =>
            i.system?.valueString == beside.system?.valueString &&
            i.value?.valueString == beside.value?.valueString &&
            i.value?.valueString != null,
      );
}

/// The extension that says why a note is in the state it is: HL7's
/// event-statusReason (hl7.fhir.uv.extensions.r4 5.4.1, status active,
/// context includes DocumentReference, valueCodeableConcept: "Captures the
/// reason for the current state of the resource"). An amended or retracted
/// note carries it with the reason typed in its text. HL7 EHR-S FM R2.1.1
/// RI.1.3.2#02: "The system SHALL provide the ability to tag a Record
/// Entry as an amendment, a correction of erroneous information and the
/// reason, or an augmentation to supplement content." (build.fhir.org
/// ehrsfm-ig, read 2026-12-28).
const noteReasonUrl =
    'http://hl7.org/fhir/StructureDefinition/event-statusReason';

/// Set, as a zone value, while this store writes what came down from the
/// level above (sync_job.dart): records that server already took. Who
/// wrote each version was checked there and is not known here; how a note
/// changes from one version to the next is checked here too
/// ([_noteRefusal], [deleteRefusal]): an administrator may point a sync at
/// any server (review 2026-12-28). A zone value, so no request can carry
/// it.
const Symbol syncDownZoneKey = #fhirant.syncDown;

bool get _writingSyncDown => Zone.current[syncDownZoneKey] == true;

/// How one write of a note by a sync is asked about (Grey 2026-12-30). A
/// sync settles two saves of one note made apart (sync/decide.dart) and
/// writes the one that lost into the history, then the one that stands
/// again. Asked as changes to whatever was current, those writes were
/// refused, and the phone that sent the second save was refused at every
/// sync after (measured 2026-12-30: 18 of 23 runs). So:
/// - a version someone saved is asked about as a change to the version it
///   was made from ([base]; null: from nothing), which is what its writer
///   saw and was allowed or not allowed to change;
/// - a write that is no one's save now is not asked about ([unjudged]):
///   what stood written again after a version that lost, or a version a
///   server below kept as history only and asked about there.
/// The sync puts one for each such Bundle entry on the request's context
/// ([syncNoteJudgeKey]), which only a request made in process carries;
/// the Bundle handler sets it as a zone value ([noteJudgeZoneKey]) around
/// that entry.
class NoteJudge {
  /// For a version saved as a change to [base]. [standsOver], when the
  /// version is to stand as the note here: the note held here that it
  /// replaces, which its sender must also be the writer of (review
  /// 2026-12-30: a person taken off a draft's authors named an older
  /// version as their base, and signed it).
  ///
  /// [heldUnseen]: [base] is the note held here, which the sender had not
  /// seen: the write is that note with the sender's withdrawal put on it
  /// (decide.dart).
  const NoteJudge.madeFrom(
    this.base, {
    this.standsOver,
    this.heldUnseen = false,
  })  : unjudged = false,
        fromServer = false,
        relayed = false;

  /// For the note as a server that keeps the rule itself leaves it, in
  /// place of [base], the note held here before: what every level asks
  /// of the level it copies ([_downRefusal]). How its own versions
  /// followed each other is not this server's to ask again (review
  /// 2026-12-30: two amendments giving the same reason, each one legal on
  /// the version its phone held, were refused on the cloud for good).
  const NoteJudge.relayed(this.base)
      : unjudged = false,
        heldUnseen = false,
        relayed = true,
        fromServer = true,
        standsOver = null;

  /// For a write that is no one's save now: history, or what stood.
  /// [fromServer]: one of another server's versions, sent up to this one.
  const NoteJudge.unjudged({this.fromServer = false})
      : base = null,
        heldUnseen = false,
        standsOver = null,
        relayed = false,
        unjudged = true;

  /// The version the write was made from; null for none.
  final Map<String, dynamic>? base;

  /// The note held where the write is to stand; null for none, or for a
  /// write kept as history.
  final Map<String, dynamic>? standsOver;

  /// Whether the write is another server's, asked only what a copy is.
  final bool relayed;

  /// Whether [base] is a note the sender had not seen (see
  /// [NoteJudge.madeFrom]).
  final bool heldUnseen;

  /// Whether this is how a server's version is asked about: honoured
  /// only for a caller that keeps records and passes them on
  /// ([_relaysRecords]); any other caller's write is asked about as a
  /// request of its own (review 2026-12-30: an app registered to send
  /// the access log, with a note scope, replaced a signed note).
  final bool fromServer;

  /// Whether the write is not asked about.
  final bool unjudged;
}

/// The request context key of a sync's [NoteJudge]s
/// (`Map<int, NoteJudge>`, by entry index), beside its
/// `syncWrittenHookKey`, without which it is not read.
const syncNoteJudgeKey = 'fhirant.sync.noteJudges';

/// The zone value holding the [NoteJudge] of the Bundle entry being
/// written. A zone value, so no request can carry it.
const Symbol noteJudgeZoneKey = #fhirant.noteJudge;

/// The [NoteJudge] of the entry being written, when a sync gave one.
NoteJudge? get _noteJudge => switch (Zone.current[noteJudgeZoneKey]) {
      final NoteJudge judge => judge,
      _ => null,
    };

/// [json] as a note; null for none, or one that does not read as one.
fhir.DocumentReference? _noteOf(Map<String, dynamic>? json) {
  if (json == null) return null;
  try {
    return fhir.DocumentReference.fromJson(json);
  } on Object {
    return null;
  }
}

/// The judge this write was given, when [principal] is one it is honoured
/// for ([NoteJudge.fromServer]).
NoteJudge? _noteJudgeFor(Principal principal) {
  final judge = _noteJudge;
  if (judge == null || !judge.fromServer || _relaysRecords(principal)) {
    return judge;
  }
  return null;
}

/// Why a server that keeps records may not leave [note] here in place of
/// [before], the note held before its versions were written; or null.
/// What a copy is asked ([_downRefusal]), and, since what was held here
/// is the note as it stood (no version of this server's own that lost):
/// a signed note stays its signer's, about the same patient and visit,
/// amended or marked entered in error; a note marked entered in error
/// changes in its labels only (review 2026-12-30: a ground server's
/// upload made a withdrawn note on the cloud signed again).
String? _relayedRefusal(
  fhir.DocumentReference? before,
  fhir.DocumentReference note,
) {
  final down = _downRefusal(before, note);
  if (down != null || before == null) return down;
  if (_isRetracted(before)) {
    return _sameApartFromLabels(before, note)
        ? null
        : 'A note marked entered in error is not changed again.';
  }
  if (_isSigned(before) && !_isRetracted(note)) {
    if (_sameApartFromLabels(before, note)) return null;
    if (note.docStatus?.valueString != 'amended' ||
        _signerKey(note) != _signerKey(before) ||
        _authorsKey(note) != _authorsKey(before) ||
        !_sameSubjectAndVisit(before, note)) {
      return 'A signed note is amended by its signer, or marked entered '
          'in error.';
    }
  }
  return null;
}

/// Why a sync may not write [note] here as it came down from the level
/// above, over [before], the note held here; or null. The
/// level above asked who wrote each version and how each changed the one
/// before it, and settled the saves made apart (sync/decide.dart). A
/// phone takes only the newest version, and a level above may itself be
/// overruled by the one above it, so a version that stood here can be
/// replaced by one that is no change to it (measured 2026-12-30: a phone
/// that missed an amendment was refused the withdrawal after it; review
/// 2026-12-30: a note signed at the ground server and signed otherwise on
/// the cloud comes down final over final). What is asked here is what
/// holds through all of that:
/// - the shape every note has here ([_noteShapeRefusal]), an amended or
///   withdrawn one with a reason;
/// - a note that stood signed or withdrawn here does not come down a
///   draft (sync/decide.dart: nothing unsigned stands over one), nor
///   deleted ([deleteRefusal]). (A note withdrawn here can come down
///   signed: a co-author's withdrawal of the draft, made on this phone,
///   that lost above to its signing.)
/// Asked of the note as the level above leaves it, against the note held
/// before; the versions between are history ([NoteJudge.unjudged]).
/// An administrator may point a sync at any server (review 2026-12-28),
/// so this is asked of every level above.
String? _downRefusal(
  fhir.DocumentReference? before,
  fhir.DocumentReference note,
) {
  final shape = _noteShapeRefusal(note);
  if (shape != null) return shape;
  final retracting = _isRetracted(note);
  if ((retracting || note.docStatus?.valueString == 'amended') &&
      _noteReason(note) == null) {
    return 'An amended note, or one marked entered in error, says why '
        '($noteReasonUrl, one).';
  }
  if (before != null &&
      (_isSigned(before) || _isRetracted(before)) &&
      !_isSigned(note) &&
      !retracting) {
    return 'A signed note does not become a draft again.';
  }
  return null;
}

/// Why [principal] may not store [note], or null (Grey 2026-12-28: notes
/// are changed only by the person who wrote them). Sources read
/// 2026-12-28: AHIMA, Amendments in the Electronic Health Record Toolkit
/// (2012): "lock a record from any further editing once the final
/// signature has been applied"; "any amendments [to] the content of the
/// health record must be approved by the provider"; one department (health
/// information management) unlocks and retracts; "never allow for total
/// elimination of information". VA Text Integration Utilities manual
/// (April 2024) p. 74: "Signed notes may not be edited even if there is a
/// business rule allowing them to be." HL7 EHR-S FM R2.1.1 RI.1.1.2:
/// "maintain the original and all previously amended versions ... without
/// alteration". CMS Program Integrity Manual 3.3.2.5: "The date and author
/// of any amendment ... should be identifiable".
///
/// Compared with the note as it last stood here, never with the one sent,
/// so no one names themselves its author by sending it:
/// - a new note is the caller's own (their Practitioner among its
///   authors, and the signer when signed), an administrator's too, and
///   not under the id of a deleted draft someone else wrote; another
///   person's note comes in by a sync or a restore;
/// - a signed note names its signer (authenticator) and holds its words
///   in itself (attachment.data), whoever sends it;
/// - a draft (docStatus preliminary or none) is changed only by one of
///   its authors, an administrator not excepted;
/// - a signed note (final or amended) is changed only by its signer (the
///   authenticator), only as an amendment: docStatus amended, status
///   current, the same signer, authors, patient and visit, and a reason
///   ([noteReasonUrl]);
/// - the signer, or an administrator (who stands for health information
///   management here), may mark it entered in error: status and docStatus
///   both entered-in-error (R4B: status is the modifier, "the codes that
///   mark the document or reference as not currently valid"; docStatus
///   entered-in-error "marks that the entire series should not be
///   considered as valid"), with a reason, its content otherwise word for
///   word;
/// - a note marked entered in error is not changed again, its tags and
///   security labels aside;
/// - tags and security labels alone are changed by the note's writer or
///   an administrator;
/// - a note says it replaces another (relatesTo) only for a draft its own
///   author wrote;
/// - what is held is sent again unchanged only by its writer.
/// Deletes: [deleteRefusal].
Future<String?> _noteRefusal(
  Principal principal,
  fhir.DocumentReference note,
  FhirAntDb db,
  BundledRecords bundled, {
  required bool creating,
}) async {
  // A copy of what another server took: a server relaying the records it
  // keeps, or the level above's coming down. Who wrote it is not checked
  // here; how it changes is.
  // So is a record on a server with authentication off (a test server,
  // CLI options.dart): nobody is signed in to be its writer.
  final copied = _writingSyncDown ||
      _relaysRecords(principal) ||
      principal.authenticationOff;
  // The administrator role, not any system scope: an app granted
  // `system/*.cruds` withdrew anyone's signed note (review 2026-12-29).
  final admin = principal.role == 'admin' && !principal.authenticationOff;
  final id = note.id?.valueString;
  // The current version, as this Bundle has left it so far. A note
  // deleted since is written again as a new one: the same content sent
  // again is not the held record sent again (review 2026-12-28: a deleted
  // draft came back for someone who did not write it). Not the newest in
  // history: a history row is not what stands (review 2026-12-28: a
  // restored row dated later stood in for a signed note).
  final live = creating || id == null
      ? null
      : await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  // A sync's write: not asked about, or asked about as a change to the
  // version it was made from ([NoteJudge]).
  final judge = _noteJudgeFor(principal);
  if (judge != null && judge.unjudged) return null;
  final madeFrom = judge != null
      ? _noteOf(judge.base)
      : live is fhir.DocumentReference
          ? live
          : null;
  if (judge != null && judge.relayed) return _relayedRefusal(madeFrom, note);
  if (_writingSyncDown) return _downRefusal(madeFrom, note);
  // A sync's version that is to stand over a signed note held here, and
  // was not made from a signed note (made from the draft, or sent with
  // nothing it was made from), is asked about as a change to the note as
  // it stands: an amendment or a withdrawal of that note, by its signer,
  // with a reason of its own (review 2026-12-30: sent with no base, an
  // amendment gave the reason the note gave already, and a withdrawal put
  // other words on it).
  final standing = _noteOf(judge?.standsOver);
  final before = standing != null &&
          _isSigned(standing) &&
          (madeFrom == null || !_isSigned(madeFrom))
      ? standing
      : madeFrom;

  // [held]: the references of a note held already, or of another note
  // than the one being written ([_isOwnPractitionerRef]).
  Future<bool> anyOwn(
    List<fhir.Reference?> refs, {
    bool held = false,
  }) async {
    for (final r in refs) {
      if (r != null &&
          await _isOwnPractitionerRef(principal, db, bundled, r, held: held)) {
        return true;
      }
    }
    return false;
  }

  // The signer is the authenticator alone. An author list stood in for
  // it when a signed note named none, so a person made a colleague its
  // signer by listing them as an author (review 2026-12-28).
  Future<bool> signerIsOwn(fhir.DocumentReference d, {bool held = false}) =>
      anyOwn([d.authenticator], held: held);

  // The writer of a note as it stands: a signed or withdrawn note's
  // signer, a draft's author.
  // A withdrawn note's: its signer when it was ever signed here, else
  // its author, whoever the draft named to sign it (review 2026-12-29:
  // an administrator withdrew a draft naming a colleague as
  // authenticator, and the colleague was then its writer). One that came
  // in withdrawn, with no earlier version here, is its signer's when it
  // names one.
  Future<bool> writerIsOwn(fhir.DocumentReference d) async {
    if (_isSigned(d)) return signerIsOwn(d, held: true);
    if (!_isRetracted(d)) return anyOwn([...?d.author], held: true);
    final noteId = d.id?.valueString;
    final versions = noteId == null
        ? const <HistoryEntry>[]
        : await db.getHistory(fhir.R4ResourceType.DocumentReference, noteId);
    // Not a version kept as history only (fhirant_db `localSentCopyUrl`):
    // a save that lost to this note was never the note (review
    // 2026-12-30).
    final earlier = [
      for (final v in versions)
        if (v.resource case final fhir.DocumentReference r
            when !_isRetracted(r) && !isSentCopy(r.toJson()))
          r,
    ];
    final wasSigned =
        earlier.isEmpty ? d.authenticator != null : earlier.any(_isSigned);
    return wasSigned
        ? signerIsOwn(d, held: true)
        : anyOwn([...?d.author], held: true);
  }

  // A note that stands as signed by someone: signed, or withdrawn with a
  // signer named. A withdrawn note's signer is its writer ([writerIsOwn]),
  // so one written new, or a draft withdrawn, names no colleague there
  // (review 2026-12-29).
  bool namesASigner(fhir.DocumentReference d) =>
      _isSigned(d) || (_isRetracted(d) && d.authenticator != null);

  // Why this note may not become signed: another note held here says it
  // replaces it. A signed note is amended in place and never replaced,
  // and the link was made while it was a draft, by a co-author (review
  // 2026-12-29). The other note is deleted, or loses the link, first.
  Future<String?> replacedRefusal() async {
    if (id == null || creating) return null;
    const page = 100;
    for (var offset = 0;; offset += page) {
      final found = await db.search(
        resourceType: fhir.R4ResourceType.DocumentReference,
        searchParameters: {
          'relatesto': ['DocumentReference/$id'],
        },
        count: page,
        offset: offset,
        sort: ['_id'],
      );
      for (final held in found) {
        final key = 'DocumentReference/${held.id?.valueString}';
        if (held.id?.valueString == id) continue;
        // As this Bundle leaves it, when it writes it: a link it drops
        // is gone. A target the Bundle's copy does not name plainly (a
        // search the Bundle resolves later, to this note or any other)
        // counts as this one (review 2026-12-29: the replacing note went
        // again in the transaction naming the draft by a search).
        final other = bundled.containsKey(key) ? bundled[key] : held;
        if (other is! fhir.DocumentReference) continue;
        final replaces = (other.relatesTo ?? []).any((r) {
          if (r.code.valueString != 'replaces') return false;
          final target = _typedReference(
            r.target.reference?.valueString ?? '',
            'DocumentReference',
          );
          return target == null || target.id == id;
        });
        if (replaces) {
          return 'Another note ($key) says it replaces this draft; a '
              'signed note is not replaced. That note is deleted, or its '
              'link removed, before this one is signed.';
        }
      }
      if (found.length < page) break;
    }
    return null;
  }

  // What is held, sent again: a retry. It still writes a version, so it
  // is the writer's or a copy's to send; anyone else's added a version in
  // their own name to a colleague's signed note (review 2026-12-28).
  if (before != null && _sameContent(before, note)) {
    if (copied || await writerIsOwn(before)) return null;
    return 'A note is sent again unchanged only by its writer.';
  }

  // What a note must look like whoever sends it, a copy of another
  // server's included.
  final retracting = _isRetracted(note);
  final shape = _noteShapeRefusal(note);
  if (shape != null) return shape;
  // A version a sync means to stand over the note held here: its sender
  // is that note's writer too, or an administrator withdrawing it
  // ([NoteJudge.standsOver]).
  // Asked here only when that is another version than the one it was
  // made from, which the checks below ask about.
  final over = copied ? null : _noteOf(judge?.standsOver);
  if (over != null && (before == null || !over.equalsDeep(before))) {
    if (!(admin && retracting) && !await writerIsOwn(over)) {
      return 'A note is changed only by its writer, as the note stands '
          'here now.';
    }
  }
  // A withdrawal put on a note its sender had not seen gives its own
  // reason, whatever reason that note gives: the sender did not repeat
  // it (review 2026-12-30: a withdrawal giving the reason an amendment
  // made on another phone gave was refused at every sync). The
  // withdrawal as sent is asked about against the version it was made
  // from.
  final unseen = judge?.heldUnseen ?? false;
  final reasonMissing =
      (retracting || note.docStatus?.valueString == 'amended') &&
          !_hasNewNoteReason(note, retracting && unseen ? null : before);
  const reason = ' with a reason of its own ($noteReasonUrl, one, its '
      'text not the reason the note gave before).';

  // A note that says it replaces another (relatesTo.code replaces) hides
  // that one in a reader that follows the link. A signed note is amended
  // in place and never replaced; a draft is replaced by its own author.
  // Not asked of a copy (fifth review, 2026-12-29, finding 6, left so on
  // purpose): every server of ours asks it of the person who wrote the
  // link, and a copy's versions are written one by one, so an earlier
  // version that replaced a draft signed since would be refused here for
  // good, with nothing its writer could change.
  if (!copied) {
    for (final r in note.relatesTo ?? <fhir.DocumentReferenceRelatesTo>[]) {
      if (r.code.valueString != 'replaces') continue;
      final target = _typedReference(
        r.target.reference?.valueString ?? '',
        'DocumentReference',
      );
      // Named the one way this server reads: DocumentReference/<id>. A
      // full URL, a trailing slash or an identifier named a held note
      // without being read as one (review 2026-12-28).
      if (target == null || target.version != null) {
        return 'A note names the one it replaces as DocumentReference/<id>.';
      }
      // Itself, under the id it is stored at: a POST is stored under a
      // new id, whatever id its body carries.
      if (!creating && target.id == id) continue;
      final other = bundled.containsKey('DocumentReference/${target.id}')
          ? bundled['DocumentReference/${target.id}']
          : await db.getResource(
              fhir.R4ResourceType.DocumentReference,
              target.id,
            );
      if (other is! fhir.DocumentReference) continue;
      if (_isSigned(other) || _isRetracted(other)) {
        return 'A signed note is amended in place; another note does not '
            'replace it.';
      }
      if (!await anyOwn([...?other.author], held: true)) {
        return 'A note replaces only a draft its own author wrote.';
      }
    }
  }

  // The id of a deleted draft is taken again only by that draft's
  // author: the new note sits on top of the draft's versions in its
  // history (review 2026-12-28).
  Future<String?> deletedDraftRefusal() async {
    if (creating || id == null) return null;
    for (final v in await db.getHistory(
      fhir.R4ResourceType.DocumentReference,
      id,
    )) {
      final was = v.resource;
      if (was is! fhir.DocumentReference) continue;
      // As it stood, not a save that lost to it (review 2026-12-30).
      if (isSentCopy(was.toJson())) continue;
      if (!await anyOwn([...?was.author], held: true)) {
        return 'The id of a deleted draft note is used again only by '
            "that draft's author.";
      }
      break;
    }
    return null;
  }

  // A sync's version made from a version of a note deleted here since
  // (review 2026-12-30: an author taken off a draft, then deleted, signed
  // it from the version that still named him).
  if (before != null && judge != null && live == null && !copied) {
    final taken = await deletedDraftRefusal();
    if (taken != null) return taken;
  }
  if (before == null) {
    if (reasonMissing) {
      return 'An amended note, or one marked entered in error, says why,'
          '$reason';
    }
    if (copied) return null;
    final taken = await deletedDraftRefusal();
    if (taken != null) return taken;
    // An administrator too: another person's note comes in by a sync or
    // a restore, never written in their name by someone else (review
    // 2026-12-28: an administrator made a new signed note naming any
    // clinician as its signer).
    if (!await anyOwn([...?note.author])) {
      return 'A person writes only their own notes: their own Practitioner '
          'is among its authors.';
    }
    if (namesASigner(note) && !await signerIsOwn(note)) {
      return 'A person signs only as themselves: the authenticator of a '
          'signed note is their own Practitioner.';
    }
    if (_isSigned(note)) return replacedRefusal();
    return null;
  }
  // Tags, security labels and profiles only: infrastructure, not what the
  // note says. R4B Meta.tag and Meta.security (StructureDefinition-Meta,
  // hl7.fhir.r4b.core 4.3.0, read 2026-12-28): "The tags can be updated
  // without changing the stated version of the resource"; "The security
  // labels can be updated without changing the stated version of the
  // resource". Its writer (a signed note's signer, a draft's author) or an
  // administrator changes them ($meta-add, $meta-delete), without an
  // amendment, on a note marked entered in error too: who may see a note
  // can still need changing after it is withdrawn.
  if (_sameApartFromLabels(before, note)) {
    if (admin || copied) return null;
    if (await writerIsOwn(before)) return null;
    return 'The tags and security labels of a note are changed only by '
        'its writer or an administrator.';
  }
  if (_isRetracted(before)) {
    return 'A note marked entered in error is not changed again.';
  }
  if (!_isSigned(before)) {
    // An administrator marks a draft entered in error, as a signed note;
    // its words are not an administrator's to change (review 2026-12-28:
    // one rewrote a colleague's draft and signed it in their name).
    // Someone else's draft: their own they change as its author, below
    // (review 2026-12-29).
    if (admin && retracting && !await anyOwn([...?before.author], held: true)) {
      if (reasonMissing) {
        return 'A note marked entered in error says why,$reason';
      }
      if (!_sameApartFromStatus(before, note)) {
        return 'Marking a note entered in error changes only its status, '
            'docStatus and reason.';
      }
      return null;
    }
    if (!copied) {
      if (!await anyOwn([...?before.author], held: true) ||
          !await anyOwn([...?note.author])) {
        return 'A draft note is changed only by its author.';
      }
      if (namesASigner(note) && !await signerIsOwn(note)) {
        return 'A person signs only as themselves: the authenticator of a '
            'signed note is their own Practitioner.';
      }
      if (_isSigned(note)) {
        final replaced = await replacedRefusal();
        if (replaced != null) return replaced;
      }
    }
    if (reasonMissing) {
      return 'An amended note, or one marked entered in error, says why,'
          '$reason';
    }
    return null;
  }
  // Signed.
  if (retracting) {
    if (!admin && !copied && !await signerIsOwn(before, held: true)) {
      return 'A signed note is marked entered in error only by its signer '
          'or an administrator.';
    }
    if (reasonMissing) {
      return 'A note marked entered in error says why,$reason';
    }
    if (!_sameApartFromStatus(before, note)) {
      return 'Marking a note entered in error changes only its status, '
          'docStatus and reason; its words stay as signed.';
    }
    return null;
  }
  // An administrator who signed it amends it as its signer (review
  // 2026-12-29: one could write and sign a note and not correct it).
  if (!copied && !await signerIsOwn(before, held: true)) {
    return 'A signed note is changed only by its signer, as an amendment; '
        'an administrator may mark it entered in error.';
  }
  if (note.docStatus?.valueString != 'amended' ||
      note.status.valueString != 'current') {
    return 'A change to a signed note is an amendment: docStatus amended, '
        'status current.';
  }
  if (_signerKey(note) != _signerKey(before) ||
      _authorsKey(note) != _authorsKey(before)) {
    return 'An amended note keeps its signer and its authors; who amended '
        'it is kept with the version.';
  }
  if (!_sameSubjectAndVisit(before, note)) {
    return 'An amended note stays about the same patient and visit; a note '
        'on the wrong patient is marked entered in error and written '
        'again.';
  }
  if (reasonMissing) return 'An amended note says why,$reason';
  return null;
}

/// Why [principal] may not delete [type]/[id], or null. A signed note
/// (docStatus final, amended or entered-in-error, or status
/// entered-in-error) is never deleted, by anyone, a server sending up the
/// records it keeps or a sync writing what came down included: it is
/// marked entered in error instead (AHIMA
/// 2012 toolkit: "It is recommended that system functionality never allow
/// for total elimination of information"; "Many EHRs do not allow for a
/// total deletion of information, but rather use the retraction method").
/// A draft is deleted by one of its authors, or as a copy of what another
/// server took; an administrator marks one entered in error instead
/// ([_noteRefusal]; review 2026-12-28: the rule gives an administrator
/// that and no more).
Future<String?> deleteRefusal(
  Principal? principal,
  String type,
  String id,
  FhirAntDb db,
) async {
  if (principal == null || type != 'DocumentReference') return null;
  const never = 'A signed note is never deleted; its signer marks it '
      'entered in error instead.';
  final judge = _noteJudgeFor(principal);
  // The last of a sync's versions of a note that stood signed before
  // them, whatever they left it as (review 2026-12-30: two deletes sent
  // together, the first as history, left a signed note deleted).
  if (judge != null && !judge.unjudged) {
    final from = _noteOf(judge.base);
    if (from != null && (_isSigned(from) || _isRetracted(from))) return never;
  }
  final live = await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  if (live is! fhir.DocumentReference) return null;
  // A sync's write ([NoteJudge]): a delete in the history of a note, or
  // what stood deleted written again after a version that lost, is no
  // one's delete now (review 2026-12-30: the cloud's own delete, which a
  // signed note had beaten there, came down in its history and was
  // refused at the ground server for good).
  if (judge != null && judge.unjudged) return null;
  // By anyone, a copy of another server's included: none deletes one.
  if (_isSigned(live) || _isRetracted(live)) return never;
  // A delete someone saved is a delete of the version it was made from,
  // and of the note held here.
  final held = judge == null ? live : _noteOf(judge.base);
  if (held != null && (_isSigned(held) || _isRetracted(held))) return never;
  if (_relaysRecords(principal) ||
      _writingSyncDown ||
      principal.authenticationOff) {
    return null;
  }
  Future<bool> authorOf(fhir.DocumentReference d) async {
    for (final r in [...?d.author]) {
      if (await _isOwnPractitionerRef(
        principal,
        db,
        BundledRecords.none,
        r,
        held: true,
      )) {
        return true;
      }
    }
    return false;
  }

  if ((held == null || await authorOf(held)) && await authorOf(live)) {
    return null;
  }
  return 'A draft note is deleted only by its author.';
}

/// Why a restore may not write [resource], or null. A note already held,
/// a draft included, is not overwritten with other content: only its
/// writer changes it, a signed one by an amendment with a reason (Grey
/// 2026-12-28; review 2026-12-28: a restore, an administrator's act,
/// rewrote a colleague's draft). HL7 EHR-S FM R2.1.1 RI.1.1.2#02
/// (build.fhir.org ehrsfm-ig, read 2026-12-28, verbatim): "The system
/// SHALL maintain the original and all previously amended versions of the
/// Record Entry, retaining each version instance without alteration." One
/// held with the same content is not written again
/// ([restoreAlreadyHeld]). A note not held comes in only in the shape
/// every note has here ([_noteShapeRefusal]), an amended or withdrawn one
/// with its reason (review 2026-12-28: a restore stored a signed note
/// with no signer and an amended one with no reason).
Future<String?> restoreRefusal(fhir.Resource resource, FhirAntDb db) async {
  final staffId = staffRecordIdRefusal(resource, creating: false);
  if (staffId != null) return staffId;
  if (resource is! fhir.DocumentReference) return null;
  final shape = _restoredNoteShapeRefusal(resource);
  if (shape != null) return shape;
  final id = resource.id?.valueString;
  if (id == null) return null;
  final held = await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  if (held is! fhir.DocumentReference) return null;
  if (_sameContent(held, resource)) return null;
  return 'A note held here is not overwritten by a restore; its writer '
      'changes it.';
}

/// [_noteShapeRefusal], and the reason an amended or withdrawn note
/// carries.
String? _restoredNoteShapeRefusal(fhir.DocumentReference note) {
  final shape = _noteShapeRefusal(note);
  if (shape != null) return shape;
  if ((_isRetracted(note) || note.docStatus?.valueString == 'amended') &&
      _noteReason(note) == null) {
    return 'An amended note, or one marked entered in error, says why '
        '($noteReasonUrl).';
  }
  return null;
}

/// Whether [resource] is a note held here with the same content: a
/// restore leaves it as it is and writes nothing, where writing it again
/// added a version to it (review 2026-12-28).
Future<bool> restoreAlreadyHeld(fhir.Resource resource, FhirAntDb db) async {
  if (resource is! fhir.DocumentReference) return false;
  final id = resource.id?.valueString;
  if (id == null) return false;
  final held = await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  return held is fhir.DocumentReference && _sameContent(held, resource);
}

/// Why a restore may not add [resource], a past version from a backup's
/// history, or null. A note held here, a draft included, keeps the
/// versions it has: a version from elsewhere is not added to it
/// (RI.1.1.2#02, as [restoreRefusal]; review 2026-12-28: a backup's later
/// versions of a held draft, one of them signed, were added above it).
/// One it holds already is not written again
/// ([restoreVersionAlreadyHeld]). A version of a note not held comes in
/// only in the shape every note has here.
Future<String?> restoreHistoryRefusal(
  fhir.Resource resource,
  FhirAntDb db,
) async {
  final staffId = staffRecordIdRefusal(resource, creating: false);
  if (staffId != null) return staffId;
  if (resource is! fhir.DocumentReference) return null;
  final shape = _restoredNoteShapeRefusal(resource);
  if (shape != null) return shape;
  final id = resource.id?.valueString;
  if (id == null) return null;
  final held = await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  if (held is! fhir.DocumentReference) return null;
  return 'A note held here keeps the versions it has; a past version from '
      'a backup is not added to it.';
}

/// Whether [resource], a past version from a backup's history, is a
/// version a note held here has already: the same content under the same
/// version id. A restore leaves it and writes nothing; written, it was
/// listed twice in the note's history (review 2026-12-28).
Future<bool> restoreVersionAlreadyHeld(
  fhir.Resource resource,
  FhirAntDb db,
) async {
  if (resource is! fhir.DocumentReference) return false;
  final id = resource.id?.valueString;
  if (id == null) return false;
  final held = await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  if (held is! fhir.DocumentReference) return false;
  final version = resource.meta?.versionId?.valueString;
  for (final v in await db.getHistory(
    fhir.R4ResourceType.DocumentReference,
    id,
  )) {
    if (v.versionId == version &&
        v.resource != null &&
        _sameContent(v.resource!, resource)) {
      return true;
    }
  }
  return false;
}

/// Whether a restore may add a delete of [type]/[id] from a backup's
/// history: never to a note held here, a draft included ([deleteRefusal];
/// review 2026-12-28: a backup's delete was added to the history of a
/// draft that stayed, and sat between its versions once it was signed).
Future<bool> restoreTombstoneAllowed(
  String type,
  String id,
  FhirAntDb db,
) async {
  if (type != 'DocumentReference') return true;
  final held = await db.getResource(fhir.R4ResourceType.DocumentReference, id);
  return held is! fhir.DocumentReference;
}

/// How [json] stands, for a sync settling two saves of one note
/// (sync/decide.dart): 2 a note withdrawn (status or docStatus
/// entered-in-error, [_isRetracted]), 1 a signed one (docStatus final or
/// amended, [_isSigned]), 0 a draft, a delete, or no note at all.
int noteStanding(Map<String, dynamic>? json) {
  if (json == null || json['resourceType'] != 'DocumentReference') return 0;
  if (json['status'] == 'entered-in-error' ||
      json['docStatus'] == 'entered-in-error') {
    return 2;
  }
  return json['docStatus'] == 'final' || json['docStatus'] == 'amended' ? 1 : 0;
}

/// [held], a signed note, marked entered in error as [withdrawal] marks
/// its own: [held] with the status, docStatus and reason
/// ([noteReasonUrl]) of [withdrawal].
Map<String, dynamic> noteWithdrawnAs(
  Map<String, dynamic> held,
  Map<String, dynamic> withdrawal,
) {
  List<Object?> extensions(Map<String, dynamic> json, {required bool reason}) =>
      [
        if (json['extension'] case final List<Object?> all)
          for (final e in all)
            if ((e is Map && e['url'] == noteReasonUrl) == reason) e,
      ];
  final extension = [
    ...extensions(withdrawal, reason: true),
    ...extensions(held, reason: false),
  ];
  return {
    for (final e in held.entries)
      if (e.key != 'extension') e.key: e.value,
    if (extension.isNotEmpty) 'extension': extension,
    'status': withdrawal['status'],
    'docStatus': withdrawal['docStatus'],
  };
}

/// Whether [note] names the signer [held] names, the same way
/// ([_signerKey]), and [held] names one.
bool noteSameSigner(Map<String, dynamic> held, Map<String, dynamic> note) {
  try {
    final a = fhir.DocumentReference.fromJson(held);
    final b = fhir.DocumentReference.fromJson(note);
    return _signerKey(a) == _signerKey(b);
  } on Object {
    return false;
  }
}

/// Whether [note] has the shape of an amendment of the signed note
/// [held], as [_noteRefusal] asks it of one: docStatus amended, status
/// current, the same signer, authors, patient and visit, and a reason.
/// Not that the reason differs from [held]'s: that is asked of the
/// version the amendment was made from, which its writer saw.
bool noteAmends(Map<String, dynamic> held, Map<String, dynamic> note) {
  try {
    final a = fhir.DocumentReference.fromJson(held);
    final b = fhir.DocumentReference.fromJson(note);
    return b.docStatus?.valueString == 'amended' &&
        b.status.valueString == 'current' &&
        a.authenticator != null &&
        _signerKey(a) == _signerKey(b) &&
        _authorsKey(a) == _authorsKey(b) &&
        _sameSubjectAndVisit(a, b) &&
        _noteReason(b) != null;
  } on Object {
    return false;
  }
}

/// The whole subject, not its reference alone: a subject given by
/// identifier moved a note to another patient (review 2026-12-28). The
/// visit and the patient details recorded with it too.
bool _sameSubjectAndVisit(fhir.DocumentReference a, fhir.DocumentReference b) =>
    _jsonOf(a.subject) == _jsonOf(b.subject) &&
    _jsonOf(a.context?.sourcePatientInfo) ==
        _jsonOf(b.context?.sourcePatientInfo) &&
    _encountersKey(a) == _encountersKey(b);

bool _isSigned(fhir.DocumentReference d) {
  final s = d.docStatus?.valueString;
  return s == 'final' || s == 'amended';
}

bool _isRetracted(fhir.DocumentReference d) =>
    d.status.valueString == 'entered-in-error' ||
    d.docStatus?.valueString == 'entered-in-error';

bool _isFullyRetracted(fhir.DocumentReference d) =>
    d.status.valueString == 'entered-in-error' &&
    d.docStatus?.valueString == 'entered-in-error';

/// The reason [d] gives ([noteReasonUrl], its text), or null when it
/// gives none, a blank one, or more than one (the extension is 0..1).
String? _noteReason(fhir.DocumentReference? d) {
  final extensions = d?.toJson()['extension'];
  if (extensions is! List) return null;
  final reasons = [
    for (final e in extensions)
      if (e is Map && e['url'] == noteReasonUrl) e,
  ];
  if (reasons.length != 1) return null;
  final text = (reasons.single['valueCodeableConcept'] as Map?)?['text'];
  return text is String && text.trim().isNotEmpty ? text.trim() : null;
}

/// Whether [note] gives a reason of its own: one, not blank, and not the
/// reason [before] gave. An editor that copies the stored note keeps its
/// reason, so a later change would pass on the old one (Scarab security's
/// review, 2026-12-28); the cost is that the same reason cannot be given
/// twice in a row.
bool _hasNewNoteReason(
  fhir.DocumentReference note,
  fhir.DocumentReference? before,
) {
  final reason = _noteReason(note);
  return reason != null && reason != _noteReason(before);
}

/// The signer as the note names them: the whole authenticator, its
/// display and identifier with its reference ('' when it names none). The
/// reference alone let an amendment show a colleague's name and person id
/// beside the signer's reference (review 2026-12-28).
String _signerKey(fhir.DocumentReference d) => _jsonOf(d.authenticator);

/// Why [note] is not a note this server stores, whoever sends it and
/// however it arrives (a request, a sync, a restore), or null: a note
/// marked entered in error is marked in both status and docStatus; a
/// signed note names its signer and holds its words in itself.
String? _noteShapeRefusal(fhir.DocumentReference note) {
  if (_isRetracted(note) && !_isFullyRetracted(note)) {
    return 'A note marked entered in error has status and docStatus both '
        'entered-in-error.';
  }
  if (_isSigned(note)) {
    final signer = note.authenticator?.reference?.valueString;
    if (signer == null || signer.isEmpty) {
      return 'A signed note names its signer: its authenticator.';
    }
    if (!_wordsAreInline(note)) {
      return 'A signed note holds its words (content.attachment.data); it '
          'does not point to them (content.attachment.url), where they '
          'could change without the note changing.';
    }
  }
  return null;
}

/// Whether every piece of [d]'s content is held in the note itself
/// (attachment.data) and none is pointed to (attachment.url). Words held
/// elsewhere, a Binary for one, change without the note changing.
/// The data has a value: an element with only an extension (a
/// data-absent-reason, say) holds no words (review 2026-12-28).
bool _wordsAreInline(fhir.DocumentReference d) =>
    d.content.isNotEmpty &&
    d.content.every(
      (c) =>
          (c.attachment.data?.valueString?.isNotEmpty ?? false) &&
          c.attachment.url == null,
    );

/// [x] as canonical JSON text, '' for none: equal exactly when every
/// element is.
String _jsonOf(fhir.FhirBase? x) =>
    x == null ? '' : jsonEncode(_canonical(x.toJson()));

/// The visits [d] was written in (context.encounter), in any order.
String _encountersKey(fhir.DocumentReference d) => ([
      for (final e in d.context?.encounter ?? <fhir.Reference>[]) _jsonOf(e),
    ]..sort())
        .join('|');

/// [d]'s authors, in any order, each as written.
String _authorsKey(fhir.DocumentReference d) => ([
      for (final a in d.author ?? <fhir.Reference>[]) jsonEncode(a.toJson()),
    ]..sort())
        .join('|');

/// [_sameContent], leaving out meta.tag and meta.security: the two the
/// specification says "can be updated without changing the stated version
/// of the resource" (R4B Meta.tag, Meta.security). It says no such thing
/// of meta.profile, a claim about what the note conforms to: on a signed
/// note that is an amendment (review 2026-12-28).
bool _sameApartFromLabels(fhir.Resource a, fhir.Resource b) {
  fhir.Resource strip(fhir.Resource r) {
    final json = r.toJson();
    final meta = json['meta'];
    if (meta is Map) {
      json['meta'] = Map<String, dynamic>.of(meta.cast<String, dynamic>())
        ..remove('tag')
        ..remove('security');
    }
    return fhir.Resource.fromJson(json);
  }

  return _sameContent(strip(a), strip(b));
}

/// [_sameContent], leaving out status, docStatus and [noteReasonUrl] too,
/// and the tags and security labels ([_sameApartFromLabels]): a body that
/// did not repeat a note's labels was refused as changing its words
/// (review 2026-12-29).
bool _sameApartFromStatus(fhir.DocumentReference a, fhir.DocumentReference b) {
  fhir.Resource strip(fhir.DocumentReference d) {
    final json = d.toJson()
      ..remove('status')
      ..remove('docStatus');
    final meta = json['meta'];
    if (meta is Map) {
      json['meta'] = Map<String, dynamic>.of(meta.cast<String, dynamic>())
        ..remove('tag')
        ..remove('security');
    }
    final extensions = json['extension'];
    if (extensions is List) {
      final rest = [
        for (final e in extensions)
          if (!(e is Map && e['url'] == noteReasonUrl)) e,
      ];
      if (rest.isEmpty) {
        json.remove('extension');
      } else {
        json['extension'] = rest;
      }
    }
    // status is required; one value for both sides.
    json['status'] = 'current';
    return fhir.DocumentReference.fromJson(json);
  }

  return _sameContent(strip(a), strip(b));
}

Future<bool> _anyOwn(
  List<fhir.Reference?> references,
  Future<bool> Function(fhir.Reference?) isOwn,
) async {
  for (final r in references) {
    if (r != null && await isOwn(r)) return true;
  }
  return false;
}

/// The id and version a relative reference to a [type] on this server
/// names, `[type]/[id]` or `[type]/[id]/_history/[vid]`; null for anything
/// else. R4B references.html: an absolute URL "resolves to the location
/// where the resource is found", another server for all this one knows,
/// so only a relative reference names a record held here (a base before
/// it was taken as local: review of the copied-from change, 2026-12-27).
({String id, String? version})? _typedReference(
  String reference,
  String type,
) {
  final parts = reference.split('/');
  if (parts.first != type || parts.length < 2 || parts[1].isEmpty) {
    return null;
  }
  if (parts.length == 2) return (id: parts[1], version: null);
  if (parts.length == 4 && parts[2] == '_history' && parts[3].isNotEmpty) {
    return (id: parts[1], version: parts[3]);
  }
  return null;
}

/// Whether [a] and [b] hold the same content, leaving out what the server
/// writes: meta.versionId, meta.lastUpdated and the local-save extensions
/// (local_save.dart). Everything else counts, meta.source, a label or tag
/// ($meta-add) and any other extension included (second review,
/// 2026-12-27: source and other extensions were left out, so a change to
/// them passed).
bool _sameContent(fhir.Resource a, fhir.Resource b) {
  Object? content(fhir.Resource r) {
    final json = withoutLocalSave(r.toJson());
    final meta = json['meta'];
    if (meta is Map) {
      final rest = Map<String, dynamic>.of(meta.cast<String, dynamic>())
        ..remove('versionId')
        ..remove('lastUpdated');
      if (rest.isEmpty) {
        json.remove('meta');
      } else {
        json['meta'] = rest;
      }
    }
    return _canonical(json);
  }

  return jsonEncode(content(a)) == jsonEncode(content(b));
}

/// Each of [patient]'s links, whole, as canonical JSON: every element and
/// extension a link holds counts (other.reference or other.identifier,
/// type, modifierExtension).
List<String> _linksOf(fhir.Patient patient) => [
      for (final link in patient.link ?? <fhir.PatientLink>[])
        jsonEncode(_canonical(link.toJson())),
    ]..sort();

/// [value] with every map's keys in order, so equal content encodes alike.
Object? _canonical(Object? value) => switch (value) {
      final Map<dynamic, dynamic> map => {
          for (final key in map.keys.map((k) => '$k').toList()..sort())
            key: _canonical(map[key]),
        },
      final List<dynamic> list => [for (final v in list) _canonical(v)],
      _ => value,
    };

bool _sameLinks(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// The values [practitioner] carries under [personIdSystem].
Set<String> _personIdsOf(fhir.Practitioner practitioner) => {
      for (final i in practitioner.identifier ?? <fhir.Identifier>[])
        if (i.system?.valueString == personIdSystem)
          if (i.value?.valueString case final v?) v,
    };

/// The record id of the staff record of the person [personId] (a person
/// id, [isPersonId]): the UUID itself. A FHIR id (R4B datatypes.html
/// `id`: letters, digits, "-" and ".", at most 64 characters).
String staffRecordIdOf(String personId) =>
    personId.substring('urn:uuid:'.length);

/// The person id [resource] carries when it is a Practitioner carrying
/// exactly one, written as accounts carry it; null otherwise.
String? _onePersonIdOf(fhir.Resource resource) {
  if (resource is! fhir.Practitioner) return null;
  final people = _personIdsOf(resource).where(isPersonIdValue).toList();
  return people.length == 1 && isPersonId(people.single) ? people.single : null;
}

/// [resource] with the id a create gives it: a new one, or for a
/// Practitioner carrying a person id that person's
/// ([staffRecordIdOf]). R4B http.html create (as resource_handler.dart
/// has it): the server populates the id; which id is the server's to
/// choose.
fhir.Resource withCreatedId(fhir.Resource resource) {
  final person = _onePersonIdOf(resource);
  if (person == null) return resource.newId();
  return fhir.Resource.fromJson({
    ...resource.toJson(),
    'id': staffRecordIdOf(person),
  });
}

/// Why the Practitioner [resource] may not be stored by anyone, or null:
/// a staff record that carries a person id has that id as its own record
/// id ([staffRecordIdOf]), and carries one (Grey 2026-12-29). An
/// administrator approves a person on a phone by their person id
/// (`person_phones`: person id, phone, name), and never saw the id of
/// the staff record that person's notes name; a clinician made their own
/// record at the id a colleague's had on another server, before it
/// arrived here, and was the signer of that colleague's notes (review
/// 2026-12-29). With one id for both, the id notes name is the id that
/// was approved. A create ([creating]) is given that id
/// ([withCreatedId]), and is refused when a record was ever kept at it
/// ([staffRecordKeptRefusal]).
String? staffRecordIdRefusal(
  fhir.Resource resource, {
  required bool creating,
}) {
  if (resource is! fhir.Practitioner) return null;
  final people = _personIdsOf(resource).where(isPersonIdValue).toList();
  if (people.isEmpty) return null;
  if (people.length > 1) {
    return 'A Practitioner record is one person: it carries at most one '
        'person id ($personIdSystem).';
  }
  // Lower case, as accounts carry it (auth/person_grant.dart): RFC 9562
  // §4 lets one UUID be written in either case, and a copy in capitals
  // passed the one-record check (sixth review of 2026-12-26).
  if (!isPersonId(people.single)) {
    return 'A person id on a Practitioner record is a urn:uuid in lower '
        'case, as the person signs in with.';
  }
  final id = staffRecordIdOf(people.single);
  if (!creating && resource.id?.valueString != id) {
    return 'A Practitioner record that carries a person id has that id as '
        'its own: this one is Practitioner/$id.';
  }
  return null;
}

/// Why a create of the Practitioner [resource] may not be stored, or
/// null: a record was ever kept at the id its person id gives it
/// ([withCreatedId]), deleted or not, carrying that person id or none.
/// The person's record is that one, changed by a PUT at its id (a
/// conditional update that matches nothing is that PUT, R4B http.html:
/// resource_handler.dart). Asked after whose record it is
/// ([_recordRefusal]). A create sent again after a lost answer is
/// answered so too; one that may be sent twice is conditional
/// (If-None-Exist on the person id), or a PUT at the id.
Future<String?> staffRecordKeptRefusal(
  fhir.Resource resource,
  FhirAntDb db,
) async {
  final person = _onePersonIdOf(resource);
  if (person == null) return null;
  final kept = await db.getHistory(
    fhir.R4ResourceType.Practitioner,
    staffRecordIdOf(person),
  );
  return kept.isEmpty
      ? null
      : 'A person has one Practitioner record, and one is kept at the id '
          'of their person id already; change that one.';
}

/// What the versions of Practitioner/[id] held here carried: whether any
/// carried [person]'s id as its own ([_carriesAsOwn]), and whether any
/// carried another person's.
Future<({bool theirs, bool others})> _pastOf(
  FhirAntDb db,
  String id,
  String person,
) async {
  var theirs = false;
  var others = false;
  for (final v in await db.getHistory(fhir.R4ResourceType.Practitioner, id)) {
    final r = v.resource;
    // A delete's row carries no resource (fhir_db HistoryEntry).
    if (r is! fhir.Practitioner) continue;
    if (_carriesAsOwn(r, person)) {
      theirs = true;
    } else if (_personIdsOf(r).any(isPersonIdValue)) {
      others = true;
    }
  }
  return (theirs: theirs, others: others);
}

/// Whether [practitioner] carries [principal]'s person id and no other
/// person's ([_carriesAsOwn]): one person's record, theirs.
Future<bool> _isOwnPractitioner(
  fhir.Practitioner practitioner,
  Principal principal,
  FhirAntDb db,
) async {
  final person = principal.personId;
  return person != null && _carriesAsOwn(practitioner, person);
}

/// Whether [value] under [personIdSystem] is a person id: a `urn:uuid`
/// (auth/person_grant.dart; RFC 9562), its case ignored as RFC 9562 §4
/// has it. Any such value counts, whether or not an account carries it yet
/// (fourth and fifth reviews of 2026-12-26: going by accounts let one
/// person's id onto another's record before that person had an account).
bool isPersonIdValue(String value) =>
    value.toLowerCase().startsWith('urn:uuid:');

/// Whether [practitioner] carries [person]'s id under [personIdSystem] and
/// no other person id there ([isPersonIdValue]). Other values
/// under that system are left alone: R4B identifier-registry.html (read
/// 2026-12-26) gives urn:ietf:rfc:3986 "when the identifier is a URI", so
/// an administrator may add one, and the record stays the person's (third
/// review of
/// 2026-12-26: one such value made a clerk's own record unreadable to them
/// for good).
bool _carriesAsOwn(fhir.Practitioner practitioner, String person) {
  final values = [
    for (final i in practitioner.identifier ?? <fhir.Identifier>[])
      if (i.system?.valueString == personIdSystem) i.value?.valueString,
  ];
  return values.contains(person) &&
      values.every((v) => v == null || v == person || !isPersonIdValue(v));
}

/// The id a reference to a Practitioner names: `Practitioner/[id]`, with
/// or without a base before it and a `/_history/[vid]` after it; null for
/// anything else.
String? _practitionerIdOf(String reference) {
  final parts = reference.split('/');
  final at = parts.lastIndexOf('Practitioner');
  if (at < 0 || at + 1 >= parts.length) return null;
  final rest = parts.sublist(at + 2);
  if (rest.isNotEmpty && !(rest.length == 2 && rest[0] == '_history')) {
    return null;
  }
  return parts[at + 1].isEmpty ? null : parts[at + 1];
}

/// Whether [resource] is one of [principal]'s own staff records: their
/// Practitioner, carrying their person id and no one else's, or a
/// PractitionerRole whose practitioner is that Practitioner.
Future<bool> isOwnStaffRecord(
  fhir.Resource resource,
  Principal principal,
  FhirAntDb db,
) async =>
    switch (resource) {
      final fhir.Practitioner p => await _isOwnPractitioner(p, principal, db),
      final fhir.PractitionerRole r =>
        await _namesOwnPractitioner(r, principal, db),
      _ => false,
    };

Future<bool> _namesOwnPractitioner(
  fhir.PractitionerRole role,
  Principal principal,
  FhirAntDb db,
) async {
  final id = _namedPractitioner(role);
  return id != null &&
      await wholeHistoryIsOwn(principal, 'Practitioner', id, db) == true;
}

/// The id of the Practitioner [role] names, or null.
String? _namedPractitioner(fhir.PractitionerRole role) {
  final reference = role.practitioner?.reference?.valueString;
  return reference == null ? null : _practitionerIdOf(reference);
}

/// [type]/[id] as it last stood before any delete, or null when it was
/// never held here.
Future<fhir.Resource?> lastStoodAs(
  FhirAntDb db,
  fhir.R4ResourceType type,
  String id,
) async {
  // Newest first (FhirAntDb.getHistory).
  for (final v in await db.getHistory(type, id)) {
    if (!v.deleted && v.resource != null) return v.resource;
  }
  return null;
}

/// Whether [type]/[id] (Practitioner or PractitionerRole) has always been
/// [principal]'s own staff record, every version held here; null when it
/// was never held here. Every version, not the newest: a record deleted
/// and made again under the same id by someone else would otherwise hand
/// them its whole history (review of 2026-12-26).
///
/// A PractitionerRole is theirs when each version names a Practitioner
/// that has always been theirs, one held before the role was first
/// saved. So a record becomes someone's own only by a save of its own,
/// which a sync reading the history from a place sees; a role made before
/// its Practitioner would become theirs with no version a history shows.
Future<bool?> wholeHistoryIsOwn(
  Principal principal,
  String type,
  String id,
  FhirAntDb db,
) async {
  final person = principal.personId;
  if (person == null) return false;
  return wholeHistoryIsOwnBy(person, type, id, db);
}

/// Whether [principal] reads [type]/[id] as their own staff record
/// ([wholeHistoryIsOwnBy] with `toRead`); null when it was never held
/// here.
Future<bool?> readsAsOwnStaff(
  Principal principal,
  String type,
  String id,
  FhirAntDb db,
) async {
  final person = principal.personId;
  if (person == null) return false;
  return wholeHistoryIsOwnBy(person, type, id, db, toRead: true);
}

/// [wholeHistoryIsOwn] for the person [person], by their person id. On a
/// phone (sync/main_server_sync.dart) [byTime] is false: its copies' save
/// times are not the main server's to compare.
///
/// [toRead]: whether it is theirs to read. That is every record that is
/// theirs to write, and one more: the Practitioner kept at the id of
/// their person id ([staffRecordIdOf]) that carries no person id yet and
/// never carried anyone else's, with a PractitionerRole naming it. An
/// administrator makes a person's staff record before that person's
/// phone has sent one; the person may put their id on it
/// ([_whoseRecordRefusal]), and could not read it first. A sync settles
/// what a phone sends against what the caller reads here
/// (sync/upper_side.dart), so their first save replaced it whole, and
/// each way of reading it for them told others what is held (reviews of
/// 2026-12-30 and 2026-12-31). No one else's id can be put on a record
/// at that id ([staffRecordIdRefusal]).
Future<bool?> wholeHistoryIsOwnBy(
  String person,
  String type,
  String id,
  FhirAntDb db, {
  bool byTime = true,
  bool toRead = false,
}) async {
  final resourceType = fhir.R4ResourceType.fromString(type);
  if (resourceType == null) return false;
  final history = await db.getHistory(resourceType, id);
  if (history.isEmpty) return null;
  final firstSaved = history.last.lastUpdated;
  final atOwnId = toRead &&
      type == 'Practitioner' &&
      isPersonId(person) &&
      id == staffRecordIdOf(person);
  var any = false;
  for (final v in history) {
    if (v.deleted) continue;
    final r = v.resource;
    switch (r) {
      case final fhir.Practitioner p when type == 'Practitioner':
        // A version that carried no person id was no one's, and takes
        // the record from no one: one made before its person had an id,
        // or saved once without it, was never theirs again, and nothing
        // they could send undid it (review 2026-12-29). A version that
        // carried someone else's does. As it stands (the newest, read
        // first) it carries theirs.
        if (!_carriesAsOwn(p, person) &&
            ((!any && !atOwnId) || _personIdsOf(p).any(isPersonIdValue))) {
          return false;
        }
      case final fhir.PractitionerRole role when type == 'PractitionerRole':
        final named = _namedPractitioner(role);
        if (named == null) return false;
        final staff =
            await db.getHistory(fhir.R4ResourceType.Practitioner, named);
        if (staff.isEmpty ||
            await wholeHistoryIsOwnBy(
                  person,
                  'Practitioner',
                  named,
                  db,
                  byTime: byTime,
                  toRead: toRead,
                ) !=
                true) {
          return false;
        }
        final staffFirst = staff.last.lastUpdated;
        if (byTime && staffFirst.isAfter(firstSaved)) return false;
      default:
        return false;
    }
    any = true;
  }
  return any;
}

/// A 403 with an OperationOutcome, `application/fhir+json`.
Response forbidden(String diagnostics) =>
    outcomeResponse(403, 'forbidden', diagnostics);

/// A 401 with an OperationOutcome, `application/fhir+json`.
Response unauthorized(String diagnostics) =>
    outcomeResponse(401, 'login', diagnostics);

/// An OperationOutcome response with its content type declared. The
/// middleware's 401/403 bodies used to carry none (REVIEW-2026-09-08 row 19).
Response outcomeResponse(int status, String code, String diagnostics) =>
    Response(
      status,
      body: jsonEncode({
        'resourceType': 'OperationOutcome',
        'issue': [
          {
            'severity': 'error',
            'code': code,
            'diagnostics': diagnostics,
          }
        ],
      }),
      headers: {'Content-Type': 'application/fhir+json'},
    );
