import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show TlsIdentity, certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/password_watch.dart';
import 'package:fhirant_server/src/fhirant_server.dart';
import 'package:fhirant_server/src/handlers/sync_handler.dart' show syncPeerKey;
import 'package:fhirant_server/src/services/disk_space.dart';
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/utils/breached_passwords.dart';
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

const testJwtSecret = 'test-secret';

/// Creates an authenticated request with required headers for the test
/// pipeline.
///
/// The X-Forwarded-For header is required because shelf_rate_limiter's
/// key generator crashes when shelf.io.connection_info is absent (as in tests).
Request testRequest(
  String method,
  String path, {
  String? body,
  Map<String, String>? headers,
  String? authToken,
}) {
  final allHeaders = <String, String>{
    'x-forwarded-for': '127.0.0.1',
    ...?headers,
  };
  if (authToken != null) {
    allHeaders['authorization'] = 'Bearer $authToken';
  }

  return Request(
    method,
    Uri.parse('http://localhost:8080$path'),
    body: body,
    headers: allHeaders,
  );
}

/// Polls export job [jobId]'s status until it is no longer 202 and returns
/// that response, or throws after [timeout].
///
/// The export runs in the background, so how long it takes depends on the
/// machine's load. A fixed 100 polls 50 ms apart (5 s) ran out in a full
/// suite run (measured 2026-10-18: export_binary_test saw only 202s in 1 of
/// 6 runs); the export tests that already polled to a deadline used 20 s.
Future<Response> pollExport(
  Handler handler,
  String jobId, {
  String? authToken,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final r = await handler(
      testRequest('GET', '/\$export-poll-status/$jobId', authToken: authToken),
    );
    if (r.statusCode != 202) return r;
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Export $jobId still answered 202 after $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// A token for an account that EXISTS in [db].
///
/// The auth middleware finds the account a token names by its key
/// (`sub`, `User.accountKey`) and reads the role, scopes and patient
/// context from it, so a token for no row is refused. This creates the
/// account on first use with [role], [scopes] and [patientId], reuses it by
/// [username] after, and mints its token. On reuse the account's role
/// stands: the token carries none. The token's scope is [scopes], which the
/// middleware narrows to what the account holds. [issuer] is the server's
/// `baseUrl` when it was built with one: its tokens' `iss` and `aud`.
Future<String> issueTestToken(
  FhirAntDb db, {
  String username = 'testuser',
  String role = 'clinician',
  List<String>? scopes,
  String? patientId,
  String? issuer,
}) async {
  final existing = await db.getUserByUsername(username);
  final user = existing ??
      (await db.getUserById(
        await db.createUser(
          username: username,
          passwordHash: 'not-a-hash',
          salt: 'not-a-salt',
          role: role,
          scopes: scopes == null ? null : jsonEncode(scopes),
          patientId: patientId,
        ),
      ))!;
  return JwtService(testJwtSecret, issuer: issuer).generateToken(
    subject: user.accountKey,
    scopes: scopes,
    generation: user.tokenGeneration,
  );
}

/// A token for a server or phone signed in as itself, registered in [db]
/// as the device [clientId] with [scopes]: an app's own token, which has
/// no account behind it.
Future<String> issueDeviceToken(
  FhirAntDb db, {
  required String clientId,
  required List<String> scopes,
}) async {
  await db.putOAuthClient(
    clientId,
    name: clientId,
    redirectUris: const [],
    jwks: '{"keys":[]}',
    systemScopes: scopes,
    device: true,
  );
  return JwtService(testJwtSecret)
      .issueAppToken(clientId, scopes: scopes)
      .access;
}

/// A signed access token naming the account key [subject], for a request
/// that does NOT need the account to exist (a refusal is what is tested);
/// see [issueTestToken] for requests through the pipeline.
String generateTestToken({
  String subject = 'no-such-account',
  List<String>? scopes,
}) {
  return JwtService(testJwtSecret).generateToken(
    subject: subject,
    scopes: scopes,
  );
}

/// An account for a test to ACT ON, distinct from any account it
/// authenticates with. Returns its id.
///
/// A test that aims an admin route at the account it is signed in as can
/// deactivate or demote itself mid-run, after which every request is
/// refused and the test measures the refusal instead of the route. That
/// happened: `every_route_is_audited_test.dart` mapped `<userId>` to 1,
/// its own admin, and 60 routes looked unaudited.
Future<int> createTargetUser(
  FhirAntDb db, {
  String username = 'target-user',
}) async {
  await issueTestToken(db, username: username, scopes: ['user/*.rs']);
  return (await db.getUserByUsername(username))!.id;
}

/// Creates a fresh in-memory DB and full-pipeline handler for integration
/// tests. [breachedPasswords] is null unless a test passes one: no test
/// asks Have I Been Pwned (`every_test_server_stays_offline_test.dart`).
Future<({FhirAntDb db, Handler handler, FhirAntServer server})>
    createTestServer({
  String? exportDir,
  bool devMode = false,
  String? bootstrapToken,
  int maxRequests = 600,
  int authMaxRequests = 10,
  DiskSpace? diskSpace,
  String? baseUrl,
  BreachedPasswordLookup? breachedPasswords,
  PasswordWatch? passwordWatch,
  FhirAntDb? store,
}) async {
  // [store]: a test's own store, one that watches or holds a save.
  final db = store ?? FhirAntDb(NativeDatabase.memory());
  await db.initialize();
  final server = FhirAntServer(
    db,
    breachedPasswords: breachedPasswords,
    jwtSecret: testJwtSecret,
    exportDir: exportDir,
    devMode: devMode,
    bootstrapToken: bootstrapToken,
    maxRequests: maxRequests,
    authMaxRequests: authMaxRequests,
    diskSpace: diskSpace,
    baseUrl: baseUrl,
    passwordWatch: passwordWatch,
  );
  final handler = server.createHandler(server.createRouter());
  return (db: db, handler: handler, server: server);
}

/// Starts a sync of [server]'s store [db] with the server at [peer] as the
/// level above, signed in there with [token] (or with none), and returns
/// the job, or null when one already runs: the [Synchronizer] under a
/// remote a test chooses, and the store written as the stand-in caller a
/// server with authentication off gives every request. The route itself
/// (`POST /$sync`) syncs only with the stored receiving server, signed in
/// as the server (Grey 2026-12-30); what the Synchronizer does with any
/// peer is tested through this. Its status is `GET /$sync-status`.
Future<SyncJob?> startSyncWith(
  FhirAntServer server,
  FhirAntDb db,
  String peer, {
  String? token,
  http.Client? client,
}) {
  final key = syncPeerKey(Uri.parse(peer));
  final remote = RemoteEndpoint(Uri.parse(key), token: token, client: client);
  return server.syncJobs.start(
    db: db,
    peer: key,
    local: SyncClient(
      LocalEndpoint(
        server.syncLocalHandler(server.routerHandler),
        Uri.parse('http://localhost'),
        const {
          'sub': 'dev-mode',
          'username': 'dev-mode',
          'role': 'admin',
          'scopes': ['system/*.*'],
        },
      ),
    ),
    remote: SyncClient(remote),
    floor: server.storageFloor,
    onDone: remote.close,
  );
}

/// Registers an account as the administrator holding [adminToken], then
/// goes through what its owner and the administrator do before the first
/// sign-in (`auth/owner_claim.dart`): the owner sends [password] to
/// `/auth/claim`, the administrator approves it with the code, the owner
/// signs in. [fields] is the registration body (username, role, scopes,
/// patient), without a password. Returns the registration reply with the
/// session the sign-in opened (`token`, `refresh_token`).
Future<Map<String, dynamic>> registerByAdmin(
  Handler handler,
  String adminToken,
  Map<String, dynamic> fields, {
  required String password,
}) async {
  Future<(int, Map<String, dynamic>)> post(
    String path,
    Map<String, dynamic> body, {
    String? token,
  }) async {
    final r = await handler(
      testRequest(
        'POST',
        path,
        authToken: token,
        headers: {'content-type': 'application/json'},
        body: jsonEncode(body),
      ),
    );
    return (
      r.statusCode,
      jsonDecode(await r.readAsString()) as Map<String, dynamic>,
    );
  }

  final (registered, reply) =
      await post('/auth/register', fields, token: adminToken);
  if (registered != 201) {
    throw StateError('registration: $registered $reply');
  }
  final (claimed, claim) = await post('/auth/claim', {
    'username': fields['username'],
    'new_password': password,
  });
  if (claimed != 202) throw StateError('claim: $claimed $claim');
  final (approved, approval) = await post(
    '/admin/users/${reply['id']}/approve',
    {'code': claim['code']},
    token: adminToken,
  );
  if (approved != 200) throw StateError('approval: $approved $approval');
  final (signedIn, session) = await post('/auth/login', {
    'username': fields['username'],
    'password': password,
  });
  if (signedIn != 200) throw StateError('login: $signedIn $session');
  return {...reply, ...session};
}

/// Registers the app [clientId] with [redirectUris], as an administrator
/// does before its first sign-in (OWASP ASVS 5.0.0 V10.4.1): an app not
/// registered gets no authorization code.
Future<void> registerTestApp(
  FhirAntDb db, {
  String clientId = 'app',
  List<String> redirectUris = const ['http://localhost/cb'],
}) =>
    db.putOAuthClient(clientId, name: 'Test app', redirectUris: redirectUris);

/// A self-signed TLS identity for test servers on loopback, and clients
/// that trust it alone: every sync peer is https (sync_handler.dart
/// `syncPeerProblem`), so a test peer is served over TLS too.
class TestTls {
  factory TestTls() {
    final identity = generateTlsIdentity();
    final fingerprint =
        sha256.convert(certificateDer(identity.certificatePem)).toString();
    return TestTls._(identity, fingerprint);
  }

  TestTls._(this._identity, this.fingerprint);

  final TlsIdentity _identity;

  /// The certificate, PEM, for [FhirAntServer.startHttps].
  String get certificatePem => _identity.certificatePem;

  /// The private key, PEM, for [FhirAntServer.startHttps].
  String get privateKeyPem => _identity.privateKeyPem;

  /// The certificate's SHA-256, lower-case hex.
  final String fingerprint;

  /// A client that trusts this certificate and no other self-signed one.
  http.Client client() => AuditForwarder.pinnedClient(fingerprint);

  /// [handler] served over TLS on a free loopback port.
  Future<HttpServer> serve(Handler handler) => shelf_io.serve(
        handler,
        InternetAddress.loopbackIPv4,
        0,
        securityContext: SecurityContext()
          ..useCertificateChainBytes(utf8.encode(_identity.certificatePem))
          ..usePrivateKeyBytes(utf8.encode(_identity.privateKeyPem)),
      );

  /// The https base URL of [socket].
  static String base(HttpServer socket) => 'https://127.0.0.1:${socket.port}';
}
