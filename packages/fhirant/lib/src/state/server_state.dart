import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant/src/config/security_config.dart';
import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant/src/services/server_service.dart';
import 'package:fhirant/src/services/server_task.dart';
import 'package:fhirant_db/fhirant_db.dart' show FhirAntDb;
import 'package:fhirant_secure_storage/fhirant_secure_storage.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show FhirAntServer, RequestLogEntry, SyncJobs;
import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum ServerStatus { stopped, starting, running, stopping, error }

class ServerState extends ChangeNotifier {
  ServerState({
    required DatabaseService dbService,
    required ServerService serverService,
  })  : _dbService = dbService,
        _serverService = serverService {
    unawaited(_detectWifiIp());
    unawaited(_loadPersistedMode().then((_) => _resumeOnOpen()));
  }
  final DatabaseService _dbService;
  final ServerService _serverService;

  /// SharedPreferences key for the persisted auth posture. Absent until the
  /// administrator has explicitly chosen a mode.
  static const String _authDisabledKey = authDisabledKey;

  /// Fingerprint of a server this screen did not start: one the foreground
  /// service started after Android restarted it (server_task.dart).
  String? _adoptedFingerprint;

  ServerStatus _status = ServerStatus.stopped;
  String? _errorMessage;
  String? _wifiIp;
  int _port = 8080;

  /// Whether authentication is disabled (Experimentation mode). Seeded from
  /// [kDefaultAuthDisabled] for a fresh install and overwritten by the
  /// administrator's persisted choice once they pick a mode.
  bool _devMode = kDefaultAuthDisabled;

  Future<void> _loadPersistedMode() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getBool(_authDisabledKey);
    if (stored != null && stored != _devMode) {
      _devMode = stored;
      notifyListeners();
    }
    final port = prefs.getInt(serverPortKey);
    if (port != null && port != _port) {
      _port = port;
      notifyListeners();
    }
  }

  /// On opening the screen: if a server already answers on the port (the
  /// service started it after Android restarted the app), show it as
  /// running rather than starting a second one; otherwise start one if the
  /// user last left it on. The service being up is not taken as proof of a
  /// server: after a kill, Android brought the service back with nothing
  /// serving (tool/background_survival/RESULTS.md).
  Future<void> _resumeOnOpen() async {
    if (!Platform.isAndroid) return;
    try {
      if (await _serverAnswers()) {
        final tls = await SecureStorageService().loadOrCreateTlsIdentity();
        _adoptedFingerprint =
            SecureStorageService.certificateFingerprint(tls.certificate);
        _status = ServerStatus.running;
        await _refreshResourceCounts();
        _countsTimer ??= Timer.periodic(
          const Duration(seconds: 10),
          (_) => _refreshResourceCounts(),
        );
        notifyListeners();
        return;
      }
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.stopService();
      }
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(serverWantedKey) ?? false) {
        await startServer();
      }
    } catch (e) {
      _errorMessage = e.toString();
      notifyListeners();
    }
  }

  /// Whether something answers GET /health on this phone's port. The
  /// certificate is the server's own self-signed one, so it is not checked.
  Future<bool> _serverAnswers() async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3)
      ..badCertificateCallback = ((_, __, ___) => true);
    try {
      final request = await client
          .getUrl(Uri.parse('https://127.0.0.1:$_port/health'))
          .timeout(const Duration(seconds: 3));
      final response =
          await request.close().timeout(const Duration(seconds: 3));
      await response.drain<void>();
      return response.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _persistWanted(bool wanted) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(serverWantedKey, wanted);
    if (wanted) await prefs.setInt(serverPortKey, _port);
  }

  Future<void> _persistMode(bool authDisabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_authDisabledKey, authDisabled);
  }

  final Queue<RequestLogEntry> _requestLog = Queue<RequestLogEntry>();
  static const int _maxLogEntries = 200;

  Map<R4ResourceType, int> _resourceCounts = {};
  Timer? _countsTimer;
  StreamSubscription<RequestLogEntry>? _logSubscription;

  FhirAntDb get db => _dbService.db;

  /// The server this screen runs, while it runs; null when stopped or
  /// when the server answering on the port is one the foreground service
  /// started, which lives in another engine.
  FhirAntServer? get runningServer => _serverService.running;

  /// The sync record the server and the Administration section share.
  SyncJobs get syncJobs => _serverService.syncJobs;

  /// The export directory: the disk the storage floor measures.
  Future<String> exportDir() => _dbService.getExportDir();
  ServerStatus get status => _status;
  String? get errorMessage => _errorMessage;
  String? get wifiIp => _wifiIp;
  int get port => _port;
  bool get isRunning => _status == ServerStatus.running;
  bool get devMode => _devMode;

  List<RequestLogEntry> get requestLog =>
      _requestLog.toList().reversed.toList();
  Map<R4ResourceType, int> get resourceCounts =>
      Map.unmodifiable(_resourceCounts);

  String? get serverUrl {
    if (_wifiIp == null || !isRunning) return null;
    return 'https://$_wifiIp:$_port';
  }

  /// SHA-256 fingerprint of the certificate the running server presents, or
  /// null when it is not running.
  ///
  /// A joining device cannot validate a self-signed certificate by name, so it
  /// pins this. It is shown alongside the address, and carried in the QR
  /// payload, so pairing does not require typing it.
  String? get certificateFingerprint =>
      _serverService.certificateFingerprint ?? _adoptedFingerprint;

  set port(int value) {
    if (_status != ServerStatus.stopped) return;
    _port = value;
    notifyListeners();
  }

  set devMode(bool value) {
    if (_status != ServerStatus.stopped) return;
    _devMode = value;
    // Persist the administrator's explicit choice so it survives restarts and
    // no longer follows the ship default.
    unawaited(_persistMode(value));
    notifyListeners();
  }

  Future<void> startServer() async {
    if (_status != ServerStatus.stopped && _status != ServerStatus.error) {
      return;
    }

    _status = ServerStatus.starting;
    _errorMessage = null;
    notifyListeners();

    try {
      await _serverService.start(_port, devMode: _devMode);
      _status = ServerStatus.running;
      // The address may already be known from an earlier detection.
      _serverService.baseUrl = serverUrl;

      // Listen to request log stream
      _logSubscription = _serverService.requestLog?.listen((entry) {
        _requestLog.addLast(entry);
        while (_requestLog.length > _maxLogEntries) {
          _requestLog.removeFirst();
        }
        notifyListeners();
      });

      // Start periodic resource count refresh
      await _refreshResourceCounts();
      _countsTimer = Timer.periodic(
        const Duration(seconds: 10),
        (_) => _refreshResourceCounts(),
      );

      // Not awaited: interface enumeration can take a while, and it notifies
      // for itself once it has an answer.
      unawaited(_detectWifiIp());

      // Start Android foreground service to keep server alive
      if (Platform.isAndroid) {
        // Android 13+ hides a foreground service's notification unless the
        // app holds POST_NOTIFICATIONS, which fhirant never asked for: on a
        // OnePlus the service ran with `granted=false` and no visible sign
        // that a server was running (tool/background_survival/RESULTS.md).
        // Asked here, on the user's tap; a refusal still starts the server.
        if (await FlutterForegroundTask.checkNotificationPermission() !=
            NotificationPermission.granted) {
          await FlutterForegroundTask.requestNotificationPermission();
        }
        await FlutterForegroundTask.startService(
          notificationTitle: 'FHIR ANT Server',
          notificationText: 'Running on port $_port',
          callback: serverTaskCallback,
        );
      }
      await _persistWanted(true);

      notifyListeners();
    } catch (e) {
      _status = ServerStatus.error;
      _errorMessage = e.toString();
      notifyListeners();
    }
  }

  /// Stops the server. [byUser] records that the user turned it off, so it
  /// is not started again on the next open or restart; iOS stopping it on
  /// leaving the screen passes false.
  Future<void> stopServer({bool byUser = true}) async {
    if (_status != ServerStatus.running) return;
    if (byUser) await _persistWanted(false);

    _status = ServerStatus.stopping;
    notifyListeners();

    try {
      // Stop Android foreground service
      if (Platform.isAndroid) {
        await FlutterForegroundTask.stopService();
      }

      _countsTimer?.cancel();
      _countsTimer = null;
      await _logSubscription?.cancel();
      _logSubscription = null;

      await _serverService.stop();
      _adoptedFingerprint = null;
      _status = ServerStatus.stopped;
      notifyListeners();
    } catch (e) {
      _status = ServerStatus.error;
      _errorMessage = e.toString();
      notifyListeners();
    }
  }

  Future<void> _refreshResourceCounts() async {
    try {
      final types = await _dbService.db.getResourceTypes();
      final counts = <R4ResourceType, int>{};
      for (final type in types) {
        counts[type] = await _dbService.db.getResourceCount(type);
      }
      _resourceCounts = counts;
      notifyListeners();
    } catch (_) {
      // Silently ignore — DB may be busy
    }
  }

  /// Best-effort address lookup. Notifies on its own when the address lands,
  /// so no caller has to await it: enumerating network interfaces is slow, and
  /// the server is running whether or not we have worked out how to reach it
  /// yet. `serverUrl` simply stays null until this resolves.
  Future<void> _detectWifiIp() async {
    final previous = _wifiIp;
    String? found;
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        final info = NetworkInfo();
        found = await info.getWifiIP();
      }
      // Fallback: a non-loopback IPv4 address, preferring an interface
      // whose name says WiFi or ethernet over a cellular or VPN one, which
      // the LAN cannot reach (REVIEW-2026-09-08 row 49).
      if (found == null) {
        final interfaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4,
        );
        int rank(NetworkInterface i) {
          final n = i.name.toLowerCase();
          if (n.startsWith('wlan') || n.contains('wifi') || n == 'en0') {
            return 0;
          }
          if (n.startsWith('eth') || n.startsWith('en')) return 1;
          if (n.startsWith('rmnet') ||
              n.startsWith('ccmni') ||
              n.startsWith('tun') ||
              n.startsWith('ppp')) {
            return 3;
          }
          return 2;
        }

        final ordered = interfaces.toList()
          ..sort((a, b) => rank(a).compareTo(rank(b)));
        outer:
        for (final iface in ordered) {
          for (final addr in iface.addresses) {
            if (!addr.isLoopback) {
              found = addr.address;
              break outer;
            }
          }
        }
      }
    } catch (_) {
      // WiFi IP detection is best-effort
    }
    if (found == null || found == previous) return;
    _wifiIp = found;
    // The store learns the address the user is shown, so a search can tell
    // this server's absolute references from another server's.
    _serverService.baseUrl = serverUrl;
    notifyListeners();
  }

  @override
  void dispose() {
    _countsTimer?.cancel();
    unawaited(_logSubscription?.cancel());
    super.dispose();
  }
}
