import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart' show User;
import 'package:fhirant_server/src/auth/role_scopes.dart';

/// SMART on FHIR scope parsing and enforcement.
///
/// Supports SMART v2 scope syntax: `context/resourceType.cruds`
/// where context is `user`, `patient`, or `system`.
class SmartScope {
  SmartScope({
    required this.context,
    required this.resourceType,
    required this.permissions,
  });
  final String context;
  final String resourceType;
  final Set<String> permissions;

  /// Parses a SMART scope string like `user/Patient.cruds`.
  ///
  /// Returns null if the string is not a valid SMART scope.
  static SmartScope? parse(String scope) {
    final slash = scope.indexOf('/');
    if (slash < 1) return null;

    final context = scope.substring(0, slash);
    if (!const {'user', 'patient', 'system'}.contains(context)) return null;

    final rest = scope.substring(slash + 1);
    final dot = rest.indexOf('.');
    if (dot < 1 || dot == rest.length - 1) return null;

    final resourceType = rest.substring(0, dot);
    final permsStr = rest.substring(dot + 1);

    // Validate permission characters
    final validPerms = {'c', 'r', 'u', 'd', 's', '*'};
    final perms = <String>{};
    for (final ch in permsStr.split('')) {
      if (!validPerms.contains(ch)) return null;
      if (ch == '*') {
        perms.addAll(['c', 'r', 'u', 'd', 's']);
      } else {
        perms.add(ch);
      }
    }

    if (perms.isEmpty) return null;

    return SmartScope(
      context: context,
      resourceType: resourceType,
      permissions: perms,
    );
  }

  @override
  String toString() {
    final permsStr = permissions.contains('c') &&
            permissions.contains('r') &&
            permissions.contains('u') &&
            permissions.contains('d') &&
            permissions.contains('s')
        ? '*'
        : permissions.join();
    return '$context/$resourceType.$permsStr';
  }
}

/// Static methods for SMART scope enforcement.
class SmartScopeEnforcer {
  /// Returns the default scopes for a given role.
  /// The scopes an account holds: the ones stored on it, else its role's
  /// defaults. Decided here once; it used to be written in six places, one
  /// of which read an empty stored list as "none" rather than the defaults.
  static List<String> heldScopes(User user) {
    final stored = user.scopes;
    final held = stored != null && stored.isNotEmpty
        ? (jsonDecode(stored) as List<dynamic>).cast<String>()
        : defaultScopesForRole(user.role);
    return user.canAddPeople ? withStaffReads(held) : held;
  }

  /// [scopes] with a read of each staff record type they create or change
  /// and do not read (`user/Practitioner.rs`, `user/PractitionerRole.rs`):
  /// what a person who may add people holds (User.canAddPeople). They write
  /// anyone's staff records (request_authorization.dart, Grey 2026-12-26),
  /// and the main server settles each one they send by reading its history
  /// as them (sync/upper_side.dart), so a write they could not read back
  /// waited on the phone, refused.
  static List<String> withStaffReads(List<String> scopes) => [
        ...scopes,
        for (final type in ownStaffTypes)
          if (!isAuthorized(scopes, type, 'r') &&
              (isAuthorized(scopes, type, 'c') ||
                  isAuthorized(scopes, type, 'u')))
            'user/$type.rs',
      ];

  static List<String> defaultScopesForRole(String role) {
    switch (role) {
      case 'admin':
        return ['system/*.*'];
      // role_scopes.dart: what a clinician and registration may change
      // (Grey 2026-12-26). A clinician held user/*.* before, so any of
      // them could change any record, staff and setup records included.
      case 'clinician':
        return List.of(clinicianScopes);
      case 'registration':
        return List.of(registrationScopes);
      case 'readonly':
        return ['user/*.rs'];
      default:
        return ['user/*.rs'];
    }
  }

  /// Checks whether the given scopes authorize the specified action.
  ///
  /// [scopes] - list of SMART scope strings
  /// [resourceType] - the FHIR resource type being accessed (e.g. "Patient")
  /// [permission] - single permission character: c, r, u, d, or s
  static bool isAuthorized(
    List<String> scopes,
    String resourceType,
    String permission,
  ) {
    for (final scopeStr in scopes) {
      final scope = SmartScope.parse(scopeStr);
      if (scope == null) continue;

      // Check resource type match (wildcard or exact)
      if (scope.resourceType != '*' && scope.resourceType != resourceType) {
        continue;
      }

      // Check permission
      if (scope.permissions.contains(permission)) {
        return true;
      }
    }
    return false;
  }

  /// Returns true if any of the scopes use the `patient/` context.
  static bool hasPatientScopes(List<String> scopes) {
    return scopes.any((s) {
      final parsed = SmartScope.parse(s);
      return parsed != null && parsed.context == 'patient';
    });
  }

  /// Returns true if the scopes are exclusively `patient/` context
  /// (no `user/` or `system/` scopes that would bypass patient filtering).
  static bool isPatientOnlyContext(List<String> scopes) {
    final parsed = scopes.map(SmartScope.parse).whereType<SmartScope>();
    if (parsed.isEmpty) return false;
    return parsed.every((s) => s.context == 'patient');
  }

  /// Root-level (`$`-prefixed) operations that read out or overwrite the
  /// entire data store, and therefore require system-level authorization.
  ///
  /// These have no resource type in the path, so the ordinary resource-type
  /// scope check does not apply to them — without this list they would be
  /// reachable by any authenticated user. Instance/type-scoped operations
  /// like `Patient/$export`, `<type>/$validate`, or `CodeSystem/$lookup`
  /// are NOT here: their first path segment is a resource type, so they are
  /// governed by the normal scope check.
  static const _privilegedSystemOperations = {
    r'$backup', // full database dump
    r'$restore', // full database overwrite
    r'$export', // system-level bulk dump
    r'$reindex', // full search-index rebuild
    r'$reindex-status',
    r'$sync', // reads and writes every resource, here and on a peer
    r'$sync-status',
  };

  /// Root-level operations whose handler authorizes the caller against the
  /// export job it names (its owner, or system authority): the status,
  /// cancel and file routes of a bulk export. They used to be admin-only,
  /// so a clinician who kicked off `Patient/$export` could never collect it
  /// (REVIEW-2026-09-08 row 12).
  static const _ownerCheckedOperations = {
    r'$export-poll-status',
    r'$export-file',
  };

  /// Whether [urlPath] is one of [_ownerCheckedOperations].
  static bool isOwnerCheckedOperation(String urlPath) =>
      _ownerCheckedOperations.contains(_firstSegment(urlPath));

  /// Root-level operations that read and write record by record as the
  /// caller (sync/upper_side.dart, through `syncLocalHandler`): each record
  /// gets the caller's own refusal, so they need no scope on every type. A
  /// person who may read only some records syncs those (FHIR Bulk Data
  /// STU2 export.html, read 2026-12-26: "The FHIR server SHALL limit the
  /// data returned to only those FHIR resources for which the client is
  /// authorized"; Grey 2026-12-26).
  static const _recordCheckedOperations = {
    r'$sync-up',
    r'$sync-down',
  };

  /// Whether [urlPath] is one of [_recordCheckedOperations].
  static bool isRecordCheckedOperation(String urlPath) =>
      _recordCheckedOperations.contains(_firstSegment(urlPath));

  /// Whether [urlPath] targets a privileged root-level system operation
  /// (see [_privilegedSystemOperations]).
  static bool isPrivilegedSystemOperation(String urlPath) {
    final path = urlPath.startsWith('/') ? urlPath.substring(1) : urlPath;
    final first =
        path.split('/').firstWhere((s) => s.isNotEmpty, orElse: () => '');
    return _privilegedSystemOperations.contains(first);
  }

  /// Whether the caller may invoke a privileged system operation: either the
  /// `admin` role, or a `system/` scope on every type (`system/*.…`). A
  /// system scope on one type is authority over that type only: any
  /// `system/` scope used to count, so an app holding `system/AuditEvent.c`
  /// to send its access log could run `$backup`, `$restore` and `$sync`.
  ///
  /// A phone registered at the main server (role `device`,
  /// auth_middleware.dart) never is: it holds `system/*.cruds` to keep the main
  /// server's records, and that alone would let a lost phone overwrite the
  /// whole main server with `$restore` (OWASP ASVS 5.0.0 V8.2.1, function-level
  /// access).
  static bool isSystemAuthorized(List<String> scopes, String role) {
    if (role == 'admin') return true;
    if (role == 'device') return false;
    return scopes.any((s) {
      final parsed = SmartScope.parse(s);
      return parsed != null &&
          parsed.context == 'system' &&
          parsed.resourceType == '*';
    });
  }

  /// Maps an HTTP method + URL path to a SMART permission character.
  ///
  /// Returns null for paths that don't map to a FHIR permission
  /// (e.g. auth routes, metadata).
  static String? methodToPermission(String httpMethod, String urlPath) {
    // Normalize path
    final path = urlPath.startsWith('/') ? urlPath.substring(1) : urlPath;

    // Skip non-resource paths
    if (path.isEmpty ||
        path.startsWith('auth/') ||
        path == 'metadata' ||
        path == 'favicon.ico' ||
        path.startsWith('.well-known/')) {
      return null;
    }

    switch (httpMethod.toUpperCase()) {
      // HEAD is the GET without its body (R4B http.html): the same
      // permission. It had no case, so nothing was checked and the router
      // served every GET route to it (REVIEW-2026-09-17 A5).
      case 'HEAD':
      case 'GET':
        // Search (type-level GET) vs read (instance-level GET)
        final segments = path.split('/').where((s) => s.isNotEmpty).toList();
        if (segments.length == 1 && !segments[0].startsWith(r'$')) {
          return 's'; // GET /Patient → search
        }
        return 'r'; // GET /Patient/123 → read
      case 'POST':
        // POST to root = bundle/transaction, POST to type = create
        final segments = path.split('/').where((s) => s.isNotEmpty).toList();
        // `POST [base]/[type]/_search` and `POST [base]/_search` are the
        // search interaction (R4B http.html), not a create; this used to
        // demand `c`, so a read-only account could not search by POST.
        if (segments.isNotEmpty && segments.last == '_search') return 's';
        // `$meta-add` and `$meta-delete` write a new version of the resource
        // (R4 resource-operation-meta-add: "Add profiles, tags, and security
        // labels to a resource"); they used to pass as a read.
        if (segments.isNotEmpty &&
            (segments.last == r'$meta-add' ||
                segments.last == r'$meta-delete')) {
          return 'u';
        }
        if (segments.length == 1 && !segments[0].startsWith(r'$')) {
          return 'c'; // POST /Patient → create
        }
        // POST to $operations → read-level access
        if (path.contains(r'$')) return 'r';
        // POST / (bundle) → requires create
        if (path == '' || segments.isEmpty) return 'c';
        return 'c';
      case 'PUT':
        return 'u';
      case 'PATCH':
        return 'u';
      case 'DELETE':
        return 'd';
      default:
        return null;
    }
  }

  /// Root-level operations that touch no stored data — they work only on what
  /// the caller posted. Any authenticated caller may use these.
  ///
  /// This is an allowlist on purpose. Anything not named here is treated as
  /// data-reading, so a new operation added later fails closed rather than
  /// inheriting the old behaviour of no check at all.
  ///
  /// The operations it deliberately leaves out, each checked by reading the
  /// handler: `$fhirpath` fetches any resource by type and id, `$cql` loads
  /// patient data for evaluation, and both `$immds-forecast` variants read the
  /// patient and search immunizations.
  static const _rootNoDataOperations = {
    r'$validate',
    r'$transform',
  };

  /// The first path segment, with any leading slash removed.
  static String _firstSegment(String urlPath) {
    final path = urlPath.startsWith('/') ? urlPath.substring(1) : urlPath;
    return path.split('/').firstWhere((s) => s.isNotEmpty, orElse: () => '');
  }

  /// Whether [urlPath] is a root-level `$operation`.
  static bool isRootOperation(String urlPath) =>
      _firstSegment(urlPath).startsWith(r'$');

  /// Whether [urlPath] is a root-level operation that reads stored data.
  ///
  /// Deny-by-default: a root operation that is not on the no-data allowlist
  /// counts as data-reading.
  static bool isRootDataOperation(String urlPath) {
    final first = _firstSegment(urlPath);
    if (!first.startsWith(r'$')) return false;
    if (_privilegedSystemOperations.contains(first)) return false;
    return !_rootNoDataOperations.contains(first);
  }

  /// Whether [scopes] permit reading data the caller has not named.
  ///
  /// A root data operation can return anything in the database and the
  /// handlers behind them apply no compartment filter, so this requires a
  /// scope broad enough to cover that: a non-patient context (`user`/`system`)
  /// with the `*` resource wildcard and the needed permission.
  ///
  /// A `patient/` context is refused outright rather than allowed through,
  /// because nothing downstream would confine the result to that patient.
  static bool isUnscopedDataAccessAuthorized(
    List<String> scopes,
    String permission,
  ) {
    for (final scopeStr in scopes) {
      final scope = SmartScope.parse(scopeStr);
      if (scope == null) continue;
      if (scope.context == 'patient') continue;
      if (scope.resourceType != '*') continue;
      if (scope.permissions.contains(permission)) return true;
    }
    return false;
  }

  /// The SMART scopes that are not resource permissions: launch-context
  /// requests and OpenID Connect scopes. SMART App Launch STU2
  /// (conformance.html, read whole 2026-09-07) names `openid`
  /// (sso-openid-connect), `launch`, `launch/patient`, `launch/encounter`,
  /// `offline_access` and `online_access`; `fhirUser` and `profile` are the
  /// OpenID Connect identity scopes of the same guide. They say what an app
  /// wants around the data, never what it may do with it, so the enforcer
  /// ignores them; they used to fail [allScopesParse] and lock every standard
  /// SMART app out.
  static const nonResourceScopes = <String>{
    'openid',
    'fhirUser',
    'profile',
    'launch',
    'launch/patient',
    'launch/encounter',
    'offline_access',
    'online_access',
  };

  /// [scopes] without the entries of [nonResourceScopes].
  static List<String> resourceScopesOf(Iterable<String> scopes) =>
      scopes.where((s) => !nonResourceScopes.contains(s)).toList();

  /// Contexts ordered by breadth: a grant at a broader context covers a
  /// request at a narrower one, never the reverse.
  static const _contextRank = {'patient': 0, 'user': 1, 'system': 2};

  /// The scopes an account actually receives when it asks for [requested]
  /// and holds [granted]: for each requested resource scope, the permissions
  /// it shares with a granted scope of the same or a broader context on the
  /// same (or wildcard) resource type. A request nothing covers is dropped.
  ///
  /// SMART App Launch STU2 app-launch.html, token response `scope`: "Scope
  /// of access authorized. Note that this can be different from the scopes
  /// requested by the app." Before this the requested string was issued
  /// verbatim, so a readonly account could ask for `system/*.*` and get it
  /// (REVIEW-2026-09-06 finding 1).
  ///
  /// With [patientContext] false the account has no Patient to confine a
  /// `patient/` scope to, so such requests are dropped rather than issued
  /// unenforceable. Non-resource scopes are carried through unchanged. An
  /// empty [requested] means "what I have" and returns [granted].
  static List<String> grantScopes(
    List<String> requested,
    List<String> granted, {
    bool patientContext = true,
  }) {
    if (requested.isEmpty) return List.of(granted);
    final held = granted.map(SmartScope.parse).whereType<SmartScope>().toList();
    final out = <String>[];
    for (final wanted in requested) {
      if (nonResourceScopes.contains(wanted)) {
        if (!out.contains(wanted)) out.add(wanted);
        continue;
      }
      final r = SmartScope.parse(wanted);
      if (r == null) continue;
      if (r.context == 'patient' && !patientContext) continue;
      // Per resource type the request covers: its own type, or, for a
      // request on every type (`*`), `*` and each type a grant names. A
      // clinician holds a list of types (role_scopes.dart), and asking
      // for `user/*.*` gets that list, not only what `user/*.rs` covers.
      final byType = <String, Set<String>>{};
      for (final g in held) {
        if (_contextRank[g.context]! < _contextRank[r.context]!) continue;
        final String type;
        if (r.resourceType == '*') {
          type = g.resourceType;
        } else if (g.resourceType == '*' || g.resourceType == r.resourceType) {
          type = r.resourceType;
        } else {
          continue;
        }
        final shared = r.permissions.intersection(g.permissions);
        if (shared.isEmpty) continue;
        (byType[type] ??= <String>{}).addAll(shared);
      }
      // A type whose permissions the `*` entry already holds says nothing
      // more.
      final every = byType['*'] ?? const <String>{};
      for (final MapEntry(key: type, value: permissions) in byType.entries) {
        if (type != '*' && every.containsAll(permissions)) continue;
        final letters = ['c', 'r', 'u', 'd', 's'].where(permissions.contains);
        final suffix = permissions.length == 5 ? '*' : letters.join();
        final scope = '${r.context}/$type.$suffix';
        if (!out.contains(scope)) out.add(scope);
      }
    }
    return out;
  }

  /// Whether every entry in [scopes] is a scope this server understands.
  ///
  /// Callers must reject the request when this is false rather than skipping
  /// the offending entry: an unparsed scope may be the one that NARROWS
  /// access, and dropping it silently widens what the token can do.
  static bool allScopesParse(List<String> scopes) =>
      scopes.every((s) => SmartScope.parse(s) != null);

  /// Extracts the FHIR resource type from a URL path.
  ///
  /// Returns null for paths that don't target a specific resource type.
  static String? resourceTypeFromPath(String urlPath) {
    final path = urlPath.startsWith('/') ? urlPath.substring(1) : urlPath;
    if (path.isEmpty) return null;

    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isEmpty) return null;

    // Skip $-prefixed operations at root level
    if (segments[0].startsWith(r'$')) return null;

    // Skip non-resource paths. `ws` is the websocket a Subscription binds
    // over: it names no type, and what a socket hears is checked at each
    // bind (websocket_handler.dart) and, for live updates, at each record
    // (live_updates.dart). Read as the type `ws` it was refused to every
    // scope that did not cover all types (2026-12-21).
    if (const {'auth', 'metadata', 'favicon.ico', '.well-known', 'ws'}
        .contains(segments[0])) {
      return null;
    }

    // First segment is the resource type
    return segments[0];
  }
}
