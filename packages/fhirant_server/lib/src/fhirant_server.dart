// lib/src/core/server_core.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/device_join.dart';
import 'package:fhirant_server/src/auth/own_staff_read.dart';
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/handlers/handlers.dart';
import 'package:fhirant_server/src/handlers/live_binding_handler.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart';
import 'package:fhirant_server/src/middlewares/auth_middleware.dart';
import 'package:fhirant_server/src/middlewares/body_limit_middleware.dart';
import 'package:fhirant_server/src/middlewares/client_address.dart';
import 'package:fhirant_server/src/middlewares/content_negotiation.dart';
import 'package:fhirant_server/src/middlewares/content_type_middleware.dart';
import 'package:fhirant_server/src/middlewares/cors_middleware.dart';
import 'package:fhirant_server/src/middlewares/hsts_middleware.dart';
import 'package:fhirant_server/src/middlewares/no_store_middleware.dart';
import 'package:fhirant_server/src/middlewares/redact_subscription_headers.dart';
import 'package:fhirant_server/src/services/disk_space.dart';
import 'package:fhirant_server/src/services/file_scanner.dart';
import 'package:fhirant_server/src/services/storage_floor.dart';
import 'package:fhirant_server/src/services/subscription_service.dart';
import 'package:fhirant_server/src/services/websocket_subscriptions.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/main_server_sync.dart';
import 'package:fhirant_server/src/sync/records_upload.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/upper_side.dart';
import 'package:fhirant_server/src/utils/breached_passwords.dart';
import 'package:fhirant_server/src/utils/expiring_rate_limit_storage.dart';
import 'package:fhirant_server/src/utils/jwt_secret.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/program_sandbox.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_rate_limiter/shelf_rate_limiter.dart';
import 'package:shelf_router/shelf_router.dart';

/// A single logged HTTP request.
class RequestLogEntry {
  RequestLogEntry({
    required this.timestamp,
    required this.method,
    required this.path,
    required this.statusCode,
    required this.durationMs,
    required this.clientIp,
  });
  final DateTime timestamp;
  final String method;
  final String path;
  final int statusCode;
  final int durationMs;
  final String clientIp;
}

/// Core server functionality without platform-specific dependencies
class FhirAntServer {
  FhirAntServer(
    this.dbInterface, {
    String? jwtSecret,
    String? exportDir,
    this.maxRequests = 600,
    this.authMaxRequests = 10,
    this.rateLimitDuration = const Duration(seconds: 60),
    this.devMode = false,
    this.corsAllowOrigin,
    String? baseUrl,
    this.exportRetention = kExportRetention,
    this.maxRequestBody = kMaxRequestBody,
    this.programDeadline = kProgramDeadline,
    this.bootstrapToken,
    this.auditRetention,
    this.fileScanner,
    this.keepStorageFree = true,
    this.breachedPasswords = hibpBreachLookup,
    DiskSpace? diskSpace,
    SyncJobs? syncJobs,
    this.auditForwardEvery = const Duration(minutes: 5),
    this.uploadClient,
    this.uploadsByItself = true,
    this.passwordWatch,
    TrustedProxies? trustedProxies,
    this.syncClock = DateTime.now,
  })  : trustedProxies = trustedProxies ?? TrustedProxies.none,
        exportDir = exportDir ?? 'data/export',
        syncJobs = syncJobs ?? SyncJobs(),
        _startTime = DateTime.now() {
    storageFloor = keepStorageFree
        ? StorageFloor(dbInterface, this.exportDir, disk: diskSpace)
        : null;
    this.baseUrl = baseUrl;
    // Resolve the signing secret without ever falling back to a shared,
    // hardcoded value (which would let anyone forge tokens). An explicit
    // secret (e.g. from the mobile app's secure storage) or FHIRANT_JWT_SECRET
    // is used as-is; otherwise a strong per-process secret is generated.
    // Headless deployments should pass a persisted secret (see
    // JwtSecret.resolveForServer in bin/server.dart) so tokens survive
    // restarts; an unpersisted generated secret is still safe, just ephemeral.
    final envSecret = Platform.environment['FHIRANT_JWT_SECRET'];
    final secret = (jwtSecret != null && jwtSecret.isNotEmpty)
        ? jwtSecret
        : (envSecret != null && envSecret.isNotEmpty)
            ? envSecret
            : JwtSecret.generate();
    // The administrator's base URL, when one is given here, is the tokens'
    // `iss` and `aud` (JwtService). The app sets [baseUrl] later, from the
    // address it shows, which changes with the network: that one is not an
    // issuer, or every session would end at each change of network.
    final issuer = baseUrl?.trim();
    _jwtService = JwtService(
      secret,
      issuer: issuer == null || issuer.isEmpty ? null : issuer,
    );
  }
  final FhirAntDb dbInterface;
  final String exportDir;

  /// The clock `$sync-up` settles by (upper_side.dart): a test sets one
  /// behind another server's.
  final DateTime Function() syncClock;

  /// How long a finished `$export`'s files stay (`Expires` on the manifest;
  /// the hourly sweep deletes them after it).
  final Duration exportRetention;

  /// Requests per [rateLimitDuration] per client address, for everything
  /// but the credential endpoints. 600 a minute is ten a second: a client
  /// app opening a chart makes dozens of calls, and the old ceiling of 10
  /// refused the eleventh.
  final int maxRequests;

  /// Requests per [rateLimitDuration] per client address on the endpoints
  /// that take a password or exchange a code: `/auth/login`,
  /// `/auth/authorize`, `/auth/token`, `/auth/register`, `/auth/claim`.
  /// Brute force is bounded here without throttling the data API.
  final int authMaxRequests;

  /// The URL clients reach this server by, e.g. `https://10.0.0.5:8080`,
  /// when it is known. Handed to the store as `FhirDao.serverBaseUrl`.
  ///
  /// fhir_r4_db reads references by search: R4B search.html 3.1.1.4.12, "A
  /// relative reference resolving to the same value as a specified absolute
  /// URL, or vice versa, qualifies as a match" (quoted in FhirDao). Telling a
  /// stored `<base>/Patient/1` from another server's `Patient/1` needs the
  /// base. This server binds every interface, so it cannot derive one
  /// address; the app sets it once it knows the address it shows the user,
  /// and the CLI takes `--base-url`. Null means the store's documented
  /// fallback: a relative search matches any absolute reference with that
  /// type and id, and an absolute search matches only its own spelling.
  String? get baseUrl => dbInterface.fhirDao.serverBaseUrl;
  set baseUrl(String? value) {
    final trimmed = value?.trim();
    dbInterface.fhirDao.serverBaseUrl =
        trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  /// The `Access-Control-Allow-Origin` value for browser clients. Defaults to
  /// `*` — appropriate for the open LAN/native-client model (fhirant uses
  /// bearer tokens, not cookies, so this is not a CSRF vector) — but a
  /// deployment that serves a known web origin can lock it down here.
  /// Origin permitted to read this server's responses from a browser, or null
  /// to publish no cross-origin policy. See [CorsConfig.allowOrigin].
  final String? corsAllowOrigin;
  final Duration rateLimitDuration;

  /// The largest request body accepted, in bytes; a larger one is 413
  /// (REVIEW-2026-09-17 A10). `$restore` is not capped: it streams to disk.
  final int maxRequestBody;

  /// How long a client's program (`$fhirpath`, `$cql`, `Library/$evaluate`)
  /// may run in its worker isolate before it is killed and the request is
  /// answered 422 `too-costly` (REVIEW-2026-09-17 A9).
  final Duration programDeadline;

  /// The one-time token the first `POST /auth/register` must carry while
  /// the store has no account (REVIEW-2026-09-17 A15; `auth/bootstrap.dart`).
  /// The CLI issues one at start and prints it; null (the app, tests) leaves
  /// the first registration open, as before.
  final String? bootstrapToken;

  /// How long an AuditEvent is kept; older ones are removed by the hourly
  /// sweep, with their history and index rows (REVIEW-2026-09-17 A16:
  /// every read wrote one and nothing removed any). Null, the default,
  /// deletes nothing: no source sets a retention period for audit
  /// records. NIST SP 800-66r2 §5.3.2 (Audit Controls, read whole
  /// 2026-09-19) leaves what is recorded, reviewed and kept to "the
  /// regulated entity's risk assessment", and the six years of 45 CFR
  /// 164.316(b)(2)(i) covers "documentation required by paragraph (b)(1)",
  /// which neither source says includes audit-log entries. The deployment
  /// sets its own period (CLI --audit-retention-days).
  final Duration? auditRetention;

  /// Scans every file a client's resource carries before it is stored
  /// (`utils/file_refusal.dart`; OWASP ASVS 5.0.0 V5.4.3). Null, the
  /// default and the phone's case, scans nothing; the CLI sets it from
  /// --clamd-host.
  final FileScanner? fileScanner;

  /// Whether writes are refused when the disk the store and its exports
  /// live on runs short ([StorageFloor]; OWASP ASVS 5.0.0 V5.2.4). On by
  /// default; the CLI turns it off with --no-storage-floor.
  final bool keepStorageFree;

  /// Checks every password set at registration, a change or a claim
  /// against a breach corpus (OWASP ASVS 5.0.0 V6.2.12): Have I Been
  /// Pwned by default, which receives the first 5 hex characters of the
  /// password's SHA-1 and nothing else (Grey 2026-11-21). With no answer
  /// the local list alone applies. Null checks the local rules alone
  /// (tests).
  final BreachedPasswordLookup? breachedPasswords;

  /// Told when an account's password is proven or set, and when an
  /// account's password, activation or role is taken from it
  /// (`auth/password_watch.dart`): the phone app keeps its store key
  /// locked under each administrator's password. Null on the command line.
  /// The reverse proxies whose `X-Forwarded-For` is believed
  /// ([clientAddress]); none by default.
  final TrustedProxies trustedProxies;

  final PasswordWatch? passwordWatch;

  /// Whether this server serves TLS itself ([startHttps]).
  bool _servesTls = false;

  /// The floor [keepStorageFree] keeps; null when it is off.
  late final StorageFloor? storageFloor;
  late final JwtService _jwtService;
  final DateTime _startTime;
  HttpServer? _server;
  Timer? _cleanupTimer;

  /// The subscription service the router built, so the hourly cleanup can
  /// sweep finished subscriptions with it.
  SubscriptionService? _subscriptions;

  /// The live updates of the router [createRouter] built last.
  LiveUpdates? _live;

  /// The live updates' heartbeat (LiveUpdates.beat): every
  /// LiveUpdates.heartbeatSeconds, as each live Subscription's
  /// backport-heartbeat-period says.
  Timer? _heartbeatTimer;

  /// The live updates of the router [createRouter] built last, for a test.
  @visibleForTesting
  LiveUpdates? get live => _live;

  /// The audit trail's write queue, one transaction per tick; drained on
  /// stop so no audited request goes unrecorded.
  late final AuditQueue _audit = AuditQueue(dbInterface);

  /// Sends this device's access log to the receiving server set on the
  /// Administration screen (sync/audit_forwarder.dart).
  late final AuditForwarder auditForwarder = AuditForwarder(dbInterface);

  /// How often the access log is sent while the server runs, when a receiving
  /// server is set. A choice, not a specification number. IHE ITI TF-2 ITI-20
  /// 3.20.4.1.1 (profiles.ihe.net, Rev 20.2, read 2026-12-06): a forwarder
  /// "shall forward the Audit Event message to the Audit Record Repository
  /// as soon as possible". A run with nothing waiting is one count of the
  /// store and no network.
  final Duration auditForwardEvery;

  Timer? _auditForwardTimer;

  /// Sends this server's records to the same receiving server
  /// (sync/records_upload.dart, hipaa-program risk R3).
  late final RecordsUpload recordsUpload = RecordsUpload(
    dbInterface,
    sync: () => MainServerSync(
      dbInterface,
      router: syncLocalHandler(_router.call),
      // Where the in-process requests say they were made; nothing is sent
      // there.
      localBase: Uri.parse(baseUrl ?? 'https://127.0.0.1:${port ?? 0}'),
      // Its own record of the running sync, so the report of a sync someone
      // started on the Sync tab is not replaced by the next upload's; the
      // store's lease still lets only one run at a time.
      jobs: _uploadJobs,
      floor: storageFloor,
      client: uploadClient,
    ),
  );

  /// The HTTP client for the receiving server, given its pinned certificate
  /// fingerprint ([AuditForwarder.pinnedClient] when null).
  final http.Client Function(String? certificate)? uploadClient;

  /// Whether the records go to the receiving server by themselves while
  /// the server runs ([RecordsUpload.start]). False for a test that runs
  /// each upload itself ([RecordsUpload.run]).
  final bool uploadsByItself;

  final SyncJobs _uploadJobs = SyncJobs();

  /// The `\$reindex` job of this process (one at a time).
  final ReindexJobs reindexJobs = ReindexJobs();

  /// The `\$sync` job of this process (one at a time on the device: the
  /// store holds its lease). Passed in when another server in the process
  /// must see the same job: the app keeps one for every `DeviceConsole` it
  /// opens, so a sync outlives the screen's session.
  final SyncJobs syncJobs;

  /// The router [createRouter] built last: `\$sync` writes this server's
  /// side through it, so its writes reach the same Subscription service as
  /// a client's. A second router would replace that service.
  late Router _router;

  /// The router [createRouter] built last, for a test that drives the
  /// sync's local side as the server does.
  @visibleForTesting
  Handler get routerHandler => _router.call;

  /// The `\$export` jobs running in this process; ended by [stop].
  final ExportJobs exportJobs = ExportJobs();

  /// The audit queue, for a test that must see its events stored.
  AuditQueue get auditQueue => _audit;
  bool _isRunning = false;
  final StreamController<RequestLogEntry> _requestLogController =
      StreamController<RequestLogEntry>.broadcast();

  final bool devMode;

  bool get isRunning => _isRunning;
  int? get port => _server?.port;

  /// The pipeline the listening socket serves, while it serves: null
  /// before a start and from the moment a stop begins. The phone's
  /// Administration screen sends its requests here when the server runs
  /// in the same process (`DeviceConsole`), so they reach the same
  /// subscriptions, rate limits, jobs and audit queue as a client's; a
  /// second pipeline over the store bound none of the running server's
  /// websockets (console_write_reaches_subscribers_test.dart).
  Handler? get handler => _handler;
  Handler? _handler;

  /// Stream of request log entries for live monitoring.
  Stream<RequestLogEntry> get requestLog => _requestLogController.stream;

  /// Create router with all handlers
  Router createRouter() {
    // One service for the life of the router, so rest-hook delivery reuses a
    // single HTTP client rather than building one per write, and so every
    // bound websocket is visible to every write.
    final websockets = WebSocketSubscriptions();
    final live = _live = LiveUpdates(dbInterface);
    final subscriptions = SubscriptionService(
      dbInterface,
      websockets: websockets,
      live: live,
      // A record saved here goes to the receiving server at once, when one
      // is set and the server runs (sync/records_upload.dart).
      onChange: recordsUpload.changed,
    );
    _subscriptions = subscriptions;
    final router = Router()
      // Auth routes
      ..get(
        '/auth/status',
        (Request req) => authStatusHandler(
          req,
          dbInterface,
          bootstrapToken: bootstrapToken,
        ),
      )
      ..post(
        '/auth/register',
        (Request req) => registerHandler(
          req,
          dbInterface,
          _jwtService,
          authenticationEnabled: !devMode,
          bootstrapToken: bootstrapToken,
          breached: breachedPasswords,
        ),
      )
      ..post(
        '/auth/login',
        (Request req) => loginHandler(
          req,
          dbInterface,
          _jwtService,
          watch: passwordWatch,
        ),
      )
      ..post(
        '/auth/token',
        (Request req) => refreshHandler(
          req,
          dbInterface,
          _jwtService,
          baseUrl: baseUrl,
        ),
      )
      ..post(
        '/auth/revoke',
        (Request req) =>
            revokeHandler(req, dbInterface, _jwtService, live: _live),
      )
      ..post(
        '/auth/logout',
        (Request req) =>
            logoutHandler(req, dbInterface, _jwtService, live: _live),
      )
      ..get(
        '/auth/authorize',
        (Request req) => authorizeGetHandler(req, dbInterface),
      )
      ..post('/auth/authorize', (Request req) {
        final contentType = req.headers['content-type'] ?? '';
        if (contentType.contains('application/json')) {
          return authorizeJsonHandler(req, dbInterface);
        }
        return authorizePostHandler(req, dbInterface);
      })
      // The caller's own password (REVIEW-2026-09-17 A14). Under auth/,
      // so the middleware injects auth_user without requiring it; the
      // handler requires it.
      ..post(
        '/auth/password',
        (Request req) => changePasswordHandler(
          req,
          dbInterface,
          _jwtService,
          breached: breachedPasswords,
          watch: passwordWatch,
        ),
      )
      // The owner of an account an administrator created or reset sets
      // their own password (auth/owner_claim.dart). No token: the account
      // has no password that opens it yet.
      ..post(
        '/auth/claim',
        (Request req) =>
            claimHandler(req, dbInterface, breached: breachedPasswords),
      )
      // The caller's own yes, or no, to a new way to sign in to their
      // account (admin_change_handler.dart).
      ..get(
        '/auth/changes',
        (Request req) => listOwnChangesHandler(req, dbInterface),
      )
      ..post(
        '/auth/changes/<changeId>/approve',
        (Request req, String changeId) => approveOwnChangeHandler(
          req,
          changeId,
          dbInterface,
          auditForwarder,
          watch: passwordWatch,
          live: live,
        ),
      )
      ..delete(
        '/auth/changes/<changeId>',
        (Request req, String changeId) =>
            refuseOwnChangeHandler(req, changeId, dbInterface),
      )
      // A phone registers itself with a one-time code the main server showed in
      // a QR code (auth/device_join.dart). No token: the code is the
      // credential.
      ..post(
        '/auth/register-device',
        (Request req) => registerDeviceHandler(req, dbInterface),
      )
      ..post(
        '/admin/device-invitations',
        (Request req) => createDeviceInvitationHandler(req, dbInterface),
      )
      // Admin routes (protected by auth middleware — not under auth/ prefix)
      ..post('/admin/unlock/<userId>', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return unlockAccountHandler(req, id, dbInterface);
      })
      // Account management (REVIEW-2026-09-17 A14)
      ..get(
        '/admin/users',
        (Request req) => listUsersHandler(req, dbInterface),
      )
      ..post('/admin/users/<userId>/password', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return resetPasswordHandler(
          req,
          id,
          dbInterface,
          watch: passwordWatch,
        );
      })
      ..post('/admin/users/<userId>/approve', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return approveClaimHandler(req, id, dbInterface);
      })
      ..post('/admin/users/<userId>/deactivate', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return setActiveHandler(
          req,
          id,
          dbInterface,
          active: false,
          watch: passwordWatch,
          live: live,
        );
      })
      ..post('/admin/users/<userId>/activate', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return setActiveHandler(
          req,
          id,
          dbInterface,
          active: true,
          live: live,
        );
      })
      ..put('/admin/users/<userId>/role', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return setRoleHandler(req, id, dbInterface, watch: passwordWatch);
      })
      // Changes to the administrators that wait for a second one's
      // approval (admin_change_handler.dart).
      ..get(
        '/admin/changes',
        (Request req) => listAdminChangesHandler(req, dbInterface),
      )
      ..post(
        '/admin/changes/<changeId>/approve',
        (Request req, String changeId) => approveAdminChangeHandler(
          req,
          changeId,
          dbInterface,
          auditForwarder,
          watch: passwordWatch,
          live: live,
        ),
      )
      ..delete(
        '/admin/changes/<changeId>',
        (Request req, String changeId) =>
            cancelAdminChangeHandler(req, changeId, dbInterface),
      )
      ..put('/admin/users/<userId>/scopes', (Request req, String userId) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return setScopesHandler(req, id, dbInterface);
      })
      ..put('/admin/users/<userId>/can-add-people', (
        Request req,
        String userId,
      ) {
        final id = int.tryParse(userId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid user ID"}');
        }
        return setCanAddPeopleHandler(req, id, dbInterface);
      })
      // Registered apps (OWASP ASVS 5.0.0 V10.4.1; REVIEW-2026-10-17 M1)
      ..get(
        '/admin/clients',
        (Request req) => listClientsHandler(req, dbInterface),
      )
      // The router hands the segment over still percent-encoded.
      ..put('/admin/clients/<clientId>', (Request req, String clientId) {
        final id = _decodedSegment(clientId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid client_id"}');
        }
        return putClientHandler(req, id, dbInterface);
      })
      // Where this device's access log goes (sync/audit_forwarder.dart).
      ..get(
        '/admin/audit-forwarding',
        (Request req) => getAuditForwardingHandler(req, dbInterface),
      )
      ..put(
        '/admin/audit-forwarding',
        (Request req) async {
          final answer = await putAuditForwardingHandler(req, dbInterface);
          // Listen to the new receiving server, or to none.
          if (answer.statusCode == 200) unawaited(recordsUpload.restart());
          return answer;
        },
      )
      ..post(
        '/admin/audit-forwarding/change/approve',
        (Request req) async {
          final answer = await approveReceiverChangeHandler(
            req,
            dbInterface,
            auditForwarder,
          );
          if (answer.statusCode == 200) unawaited(recordsUpload.restart());
          return answer;
        },
      )
      ..delete(
        '/admin/audit-forwarding/change',
        (Request req) => cancelReceiverChangeHandler(req, dbInterface),
      )
      ..post(
        '/admin/audit-forwarding/send',
        (Request req) =>
            sendAuditForwardingHandler(req, dbInterface, auditForwarder),
      )
      // The people phones ask to sync as (auth/person_grant.dart).
      ..get(
        '/admin/phone-people',
        (Request req) => listPhonePeopleHandler(req, dbInterface),
      )
      ..post(
        '/admin/phone-people/approve',
        (Request req) =>
            approvePhonePersonHandler(req, dbInterface, live: live),
      )
      ..post(
        '/admin/phone-people/refuse',
        (Request req) => refusePhonePersonHandler(req, dbInterface, live: live),
      )
      // The values that lost in a sync, for review (Grey 2026-12-18).
      ..get(
        '/admin/sync-clashes',
        (Request req) => listSyncClashesHandler(req, dbInterface),
      )
      ..post(
        '/admin/sync-clashes/<clashId>/reviewed',
        (Request req, String clashId) =>
            reviewSyncClashHandler(req, dbInterface, clashId),
      )
      ..delete('/admin/clients/<clientId>', (Request req, String clientId) {
        final id = _decodedSegment(clientId);
        if (id == null) {
          return Response(400, body: '{"error": "Invalid client_id"}');
        }
        return deleteClientHandler(req, id, dbInterface);
      })
      // Public routes
      // R4B search.html 3.1.1.2: "All resource types: GET [base]?parameter(s)".
      // A bare GET / stays the welcome page.
      ..get(
        '/',
        (Request req) => req.url.hasQuery
            ? getSystemSearchHandler(req, dbInterface)
            : baseHandler(req),
      )
      ..get('/favicon.ico', favicoHandler)
      ..get(
        '/health',
        (Request req) => healthHandler(req, dbInterface, _startTime),
      )
      ..get(
        '/metadata',
        (Request req) => metadataHandler(
          req,
          corsEnabled: corsAllowOrigin != null,
          db: dbInterface,
        ),
      )
      ..get('/.well-known/smart-configuration', smartConfigHandler)
      // Library/$evaluate (must be before generic /<resourceType>/$validate)
      ..post(
        r'/Library/<id>/$evaluate',
        (Request req, String id) => libraryEvaluateHandler(
          req,
          id,
          dbInterface,
          deadline: programDeadline,
        ),
      )
      ..post(
        r'/Library/$evaluate',
        (Request req) => libraryEvaluateByUrlHandler(
          req,
          dbInterface,
          deadline: programDeadline,
        ),
      )
      // Validation endpoints
      ..all(
        r'/$validate',
        (Request req) => validateHandler(req, dbInterface),
      )
      ..all(
        r'/<resourceType>/$validate',
        (Request req, String resourceType) =>
            validateHandler(req, dbInterface, resourceType),
      )
      // Terminology operations
      ..get(
        r'/CodeSystem/<id>/$validate-code',
        (Request req, String id) =>
            validateCodeHandler(req, dbInterface, 'CodeSystem', id),
      )
      ..post(
        r'/CodeSystem/<id>/$validate-code',
        (Request req, String id) =>
            validateCodeHandler(req, dbInterface, 'CodeSystem', id),
      )
      ..get(
        r'/CodeSystem/$validate-code',
        (Request req) => validateCodeHandler(req, dbInterface, 'CodeSystem'),
      )
      ..post(
        r'/CodeSystem/$validate-code',
        (Request req) => validateCodeHandler(req, dbInterface, 'CodeSystem'),
      )
      ..get(
        r'/ValueSet/<id>/$validate-code',
        (Request req, String id) =>
            validateCodeHandler(req, dbInterface, 'ValueSet', id),
      )
      ..post(
        r'/ValueSet/<id>/$validate-code',
        (Request req, String id) =>
            validateCodeHandler(req, dbInterface, 'ValueSet', id),
      )
      ..get(
        r'/ValueSet/$validate-code',
        (Request req) => validateCodeHandler(req, dbInterface, 'ValueSet'),
      )
      ..post(
        r'/ValueSet/$validate-code',
        (Request req) => validateCodeHandler(req, dbInterface, 'ValueSet'),
      )
      ..get(
        r'/CodeSystem/<id>/$lookup',
        (Request req, String id) => lookupHandler(req, dbInterface, id),
      )
      ..post(
        r'/CodeSystem/<id>/$lookup',
        (Request req, String id) => lookupHandler(req, dbInterface, id),
      )
      ..get(
        r'/CodeSystem/$lookup',
        (Request req) => lookupHandler(req, dbInterface),
      )
      ..post(
        r'/CodeSystem/$lookup',
        (Request req) => lookupHandler(req, dbInterface),
      )
      // ValueSet $expand
      ..get(
        r'/ValueSet/<id>/$expand',
        (Request req, String id) => expandHandler(req, dbInterface, id),
      )
      ..post(
        r'/ValueSet/<id>/$expand',
        (Request req, String id) => expandHandler(req, dbInterface, id),
      )
      ..get(
        r'/ValueSet/$expand',
        (Request req) => expandHandler(req, dbInterface),
      )
      ..post(
        r'/ValueSet/$expand',
        (Request req) => expandHandler(req, dbInterface),
      )
      // NamingSystem $preferred-id
      ..get(
        r'/NamingSystem/$preferred-id',
        (Request req) => preferredIdHandler(req, dbInterface),
      )
      ..post(
        r'/NamingSystem/$preferred-id',
        (Request req) => preferredIdHandler(req, dbInterface),
      )
      // ConceptMap $translate
      ..get(
        r'/ConceptMap/<id>/$translate',
        (Request req, String id) => translateHandler(req, dbInterface, id),
      )
      ..post(
        r'/ConceptMap/<id>/$translate',
        (Request req, String id) => translateHandler(req, dbInterface, id),
      )
      ..get(
        r'/ConceptMap/$translate',
        (Request req) => translateHandler(req, dbInterface),
      )
      ..post(
        r'/ConceptMap/$translate',
        (Request req) => translateHandler(req, dbInterface),
      )
      // CodeSystem $subsumes
      ..get(
        r'/CodeSystem/<id>/$subsumes',
        (Request req, String id) => subsumesHandler(req, dbInterface, id),
      )
      ..post(
        r'/CodeSystem/<id>/$subsumes',
        (Request req, String id) => subsumesHandler(req, dbInterface, id),
      )
      ..get(
        r'/CodeSystem/$subsumes',
        (Request req) => subsumesHandler(req, dbInterface),
      )
      ..post(
        r'/CodeSystem/$subsumes',
        (Request req) => subsumesHandler(req, dbInterface),
      )
      // Backup/Restore endpoints
      ..post(
        r'/$reindex',
        (Request req) => reindexKickoffHandler(req, dbInterface, reindexJobs),
      )
      ..get(
        r'/$reindex-status',
        (Request req) => reindexStatusHandler(req, reindexJobs),
      )
      ..post(
        r'/$sync',
        (Request req) => syncKickoffHandler(
          req,
          db: dbInterface,
          jobs: syncJobs,
          // As the automatic upload ([recordsUpload]), under the record of
          // the sync someone started ([syncJobs]).
          sync: () => MainServerSync(
            dbInterface,
            router: syncLocalHandler(_router.call),
            localBase: Uri.parse(baseUrl ?? 'https://127.0.0.1:${port ?? 0}'),
            jobs: syncJobs,
            floor: storageFloor,
            client: uploadClient,
          ),
        ),
      )
      // The level above's side of a sync (sync/upper_side.dart): what a
      // phone, or the ground server, sends up, settled here; and the
      // current records it takes down.
      ..post(
        r'/$sync-up',
        (Request req) => syncUpHandler(
          req,
          db: dbInterface,
          router: syncLocalHandler(_router.call),
          clock: syncClock,
        ),
      )
      ..post(
        r'/$sync-down',
        (Request req) => syncDownHandler(
          req,
          db: dbInterface,
          router: syncLocalHandler(_router.call),
        ),
      )
      // The servers a sync completed with, for the Administration screen.
      ..get(
        '/admin/sync-peers',
        (Request req) => syncPeersHandler(req, dbInterface),
      )
      // Every stored SearchParameter and the store's indexing by it, for
      // the Administration screen's Search index tab.
      ..get(
        '/admin/search-parameters',
        (Request req) => searchParametersHandler(req, dbInterface),
      )
      ..get(
        r'/$sync-status',
        (Request req) => syncStatusHandler(req, syncJobs, dbInterface),
      )
      ..post(r'/$backup', (Request req) => backupHandler(req, dbInterface))
      ..post(
        r'/$restore',
        (Request req) async {
          final restored = await restoreHandler(
            req,
            dbInterface,
            authenticationEnabled: !devMode,
            fileScanner: fileScanner,
          );
          // What each phone holds is now settled by a sync, not by the
          // events since: every live socket closes (review of 2026-12-21).
          if (restored.statusCode < 300) {
            await live.closeEverything(
              LiveClose.storeRestored,
              'store restored',
            );
            // And the receiving server is settled with what was restored.
            unawaited(recordsUpload.run());
          }
          return restored;
        },
      )
      // FHIRPath endpoint - supports GET and POST
      ..get(
        r'/$fhirpath',
        (Request req) =>
            fhirPathHandler(req, dbInterface, deadline: programDeadline),
      )
      ..post(
        r'/$fhirpath',
        (Request req) =>
            fhirPathHandler(req, dbInterface, deadline: programDeadline),
      )
      // CQL endpoint (convenience)
      ..post(
        r'/$cql',
        (Request req) =>
            cqlHandler(req, dbInterface, deadline: programDeadline),
      )
      // Immunization forecasting (Cicada)
      ..post(
        r'/$immds-forecast',
        (Request req) => immdsForecastHandler(req, dbInterface),
      )
      ..post(
        r'/$immds-forecast-who',
        (Request req) => immdsForecastWhoHandler(req, dbInterface),
      )
      // Websocket channel for Subscription. R4 subscription.html: the client
      // connects here, sends `bind :id`, and the server answers `bound :id`.
      ..get('/ws', websocketHandler(websockets, dbInterface, live: live))
      // Live updates (Subscriptions R5 Backport STU 1.1.0): the token a
      // websocket binds with.
      ..get(
        r'/Subscription/<id>/$get-ws-binding-token',
        (Request req, String id) =>
            liveBindingTokenHandler(req, id, dbInterface, live),
      )
      ..post(
        r'/Subscription/<id>/$get-ws-binding-token',
        (Request req, String id) =>
            liveBindingTokenHandler(req, id, dbInterface, live),
      )
      ..get(
        r'/Subscription/<id>/$status',
        (Request req, String id) => liveStatusHandler(req, id, dbInterface),
      )
      ..post(
        r'/Subscription/<id>/$status',
        (Request req, String id) => liveStatusHandler(req, id, dbInterface),
      )
      // Mapping/Transform endpoint
      ..post(
        r'/$transform',
        (Request req) =>
            mappingHandler(req, dbInterface, deadline: programDeadline),
      )
      // Bulk Data Export endpoints
      ..get(
        r'/$export',
        (Request req) => exportKickoffHandler(
          req,
          dbInterface,
          exportDir,
          jobs: exportJobs,
        ),
      )
      ..get(
        r'/Group/<groupId>/$export',
        (Request req, String groupId) => exportKickoffHandler(
          req,
          dbInterface,
          exportDir,
          exportLevel: 'group',
          groupId: groupId,
          jobs: exportJobs,
        ),
      )
      ..get(
        r'/Patient/$export',
        (Request req) => exportKickoffHandler(
          req,
          dbInterface,
          exportDir,
          exportLevel: 'patient',
          jobs: exportJobs,
        ),
      )
      ..get(
        r'/$export-poll-status/<jobId>',
        (Request req, String jobId) => exportStatusHandler(
          req,
          dbInterface,
          jobId,
          retention: exportRetention,
        ),
      )
      ..delete(
        r'/$export-poll-status/<jobId>',
        (Request req, String jobId) =>
            exportDeleteHandler(req, dbInterface, exportDir, jobId),
      )
      ..get(
        r'/$export-file/<jobId>/<fileName>',
        (Request req, String jobId, String fileName) =>
            exportFileHandler(req, dbInterface, exportDir, jobId, fileName),
      )
      // $document operation on Composition
      ..get(
        r'/Composition/<id>/$document',
        (Request req, String id) => documentHandler(req, id, dbInterface),
      )
      // $everything operation (before history to avoid /<type>/<id>/_history match)
      ..get(
        r'/<compartmentType>/<id>/$everything',
        (Request req, String compartmentType, String id) =>
            everythingHandler(req, compartmentType, id, dbInterface),
      )
      // $meta operations (before history to avoid /<type>/<id>/_history match)
      ..get(
        r'/<resourceType>/<id>/$meta',
        (Request req, String resourceType, String id) =>
            metaHandler(req, resourceType, id, dbInterface),
      )
      ..post(
        r'/<resourceType>/<id>/$meta-add',
        (Request req, String resourceType, String id) => metaAddHandler(
          req,
          resourceType,
          id,
          dbInterface,
          subscriptions: subscriptions,
        ),
      )
      ..post(
        r'/<resourceType>/<id>/$meta-delete',
        (Request req, String resourceType, String id) => metaDeleteHandler(
          req,
          resourceType,
          id,
          dbInterface,
          subscriptions: subscriptions,
        ),
      )
      // History endpoints (must come before resource endpoints to match
      // correctly)
      ..get(
        '/<resourceType>/<id>/_history/<vid>',
        (Request req, String resourceType, String id, String vid) =>
            vreadResourceHandler(req, resourceType, id, vid, dbInterface),
      )
      ..get(
        '/<resourceType>/<id>/_history',
        (Request req, String resourceType, String id) =>
            resourceHistoryHandler(req, resourceType, id, dbInterface),
      )
      ..get(
        '/<resourceType>/_history',
        (Request req, String resourceType) =>
            typeHistoryHandler(req, resourceType, dbInterface),
      )
      ..get(
        '/_history',
        (Request req) => systemHistoryHandler(req, dbInterface),
      )
      // Compartment search (3-segment: /Patient/123/Observation)
      // Must come after _history routes so /<type>/<id>/_history matches first
      ..get(
        '/<compartmentType>/<compartmentId>/<resourceType>',
        (
          Request req,
          String compartmentType,
          String compartmentId,
          String resourceType,
        ) =>
            compartmentSearchHandler(
          req,
          compartmentType,
          compartmentId,
          resourceType,
          dbInterface,
        ),
      )
      // System-level POST search (before bundle handler)
      ..post(
        '/_search',
        (Request req) => postSystemSearchHandler(req, dbInterface),
      )
      // Transaction/Batch endpoint
      ..post(
        '/',
        (Request req) => bundleHandler(
          req,
          dbInterface,
          subscriptions: subscriptions,
          fileScanner: fileScanner,
        ),
      )
      // Resource CRUD endpoints
      ..get(
        '/<resourceType>',
        (Request req, String resourceType) =>
            getResourcesHandler(req, resourceType, dbInterface),
      )
      // POST-based search (must come before generic POST /<resourceType>)
      ..post(
        '/<resourceType>/_search',
        (Request req, String resourceType) =>
            postSearchHandler(req, resourceType, dbInterface),
      )
      ..post(
        '/<resourceType>',
        (Request req, String resourceType) => postResourceHandler(
          req,
          resourceType,
          dbInterface,
          subscriptions: subscriptions,
          fileScanner: fileScanner,
        ),
      )
      ..get(
        '/<resourceType>/<id>',
        (Request req, String resourceType, String id) =>
            getResourceByIdHandler(req, resourceType, id, dbInterface),
      )
      // Conditional update, PUT /<type>?criteria (REVIEW-2026-09-17 C2)
      ..put(
        '/<resourceType>',
        (Request req, String resourceType) => conditionalUpdateHandler(
          req,
          resourceType,
          dbInterface,
          subscriptions: subscriptions,
          fileScanner: fileScanner,
        ),
      )
      ..put(
        '/<resourceType>/<id>',
        (Request req, String resourceType, String id) => putResourceHandler(
          req,
          resourceType,
          id,
          dbInterface,
          subscriptions: subscriptions,
          fileScanner: fileScanner,
        ),
      )
      ..patch(
        '/<resourceType>/<id>',
        (Request req, String resourceType, String id) => patchResourceHandler(
          req,
          resourceType,
          id,
          dbInterface,
          subscriptions: subscriptions,
          fileScanner: fileScanner,
        ),
      )
      ..delete(
        '/<resourceType>/<id>',
        (Request req, String resourceType, String id) => deleteResourceHandler(
          req,
          resourceType,
          id,
          dbInterface,
          subscriptions: subscriptions,
        ),
      )
      ..delete(
        '/<resourceType>',
        (Request req, String resourceType) => conditionalDeleteHandler(
          req,
          resourceType,
          dbInterface,
          subscriptions: subscriptions,
        ),
      );

    _router = router;
    return router;
  }

  /// What `\$sync` sends its requests to on this server: [router] inside
  /// the same audit, scope check, storage floor and error handling a
  /// client's request goes through, with the caller who started the sync
  /// in place of a token (each request carries its claims as `auth_user`).
  /// Straight to the router, a sync started with a read-only `system/`
  /// token wrote here, and nothing it wrote was audited (review of PR
  /// #110, both reproduced).
  Handler syncLocalHandler(Handler router) {
    Middleware asCaller() => (inner) => (request) async {
          final claims = request.context['auth_user'];
          final principal = Principal.of(request);
          if (claims is! Map<String, dynamic> || principal == null) {
            return outcomeResponse(
              401,
              'login',
              r'A $sync request here carried no caller.',
            );
          }
          final refused = await authorizeRequestOf(
            principal,
            request.method,
            request.url.path,
            dbInterface,
          );
          // The person whose writes these are, when the caller is one
          // (`FhirAntDb.versionSavers`), and nobody's otherwise: a sync
          // started by a request runs in that request's zone, and what it
          // takes down from above was not saved by whoever started it.
          final person = claims['person_id'];
          final Response response;
          if (refused != null) {
            response = refused;
          } else {
            response = await runZoned(
              () async => inner(request),
              zoneValues: {savedByZoneKey: person is String ? person : null},
            );
          }
          return response.change(context: {auditAgentKey: claims});
        };
    return const Pipeline()
        .addMiddleware(auditMiddleware(dbInterface, queue: _audit))
        .addMiddleware(asCaller())
        .addMiddleware(
          storageFloor == null
              ? (inner) => inner
              : storageFloorMiddleware(storageFloor!),
        )
        .addMiddleware(_uncaughtErrorMiddleware())
        .addHandler(router);
  }

  /// Create pipeline with middleware
  Handler createHandler(Router router) {
    // Two limiters. The general one runs BEFORE authentication and audit:
    // it used to run last, so an unauthenticated flood paid a signature
    // check, a revocation query and an AuditEvent write per request before
    // it was ever counted (REVIEW-2026-09-06 finding 11). The credential
    // endpoints get their own, much tighter, bucket.
    // Storage that drops addresses whose window has passed; the package's
    // own never does (REVIEW-2026-10-06 finding 15).
    final generalLimiter = ShelfRateLimiter(
      storage: ExpiringMemStorage(),
      duration: rateLimitDuration,
      maxRequests: maxRequests,
    );
    final authLimiter = ShelfRateLimiter(
      storage: ExpiringMemStorage(),
      duration: rateLimitDuration,
      maxRequests: authMaxRequests,
    );

    var pipeline = const Pipeline()
        // Must run first: pins the client identity to the real connection
        // address so logging and rate limiting can't be fooled by a spoofed
        // X-Forwarded-For header.
        .addMiddleware(_trustedClientIpMiddleware())
        .addMiddleware(
          hstsMiddleware(servesTls: () => _servesTls, proxies: trustedProxies),
        )
        .addMiddleware(_logRequestsMiddleware())
        .addMiddleware(
          corsMiddleware(config: CorsConfig(allowOrigin: corsAllowOrigin)),
        )
        .addMiddleware(generalLimiter.rateLimiter())
        // Before authentication and the audit: an oversized body is refused
        // before it costs anything, as a flood is.
        .addMiddleware(bodyLimitMiddleware(maxRequestBody))
        .addMiddleware(contentTypeMiddleware())
        .addMiddleware(contentNegotiationMiddleware())
        .addMiddleware(_onPaths(_credentialPaths, authLimiter.rateLimiter()));

    // The audit step runs OUTSIDE the auth check, so a request the check
    // refuses is still recorded; inside it, a refused token, a deactivated
    // account and a missing scope left no record (measured 2026-09-21: 0
    // records each, 1 for the allowed control). The auth check names who it
    // established on the response (auditAgentKey).
    pipeline =
        pipeline.addMiddleware(auditMiddleware(dbInterface, queue: _audit));
    if (devMode) {
      pipeline = pipeline.addMiddleware(_devModeMiddleware());
    } else {
      pipeline =
          pipeline.addMiddleware(authMiddleware(_jwtService, dbInterface));
    }

    return pipeline
        // Inside the auth check, which establishes the caller it reads
        // (REVIEW-2026-10-17 finding 12).
        .addMiddleware(redactSubscriptionHeaders())
        // Inside the auth check too, for the same reason (finding 16).
        .addMiddleware(noStoreForAuthenticated())
        // Inside the auth check as well: a caller with no credential is
        // told nothing about the disk.
        .addMiddleware(
          storageFloor == null
              ? (inner) => inner
              : storageFloorMiddleware(storageFloor!),
        )
        .addMiddleware(_uncaughtErrorMiddleware())
        .addHandler(router.call);
  }

  /// An exception that escapes a handler is answered as a 500
  /// OperationOutcome and logged by its type, never by its message: shelf's
  /// own fallback was a plain-text 500 that skipped the request log line
  /// (REVIEW-2026-09-08 row 47). Innermost, so the audit and request-log
  /// middleware see the response like any other.
  Middleware _uncaughtErrorMiddleware() {
    return (Handler innerHandler) {
      return (Request request) async {
        try {
          return await innerHandler(request);
        } on HijackException {
          rethrow;
        } catch (e, stackTrace) {
          FhirantLogging().logError(
            'Unhandled ${e.runtimeType} in ${request.method} '
            '${_redactUri(request.requestedUri)}',
            e,
            stackTrace,
          );
          return Response.internalServerError(
            body: jsonEncode({
              'resourceType': 'OperationOutcome',
              'issue': [
                {
                  'severity': 'fatal',
                  'code': 'exception',
                  'diagnostics': 'Internal error',
                }
              ],
            }),
            headers: {'Content-Type': 'application/fhir+json'},
          );
        }
      };
    };
  }

  /// The endpoints that take a password or exchange a code.
  static const _credentialPaths = {
    'auth/login',
    'auth/authorize',
    'auth/token',
    'auth/register',
    // Takes a password from anyone, and hashes it (account_handler.dart).
    'auth/claim',
    // Takes a one-time code from anyone (auth/device_join.dart).
    'auth/register-device',
  };

  /// Applies [inner] only to requests whose path is in [paths].
  static Middleware _onPaths(Set<String> paths, Middleware inner) {
    return (Handler next) {
      final limited = inner(next);
      return (Request request) =>
          paths.contains(request.url.path) ? limited(request) : next(request);
    };
  }

  /// Start the server with HTTP
  Future<void> startHttp(int port) async {
    if (_isRunning) return;

    final router = createRouter();
    final handler = createHandler(router);

    _server = await shelf_io.serve(
      handler,
      InternetAddress.anyIPv4,
      port,
    );

    _servesTls = false;
    _isRunning = true;
    _handler = handler;
    _startCleanupTimer();
    FhirantLogging().logInfo(
      'Server started at http://${_server!.address.address}:${_server!.port}',
    );
    if (devMode) {
      FhirantLogging()
          .logWarning('WARNING: Dev mode enabled — authentication is disabled');
    }
  }

  /// Start the server with HTTPS if cert/key available
  Future<void> startHttps(
    int port,
    String privateKeyPem,
    String certificatePem,
  ) async {
    if (_isRunning) return;

    final router = createRouter();
    final handler = createHandler(router);

    final securityContext = SecurityContext()
      ..useCertificateChainBytes(certificatePem.codeUnits)
      ..usePrivateKeyBytes(privateKeyPem.codeUnits);

    _server = await shelf_io.serve(
      handler,
      InternetAddress.anyIPv4,
      port,
      securityContext: securityContext,
    );

    _servesTls = true;
    _isRunning = true;
    _handler = handler;
    _startCleanupTimer();
    FhirantLogging().logInfo(
      'Server started at https://${_server!.address.address}:${_server!.port}',
    );
    if (devMode) {
      FhirantLogging()
          .logWarning('WARNING: Dev mode enabled — authentication is disabled');
    }
  }

  /// Stop the server
  Future<void> stop() async {
    if (!_isRunning) return;

    _handler = null;
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
    _auditForwardTimer?.cancel();
    _auditForwardTimer = null;
    await recordsUpload.stop();
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    // Each phone syncs when the server is back.
    await _live?.closeEverything(LiveClose.serverStopping, 'server stopping');
    // An upload going on writes to the store: it ends before the store
    // can be closed, or is left to its lease after a minute.
    await recordsUpload.idle.timeout(
      const Duration(minutes: 1),
      onTimeout: () =>
          FhirantLogging().logWarning('Stopping with a records upload running'),
    );
    // Queued notifications get a moment to go out; what a dead subscriber
    // still holds after that is logged and lost, which the spec allows ("The
    // server may retry the notification a fixed number of times").
    final subscriptions = _subscriptions;
    if (subscriptions != null) {
      await subscriptions.drain().timeout(
            const Duration(seconds: 5),
            onTimeout: () => FhirantLogging().logWarning(
              'Stopping with ${subscriptions.queued} subscription '
              'notification(s) still queued',
            ),
          );
    }
    // The listener closes first and in-flight requests get five seconds to
    // finish, so what they audit is still drained below; a request finishing
    // during a forced close used to be audited into a queue nobody drained.
    final server = _server!;
    try {
      await server.close().timeout(const Duration(seconds: 5));
    } on TimeoutException {
      await server.close(force: true);
    }
    // No request is left to kick one off; each running export ends at its
    // next type and is failed with the reason, before the store closes
    // under it.
    await exportJobs.stop();
    await _audit.drain();
    // SQLite's advice (lang_analyze.html, read 2026-09-06) is to run PRAGMA
    // optimize "just before closing each database connection"; this is the
    // last moment the server has the connection's query history.
    await dbInterface.optimizeStatistics();
    _server = null;
    _isRunning = false;
    await _requestLogController.close();
    FhirantLogging().logInfo('Server stopped');
  }

  /// Start periodic cleanup of expired revoked tokens and finished
  /// subscriptions (every hour).
  void _startCleanupTimer() {
    // An export runs as a future in this process, so one that was pending or
    // in progress when the last process ended will never finish; say so
    // rather than answering 202 for ever. Then clear what has expired.
    unawaited(_reconcileExports(atStart: true));
    _cleanupTimer =
        Timer.periodic(const Duration(hours: 1), (_) => hourlyCleanup());
    // Once now, then as records change here or there
    // (sync/records_upload.dart).
    if (uploadsByItself) {
      unawaited(
        recordsUpload.start().catchError((Object e, StackTrace st) {
          FhirantLogging().logError('Records upload did not start', e, st);
        }),
      );
    }
    _heartbeatTimer = Timer.periodic(
      const Duration(seconds: LiveUpdates.heartbeatSeconds),
      (_) => unawaited(
        (_live?.beat() ?? Future<void>.value())
            .catchError((Object e, StackTrace st) {
          FhirantLogging().logError('Live update heartbeat failed', e, st);
        }),
      ),
    );
    _auditForwardTimer = Timer.periodic(auditForwardEvery, (_) {
      unawaited(
        auditForwarder.run().catchError((Object e, StackTrace st) {
          FhirantLogging().logError('Access log send failed', e, st);
          return AuditForwardResult(error: '$e');
        }),
      );
    });
  }

  /// The hourly sweep. Every step runs on its own: one that throws is
  /// logged and the rest still run, and nothing reaches the timer. The
  /// steps used to be awaited straight in the `Timer.periodic` callback,
  /// where one "database is locked" was an unhandled exception and the CLI
  /// exited 255 (REVIEW-2026-09-17 S2, `tool/review_2026-09-17/timer_error.log`).
  @visibleForTesting
  Future<void> hourlyCleanup() async {
    final steps = <(String, Future<void> Function())>[
      ('revoked tokens', dbInterface.cleanupRevokedTokens),
      // Used and expired authorization codes. The method existed and
      // nothing called it, so the table grew by a row per authorize for
      // ever (REVIEW-2026-09-08 row 38).
      ('authorization codes', dbInterface.cleanupAuthorizationCodes),
      ('exports', _reconcileExports),
      // Planner statistics for tables that have grown 10-fold since they
      // were last analysed (PRAGMA optimize); a no-op otherwise.
      ('planner statistics', dbInterface.optimizeStatistics),
      // $backup and $restore temporary copies nothing will read again
      // (backup_handler.dart, deleteStaleBackupDirs).
      (
        'stale backup copies',
        () async => deleteStaleBackupDirs(Directory.systemTemp),
      ),
      // The current resources' size the storage floor keeps room for,
      // summed again so updates and deletes since are counted.
      ('storage floor', () async => storageFloor?.refresh()),
      // Subscription.end's definition in R4 profiles-resources.json,
      // verbatim: "The time for the server to turn the subscription off."
      // Delivery already honours it, but without a sweep the STORED status
      // stays `active` until some unrelated write triggers an evaluation,
      // and a client reading the resource on a quiet server is told
      // `active` about a subscription that is finished.
      ('expired subscriptions', () async => _subscriptions?.sweepExpired()),
      // AuditEvents past the retention, with their history and index rows.
      (
        'audit events past retention',
        () async {
          final retention = auditRetention;
          if (retention == null) return;
          var cutoff = DateTime.now().toUtc().subtract(retention);
          // A record not yet sent to the receiving server stays, whatever its
          // age: ITI-20 3.20.4.1.1 lets a forwarder delete its copy only "after
          // this record has been transmitted" (sync/audit_forwarder.dart).
          final forwarding = await dbInterface.auditForwarding();
          if (forwarding != null) {
            final unsent =
                await dbInterface.oldestAuditEventAfter(forwarding.sentThrough);
            if (unsent != null) {
              final keep =
                  DateTime.fromMillisecondsSinceEpoch(unsent, isUtc: true);
              if (keep.isBefore(cutoff)) cutoff = keep;
            }
          }
          final removed =
              await dbInterface.fhirDao.purgeResourcesLastUpdatedBefore(
            R4ResourceType.AuditEvent,
            cutoff,
          );
          await dbInterface.pruneAuditOutbox();
          if (removed > 0) {
            FhirantLogging().logInfo(
              'Removed $removed AuditEvent(s) older than '
              '${retention.inDays} days',
            );
          }
        }
      ),
    ];
    for (final (name, step) in steps) {
      try {
        await step();
      } catch (e, st) {
        FhirantLogging().logError('Hourly cleanup of $name failed', e, st);
      }
    }
  }

  /// Fails the export jobs no process is running (at start) and sweeps the
  /// expired ones. Errors are logged, never thrown into the timer.
  Future<void> _reconcileExports({bool atStart = false}) async {
    try {
      if (atStart) {
        final failed = await dbInterface.failStaleExportJobs(
          'The server restarted before this export finished; request it '
          'again.',
        );
        if (failed > 0) {
          FhirantLogging().logWarning(
            '$failed export job(s) were still running at the last shutdown '
            'and are now marked failed',
          );
        }
      }
      await sweepExpiredExports(
        dbInterface,
        exportDir,
        retention: exportRetention,
      );
    } catch (e, st) {
      FhirantLogging().logError('Export reconciliation failed', e, st);
    }
  }

  /// Middleware that bypasses authentication in dev mode.
  ///
  /// Injects a synthetic admin auth_user into every request so that
  /// downstream middleware (audit, scope enforcement) still functions.
  ///
  /// Account management (`/admin/*`) is refused, 403, as registration is:
  /// with no one authenticated, the synthetic admin would let anyone on the
  /// network reset an account's password, reactivate it or raise its role,
  /// and Secure mode later trusts those accounts (REVIEW-2026-09-08 row 13;
  /// REVIEW-2026-10-17, phone run).
  Middleware _devModeMiddleware() {
    return (Handler innerHandler) {
      return (Request request) async {
        if (request.url.path == 'admin' ||
            request.url.path.startsWith('admin/')) {
          return Response(
            403,
            body: jsonEncode({
              'error': 'Account management is disabled while '
                  'authentication is off; accounts are provisioned by the '
                  'administrator.',
            }),
            headers: {'Content-Type': 'application/json'},
          );
        }
        final devUser = <String, dynamic>{
          'sub': 'dev-mode',
          'username': 'dev-mode',
          'role': 'admin',
          'scopes': ['system/*.*'],
        };
        final updatedRequest = request.change(
          context: {'auth_user': devUser, authenticationOffKey: true},
        );
        return (await innerHandler(updatedRequest))
            .change(context: {auditAgentKey: devUser});
      };
    };
  }

  /// Overwrites any incoming `X-Forwarded-For` header with the client's
  /// address: the real TCP connection address, or, when that is one of
  /// [trustedProxies], the address that proxy forwarded ([clientAddress]).
  ///
  /// `shelf_rate_limiter` (and our request logging) key on `X-Forwarded-For`,
  /// falling back to the connection address only when that header is absent.
  /// Since a client can send any `X-Forwarded-For` it likes, an attacker could
  /// rotate the header to get a fresh rate-limit bucket per request and defeat
  /// brute-force/DoS protection — including on `/auth/login`. Pinning the header
  /// to the connection address (available as `HttpConnectionInfo`) removes that
  /// bypass for fhirant's direct on-device/LAN deployments.
  ///
  /// Behind a reverse proxy the connection address is always the proxy's,
  /// so the proxy is named in [trustedProxies] and only the entries it and
  /// other named proxies appended are read; with none named (the default),
  /// the header is never read.
  Middleware _trustedClientIpMiddleware() {
    return (Handler innerHandler) {
      return (Request request) {
        final info = request.context['shelf.io.connection_info'];
        if (info is HttpConnectionInfo) {
          return innerHandler(
            request.change(
              headers: {
                'x-forwarded-for': clientAddress(
                  info.remoteAddress,
                  request.headers['x-forwarded-for'],
                  trustedProxies,
                ),
              },
            ),
          );
        }
        // No connection info to derive a real address from, so there is
        // nothing to trust — but the header cannot simply be removed either:
        // the rate limiter keys on it and casts the connection info
        // unconditionally, so its absence is a crash rather than a fallback.
        // Overwrite it with a sentinel instead. Every request that arrives
        // this way shares one rate-limit bucket, which throttles them together
        // rather than letting a caller pick their own bucket by choosing a
        // value.
        return innerHandler(
          request.change(headers: {'x-forwarded-for': 'unknown'}),
        );
      };
    };
  }

  /// Returns [uri] reduced to its shape: identifiers replaced by placeholders
  /// in the path, and every query parameter value replaced too.
  ///
  /// `/Patient/abc?name=Faulkenberry` becomes
  /// `/Patient/{id}?name=[redacted]`.
  ///
  /// This file is a debug log, not the audit trail. Who touched which record,
  /// when, and to what effect is recorded as a FHIR AuditEvent inside the
  /// encrypted database, which is where ISO 27789 wants it and where it is
  /// protected. Repeating the record identity out here would duplicate
  /// protected content into an unprotected place, and adds nothing the
  /// AuditEvent does not already hold.
  ///
  /// What is left is what this log is actually for: which operation, against
  /// which resource type, with what outcome and how long it took.
  static String _redactUri(Uri uri) {
    final segments = uri.pathSegments;
    final shaped = <String>[];
    for (var i = 0; i < segments.length; i++) {
      final segment = segments[i];
      // The segment after a resource type is that resource's id; the segment
      // after _history is a version id. Operations ($…) and the parameter
      // segments themselves are structure, not identity, so they stay.
      final followsType = i > 0 &&
          segments[i - 1].isNotEmpty &&
          _isResourceType(segments[i - 1]);
      final followsHistory = i > 0 && segments[i - 1] == '_history';
      if (segment.startsWith(r'$') || segment.startsWith('_')) {
        shaped.add(segment);
      } else if (followsHistory) {
        shaped.add('{vid}');
      } else if (followsType) {
        shaped.add('{id}');
      } else {
        shaped.add(segment);
      }
    }

    final path = '/${shaped.join('/')}';
    if (uri.query.isEmpty) return path;
    final redacted =
        uri.queryParametersAll.keys.map((name) => '$name=[redacted]').join('&');
    return '$path?$redacted';
  }

  /// Whether [segment] looks like a FHIR resource type, which is the signal
  /// that whatever follows it is an identifier.
  static bool _isResourceType(String segment) =>
      segment[0].toUpperCase() == segment[0] &&
      segment[0].toLowerCase() != segment[0];

  /// Middleware for logging
  Middleware _logRequestsMiddleware() {
    return (Handler innerHandler) {
      return (Request request) async {
        final startTime = DateTime.now();
        final response = await innerHandler(request);
        final duration = DateTime.now().difference(startTime);

        final clientIp = request.headers['x-forwarded-for'] ??
            (request.context['shelf.io.connection_info'] as HttpConnectionInfo?)
                ?.remoteAddress
                .address ??
            'Unknown';

        // Log the request using platform-agnostic logging.
        //
        // The URI is reduced to its shape first — see [_redactUri]. The
        // record identity belongs to the AuditEvent in the encrypted
        // database, not to a plaintext file beside it.
        FhirantLogging().logInfo(
          '${request.method} ${_redactUri(request.requestedUri)} - '
          '${response.statusCode} (${duration.inMilliseconds}ms) '
          'from $clientIp',
        );

        // Emit to the request log stream for live monitoring
        if (!_requestLogController.isClosed) {
          _requestLogController.add(
            RequestLogEntry(
              timestamp: startTime,
              method: request.method,
              // The shape, as the log line: the card used to carry the
              // path with its ids (REVIEW-2026-09-08 row 46).
              path: _redactUri(request.requestedUri),
              statusCode: response.statusCode,
              durationMs: duration.inMilliseconds,
              clientIp: clientIp,
            ),
          );
        }

        return response;
      };
    };
  }
}

/// [segment] percent-decoded, or null when it is not valid percent-encoding.
/// `Uri.decodeComponent` throws an ArgumentError for `%zz` or a lone `%`,
/// and a FormatException for a broken UTF-8 sequence (`%C3`; measured
/// 2026-11-22). Through shelf neither arrives (it re-escapes a stray `%`
/// and refuses a broken sequence before routing, measured the same day);
/// the catch keeps a direct caller from a 500.
String? _decodedSegment(String segment) {
  try {
    return Uri.decodeComponent(segment);
  } catch (_) {
    return null;
  }
}
