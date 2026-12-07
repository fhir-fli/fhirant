import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant_secure_storage/fhirant_secure_storage.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

const _jwtSecretKey = 'fhirant_jwt_secret';

/// The token signing secret, persisted in platform secure storage
/// (Keystore/Keychain-backed), generated on first use with cryptographic
/// randomness: a predictable, timestamp-derived secret would let tokens be
/// forged. The server and the on-device administration share it.
Future<String> loadJwtSecret() async {
  const secureStorage = FlutterSecureStorage();
  var jwtSecret = await secureStorage.read(key: _jwtSecretKey);
  if (jwtSecret == null || jwtSecret.isEmpty) {
    jwtSecret = JwtSecret.generate();
    await secureStorage.write(key: _jwtSecretKey, value: jwtSecret);
  }
  return jwtSecret;
}

class ServerService {
  ServerService(this._dbService, {this.passwordWatch});
  final DatabaseService _dbService;

  /// Told when an administrator's password is proven or changes, so the
  /// store's lock follows it (`state/store_gate.dart`); null in the
  /// foreground service's own engine, which serves only a store kept in the
  /// clear.
  final PasswordWatch? passwordWatch;
  FhirAntServer? _server;

  /// The one record of the running sync in this app: the server and every
  /// console the Administration section opens share it, so a sync started
  /// on either is seen by both and outlives the sign-in that started it.
  /// The store's lease keeps it the only sync on the phone.
  final SyncJobs syncJobs = SyncJobs();

  /// The server this process runs, while it runs: the Administration
  /// section sends its requests through it (`DeviceConsole.running`).
  FhirAntServer? get running => isRunning ? _server : null;

  /// SHA-256 fingerprint of the certificate the running server presents.
  ///
  /// The certificate is self-signed and issued for `localhost`, so a client
  /// reaching this phone at its address on the network cannot validate it by
  /// name. It pins this instead, which is why the value is published with the
  /// connection details rather than kept private.
  String? _certificateFingerprint;

  String? get certificateFingerprint => _certificateFingerprint;

  bool get isRunning => _server?.isRunning ?? false;
  bool get devMode => _server?.devMode ?? false;
  int? get port => _server?.port;

  Stream<RequestLogEntry>? get requestLog => _server?.requestLog;

  /// The URL clients reach this server by, handed to the store so a search
  /// can tell an absolute reference to this server from another server's
  /// (`FhirAntServer.baseUrl`). Set by the state once the address is known;
  /// null until then, which is the store's documented fallback.
  String? get baseUrl => _server?.baseUrl;
  set baseUrl(String? value) => _server?.baseUrl = value;

  Future<void> start(int port, {bool devMode = false}) async {
    if (_server?.isRunning ?? false) return;

    final jwtSecret = await loadJwtSecret();

    final exportDir = await _dbService.getExportDir();

    _server = FhirAntServer(
      _dbService.db,
      jwtSecret: jwtSecret,
      exportDir: exportDir,
      devMode: devMode,
      syncJobs: syncJobs,
      passwordWatch: passwordWatch,
    );

    // HTTPS, not HTTP. Everything this server carries is patient data, and
    // the network it is reached over is whatever ad-hoc WiFi happens to exist
    // — cleartext there is readable by anyone associated to the same access
    // point. The certificate is self-signed because there is no CA and no
    // connectivity to reach one; clients pin its fingerprint.
    final tls = await SecureStorageService().loadOrCreateTlsIdentity();
    _certificateFingerprint =
        SecureStorageService.certificateFingerprint(tls.certificate);

    await _server!.startHttps(port, tls.privateKey, tls.certificate);
  }

  Future<void> stop() async {
    await _server?.stop();
    _server = null;
    _certificateFingerprint = null;
  }
}
