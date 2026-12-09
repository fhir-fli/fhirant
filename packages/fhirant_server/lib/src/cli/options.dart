import 'dart:io';

import 'package:args/args.dart';
import 'package:fhirant_server/src/middlewares/client_address.dart';
import 'package:yaml/yaml.dart';

/// The default deadline for one clamd scan: clamd's own limit on one scan
/// plus ten seconds to send the file and read the answer. clamd logs that
/// limit at start ("Limits: Global time limit set to 120000 milliseconds",
/// clamav/clamav:1.5.4, tool/review_2026-10-17/clamd/clamd.log), and with
/// AlertExceedsMax a scan past it comes back as a match
/// (Heuristics.Limits.Exceeded.MaxScanTime, libclamav/others.c), so clamd
/// decides before fhirant gives up. Measured there: a 12 MiB file in 83 to
/// 2,258 ms, a 150 KB zip of zeros in 17.3 s.
const Duration kClamdTimeout = Duration(seconds: 130);

/// A usage error: what the person who typed the command needs to read.
/// bin/server.dart prints it with the usage and exits 1.
class CliUsageException implements Exception {
  const CliUsageException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The CLI's settings, from the command line and an optional YAML config
/// file (REVIEW-2026-09-17 S6: `--config` was declared and never read, and
/// `int.parse(port)` was unguarded).
///
/// The config file is a map whose keys are the long option names
/// (`port`, `db-path`, `https`, `cert-path`, `key-path`, `spec-path`,
/// `base-url`, `audit-retention-days`, `dev-mode`, `clamd-host`,
/// `clamd-port`, `clamd-timeout-seconds`, `storage-floor`,
/// `trusted-proxy`, a list). A value given
/// on the command line wins over the file; the file wins over the default.
/// A key the CLI does not know is a usage error, so a misspelling is not
/// silently ignored.
class ServerOptions {
  const ServerOptions({
    required this.port,
    required this.dbPath,
    required this.https,
    required this.certPath,
    required this.keyPath,
    required this.devMode,
    required this.specPath,
    required this.baseUrl,
    required this.auditRetention,
    this.allowPublicKey = false,
    this.clamdHost,
    this.clamdPort = 3310,
    this.clamdTimeout = kClamdTimeout,
    this.storageFloor = true,
    this.trustedProxies = const [],
  });

  final int port;
  final String dbPath;
  final bool https;
  final String? certPath;
  final String? keyPath;
  final bool devMode;

  /// Whether writes are refused when the disk runs short
  /// (`FhirAntServer.keepStorageFree`).
  final bool storageFloor;
  final String specPath;
  final String? baseUrl;
  final Duration? auditRetention;

  /// Where clamd listens, to scan every file a client's resource carries
  /// before it is stored (OWASP ASVS 5.0.0 V5.4.3). Null: no scanning.
  final String? clamdHost;
  final int clamdPort;

  /// How long one scan may take, connect to reply, before the file is
  /// refused as unscanned.
  final Duration clamdTimeout;

  /// The reverse proxies whose `X-Forwarded-For` is believed, as given
  /// (addresses or CIDR ranges); checked when resolved. Empty: none.
  final List<String> trustedProxies;

  /// Whether a store may be opened under a key this repository publishes
  /// ([publicKeys]). Its own switch, so authentication ON over a throwaway
  /// store is available (REVIEW-2026-09-17 S4: the two used to be one
  /// flag, so either choice forced the other).
  ///
  /// [devMode] implies it: a server with authentication off is a test
  /// server, the public key protects nothing there, and testers should not
  /// need two flags (Grey's ruling, 2026-09-19). The implication runs only
  /// in that direction, so it cannot loosen a server that has
  /// authentication on.
  final bool allowPublicKey;

  /// Where bulk export files are written: beside the store, under
  /// [dbPath]. The server's own default is relative to the working
  /// directory, which in the Docker image is /root and not writable by its
  /// user, so every export failed there (REVIEW-2026-10-17 finding 1).
  String get exportDir => '$dbPath/export';

  /// The parser, shared by the binary (for `--help`) and [resolve].
  static ArgParser parser() => ArgParser()
    ..addOption('port', abbr: 'p', defaultsTo: '8080', help: 'Server port')
    ..addOption('db-path', defaultsTo: 'data/db', help: 'Database file path')
    ..addOption(
      'config',
      abbr: 'c',
      help: 'Path to a YAML config file whose keys are these option names; '
          'the command line overrides it',
    )
    ..addFlag(
      'https',
      help: 'Serve TLS with --cert-path and --key-path. Without it the '
          'server starts only behind a --trusted-proxy that ends TLS.',
    )
    ..addOption('cert-path', help: 'Path to HTTPS certificate file')
    ..addOption('key-path', help: 'Path to HTTPS private key file')
    ..addFlag(
      'dev-mode',
      help: 'Disable authentication (for testing only). Implies '
          '--allow-public-key.',
    )
    ..addFlag(
      'allow-public-key',
      help: 'Open the store under the publicly known default key when '
          'FHIRANT_ENCRYPTION_KEY is unset (throwaway databases only). '
          'Implied by --dev-mode; set it alone to keep authentication on.',
    )
    ..addOption(
      'spec-path',
      defaultsTo: '/app/fhir_spec',
      help: 'Path to FHIR spec NDJSON files',
    )
    ..addOption(
      'base-url',
      help: 'The URL clients reach this server by (e.g. https://host:8080). '
          'Lets a search tell an absolute reference to this server from one '
          'to another server (R4B search 3.1.1.4.12). Optional.',
    )
    ..addOption(
      'audit-retention-days',
      help: 'How many days AuditEvents are kept before the hourly sweep '
          'removes them. Unset (the default): none are removed; the '
          'retention period is the policy of the deployment.',
    )
    ..addOption(
      'clamd-host',
      help: 'Host of a clamd (ClamAV) daemon. Set, every file a client '
          'sends is scanned before it is stored; a match is refused (422), '
          'and so is a file clamd cannot answer for (503). Unset (the '
          'default): nothing is scanned.',
    )
    ..addOption(
      'clamd-port',
      defaultsTo: '3310',
      help: "clamd's TCP port",
    )
    ..addOption(
      'clamd-timeout-seconds',
      defaultsTo: '${kClamdTimeout.inSeconds}',
      help: 'How long one scan may take before the file is refused',
    )
    ..addFlag(
      'storage-floor',
      defaultsTo: true,
      help: 'Refuse writes (507) once the disk would drop below 5% free or '
          '500 MiB, whichever is smaller, plus room to export every '
          'current resource. On by default.',
    )
    ..addMultiOption(
      'trusted-proxy',
      help: 'A reverse proxy in front of this server, as an address or a '
          'CIDR range; repeat for more. Its X-Forwarded-For gives the '
          "client's address for rate limiting and the access log. Unset "
          '(the default): the header is ignored, and the client is the '
          'connection address. Never name a range a client can connect '
          'from directly.',
    )
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Show usage');

  /// The option names a config file may carry: every option but `config`
  /// and `help`.
  static const Set<String> configKeys = {
    'port',
    'db-path',
    'https',
    'cert-path',
    'key-path',
    'dev-mode',
    'allow-public-key',
    'spec-path',
    'base-url',
    'audit-retention-days',
    'clamd-host',
    'clamd-port',
    'clamd-timeout-seconds',
    'storage-floor',
    'trusted-proxy',
  };

  /// Resolves [arguments] (already parsed as [args]) over the config file
  /// they name, if any. [readFile] reads the config file; tests pass their
  /// own.
  // One entry point shared by the binary and the tests; a factory
  // would read no better.
  // ignore: prefer_constructors_over_static_methods
  static ServerOptions resolve(
    ArgResults args, {
    String Function(String path) readFile = _readFile,
  }) {
    final fromFile = <String, Object?>{};
    final configPath = args['config'] as String?;
    if (configPath != null) {
      final Object? doc;
      try {
        doc = loadYaml(readFile(configPath));
      } on FileSystemException catch (e) {
        throw CliUsageException('Cannot read config file $configPath: $e');
      } on YamlException catch (e) {
        throw CliUsageException('Config file $configPath is not YAML: $e');
      }
      if (doc == null) {
        // An empty file configures nothing.
      } else if (doc is! YamlMap) {
        throw CliUsageException(
          'Config file $configPath must be a map of option names to values',
        );
      } else {
        for (final entry in doc.entries) {
          final key = entry.key.toString();
          if (!configKeys.contains(key)) {
            throw CliUsageException(
              'Config file $configPath: unknown option "$key" (known: '
              '${configKeys.join(', ')})',
            );
          }
          fromFile[key] = entry.value;
        }
      }
    }

    // The command line wins where it was given; the file next; the
    // parser's default last.
    Object? pick(String name) =>
        args.wasParsed(name) ? args[name] : (fromFile[name] ?? args[name]);

    String? optionalString(String name) {
      final v = pick(name);
      if (v == null) return null;
      if (v is String) return v.isEmpty ? null : v;
      throw CliUsageException('$name must be a string, got "$v"');
    }

    String requiredString(String name) => optionalString(name)!;

    bool flag(String name) {
      final v = pick(name);
      if (v is bool) return v;
      if (v is String && (v == 'true' || v == 'false')) return v == 'true';
      throw CliUsageException('$name must be true or false, got "$v"');
    }

    // A list on the command line (repeated); in the file, a list or one
    // string. Each entry must parse now, not at the first request.
    List<String> proxies() {
      const name = 'trusted-proxy';
      final Object? v =
          args.wasParsed(name) ? args[name] : (fromFile[name] ?? args[name]);
      final entries = switch (v) {
        null => const <String>[],
        final String one => [one],
        final List<Object?> many => [for (final e in many) e.toString()],
        _ => throw CliUsageException(
            '$name must be an address, a range, or a list of them, got "$v"',
          ),
      };
      try {
        TrustedProxies.parse(entries);
      } on FormatException catch (e) {
        throw CliUsageException('$name: ${e.message}');
      }
      return entries;
    }

    int integer(String name, {required int min, required int max}) {
      final v = pick(name);
      final n = v is int ? v : int.tryParse(v.toString());
      if (n == null || n < min || n > max) {
        throw CliUsageException(
          '$name must be an integer from $min to $max, got "$v"',
        );
      }
      return n;
    }

    return ServerOptions(
      port: integer('port', min: 1, max: 65535),
      dbPath: requiredString('db-path'),
      https: flag('https'),
      certPath: optionalString('cert-path'),
      keyPath: optionalString('key-path'),
      devMode: flag('dev-mode'),
      allowPublicKey: flag('allow-public-key') || flag('dev-mode'),
      specPath: requiredString('spec-path'),
      baseUrl: optionalString('base-url'),
      auditRetention: pick('audit-retention-days') == null
          ? null
          : Duration(
              days: integer('audit-retention-days', min: 1, max: 36500),
            ),
      clamdHost: optionalString('clamd-host'),
      clamdPort: integer('clamd-port', min: 1, max: 65535),
      clamdTimeout: Duration(
        seconds: integer('clamd-timeout-seconds', min: 1, max: 3600),
      ),
      storageFloor: flag('storage-floor'),
      trustedProxies: proxies(),
    );
  }

  static String _readFile(String path) => File(path).readAsStringSync();
}

/// Keys that are public because they are written in this repository: the
/// in-code fallback in bin/server.dart and the placeholder
/// docker-compose.yml once carried. A database encrypted under either is
/// encrypted under nothing.
const Set<String> publicKeys = {
  'default-development-key',
  'change-me-in-production',
};

/// Why the server must not start with [options]' transport, or null.
///
/// It serves TLS itself (`--https`), or plain HTTP to a reverse proxy named
/// by `--trusted-proxy` that ends TLS for it (Caddy in docker-compose.yml).
/// Anything else would carry passwords, tokens and records readable across
/// the network (HIPAA 164.312(e)(1); hipaa-program 02-risk-analysis.md
/// R16). No flag allows it: a server for testing serves TLS with a
/// self-signed certificate. Decided before anything is written: the
/// certificate and key must exist ([exists]), or the store would be set up
/// and a bootstrap token issued for a server that then cannot start.
String? transportRefusal(
  ServerOptions options, {
  bool Function(String path)? exists,
}) {
  if (options.https) {
    final certPath = options.certPath;
    final keyPath = options.keyPath;
    if (certPath == null || keyPath == null) {
      return 'Refusing to start: --https needs --cert-path and --key-path.';
    }
    final found = exists ?? (String p) => File(p).existsSync();
    for (final path in [certPath, keyPath]) {
      if (!found(path)) return 'Refusing to start: $path does not exist.';
    }
    return null;
  }
  if (options.trustedProxies.isNotEmpty) return null;
  return 'Refusing to start: plain HTTP would send passwords, tokens and '
      'records readable across the network. Pass --https with --cert-path '
      'and --key-path, or --trusted-proxy naming the reverse proxy that '
      'ends TLS in front of this server.';
}

/// Why the server must not open a store under [encryptionKey], or null.
/// Decided by [allowPublicKey] alone, never by whether authentication is
/// on (REVIEW-2026-09-17 S4).
String? encryptionKeyRefusal(
  String encryptionKey, {
  required bool allowPublicKey,
}) {
  // Set but empty (`export FHIRANT_ENCRYPTION_KEY=`, `KEY=$UNSET` in a unit
  // file): not a published key, so it passed, and `PRAGMA key = ''` is no
  // cipher at all, so the store was written in the clear and nothing said
  // so (REVIEW-2026-10-06 finding 2, probe P7: the file began "SQLite
  // format 3" and a patient's name was readable in it). Refused whatever
  // the flags: an empty key is a mistake, not a throwaway-database choice.
  if (encryptionKey.isEmpty) {
    return 'Refusing to start: FHIRANT_ENCRYPTION_KEY is set but empty, and '
        'an empty key is no encryption at all. Set it to a strong secret, or '
        'unset it and pass --allow-public-key for a throwaway database.';
  }
  if (!publicKeys.contains(encryptionKey) || allowPublicKey) return null;
  return 'Refusing to start: FHIRANT_ENCRYPTION_KEY is not set (or is a '
      'key published in this repository), so the database would be '
      'encrypted under a publicly known key. Set FHIRANT_ENCRYPTION_KEY, or '
      'pass --allow-public-key for a throwaway database.';
}
