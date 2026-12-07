import 'dart:async';
import 'dart:io';

import 'package:fhirant/src/config/security_config.dart';
import 'package:fhirant/src/screens/dashboard_screen.dart';
import 'package:fhirant/src/screens/gated.dart';
import 'package:fhirant/src/screens/onboarding_screen.dart';
import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant/src/services/server_service.dart';
import 'package:fhirant/src/services/server_task.dart' show authDisabledKey;
import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/services/store_vault.dart';
import 'package:fhirant/src/state/server_state.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show loadSpecResourcesFromAssets;
import 'package:flutter/services.dart' show AssetManifest, rootBundle;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const FhirantStartup());
}

/// Shown while the app initializes (database, logging, etc.).
class FhirantStartup extends StatefulWidget {
  const FhirantStartup({super.key});

  @override
  State<FhirantStartup> createState() => _FhirantStartupState();
}

class _FhirantStartupState extends State<FhirantStartup> {
  late Future<_InitResult> _initFuture;

  @override
  void initState() {
    super.initState();
    _initFuture = _initialize();
  }

  Future<_InitResult> _initialize() async {
    // Initialize logging
    String? logFilePath;
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      logFilePath = '${docsDir.path}/fhirant_server_logs.json';
    } catch (_) {
      // path_provider may fail on some platforms — skip file logging
    }
    FhirantLogging().initialize(logFilePath: logFilePath);

    // Initialize foreground task for Android
    if (Platform.isAndroid) {
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'fhirant_server',
          channelName: 'FHIR ANT Server',
          channelDescription: 'Keeps the FHIR server running in the background',
        ),
        iosNotificationOptions: const IOSNotificationOptions(),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          allowWifiLock: true,
        ),
      );
    }

    // The store opens behind the gate: at once in Experimentation mode, in
    // Secure mode only with an administrator's password and the phone's
    // screen lock (StoreGate).
    final prefs = await SharedPreferences.getInstance();
    final secure = !(prefs.getBool(authDisabledKey) ?? kDefaultAuthDisabled);
    final dbService = DatabaseService();
    final support = await getApplicationSupportDirectory();
    late final ServerService serverService;
    final gate = StoreGate(
      database: dbService,
      locks: StoreLocks(
        Directory('${support.path}/store_locks'),
        const PlatformStoreVault(),
      ),
      secure: secure,
      openConsole: (gate) => appConsole(gate, serverService, loadJwtSecret),
    );
    serverService = ServerService(dbService, passwordWatch: gate);
    await gate.start();

    // Check if onboarding has been completed
    final showOnboarding = !await isOnboardingComplete();

    return _InitResult(
      dbService: dbService,
      serverService: serverService,
      gate: gate,
      showOnboarding: showOnboarding,
    );
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'FHIR ANT',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.teal,
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
      ),
      home: FutureBuilder<_InitResult>(
        future: _initFuture,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return _ErrorScreen(
              error: snapshot.error!,
              onRetry: () => setState(() => _initFuture = _initialize()),
            );
          }
          if (!snapshot.hasData) {
            return const _LoadingScreen();
          }
          final result = snapshot.data!;
          return ChangeNotifierProvider.value(
            value: result.gate,
            child: _Gated(result: result),
          );
        },
      ),
    );
  }
}

class _InitResult {
  _InitResult({
    required this.dbService,
    required this.serverService,
    required this.gate,
    required this.showOnboarding,
  });
  final DatabaseService dbService;
  final ServerService serverService;
  final StoreGate gate;
  final bool showOnboarding;
}

/// The app behind the gate ([Gated]). The server's state is made once,
/// when the store first opens, and kept while the gate asks for a sign-in
/// again: the server runs on.
class _Gated extends StatefulWidget {
  const _Gated({required this.result});
  final _InitResult result;

  @override
  State<_Gated> createState() => _GatedState();
}

class _GatedState extends State<_Gated> {
  ServerState? _serverState;

  @override
  Widget build(BuildContext context) => Gated(
        app: (context) => ChangeNotifierProvider.value(
          value: _serverState ??= _openServerState(),
          child: _AppShell(showOnboarding: widget.result.showOnboarding),
        ),
      );

  ServerState _openServerState() {
    final result = widget.result;
    // The specification's canonical resources (REVIEW-2026-09-06 finding
    // 43): loaded from the asset bundle on the first boot, in the
    // background, so `$validate` can resolve a base type or a bound value
    // set on the phone. The store answers requests while this runs; a
    // `$validate` that arrives first is told what it cannot resolve, as
    // before.
    unawaited(_loadSpecification(result.dbService));
    return ServerState(
      dbService: result.dbService,
      serverService: result.serverService,
    );
  }
}

class _AppShell extends StatefulWidget {
  const _AppShell({required this.showOnboarding});
  final bool showOnboarding;

  @override
  State<_AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<_AppShell> with WidgetsBindingObserver {
  late bool _showOnboarding = widget.showOnboarding;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (Platform.isIOS && state == AppLifecycleState.paused) {
      unawaited(context.read<ServerState>().stopServer(byUser: false));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Both screens stay inside the ServerState provider (this subtree). On
    // completion we swap in place rather than pushing a new route, which would
    // land outside the provider scope.
    var home = _showOnboarding
        ? OnboardingScreen(
            onComplete: () => setState(() => _showOnboarding = false),
          )
        : const DashboardScreen();
    if (Platform.isAndroid) {
      home = WithForegroundTask(child: home);
    }
    return home;
  }
}

class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.dns_rounded,
              size: 64,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 24),
            Text(
              'FHIR ANT',
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.bold,
                color: theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 32),
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
              'Initializing...',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ErrorScreen extends StatelessWidget {
  const _ErrorScreen({required this.error, required this.onRetry});
  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.error_outline_rounded,
                size: 64,
                color: theme.colorScheme.error,
              ),
              const SizedBox(height: 24),
              Text(
                'Failed to start',
                style: theme.textTheme.headlineSmall,
              ),
              const SizedBox(height: 12),
              Text(
                error.toString(),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
              FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> _loadSpecification(DatabaseService dbService) async {
  try {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    await loadSpecResourcesFromAssets(
      dbService.db,
      assetKeys: manifest
          .listAssets()
          .where((key) => key.startsWith('assets/fhir_spec/')),
      loadBytes: rootBundle.load,
    );
  } catch (e, stack) {
    FhirantLogging().logError('Loading the specification failed', e, stack);
  }
}
