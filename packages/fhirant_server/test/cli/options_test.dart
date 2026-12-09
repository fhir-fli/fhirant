import 'package:fhirant_server/src/cli/options.dart';
import 'package:test/test.dart';

/// REVIEW-2026-09-17 S6: `--config` was declared and never read, and
/// `int.parse(port)` was unguarded (a non-number crashed the binary with a
/// stack trace instead of a usage line).
void main() {
  ServerOptions resolve(List<String> args, {String? config}) =>
      ServerOptions.resolve(
        ServerOptions.parser().parse(args),
        readFile: (path) => config ?? (throw StateError('no file $path')),
      );

  test('defaults', () {
    final o = resolve([]);
    expect(o.port, 8080);
    expect(o.dbPath, 'data/db');
    expect(o.https, isFalse);
    expect(o.devMode, isFalse);
    expect(o.specPath, '/app/fhir_spec');
    expect(o.baseUrl, isNull);
    expect(o.auditRetention, isNull, reason: 'no retention unless set');
  });

  // REVIEW-2026-10-17 finding 1: the export directory defaulted to
  // `data/export` under the working directory. The Docker image's working
  // directory is /root, which its user cannot write, so every export
  // failed. It belongs with the store the CLI was told to use.
  test('export files go under --db-path, not the working directory', () {
    expect(resolve([]).exportDir, 'data/db/export');
    expect(resolve(['--db-path', '/data']).exportDir, '/data/export');
  });

  test('the config file sets what the command line did not', () {
    final o = resolve(
      ['--config', 'server.yaml'],
      config: '''
port: 9090
db-path: /var/lib/fhirant
dev-mode: true
base-url: https://fhir.example.org
audit-retention-days: 30
''',
    );
    expect(o.port, 9090);
    expect(o.dbPath, '/var/lib/fhirant');
    expect(o.devMode, isTrue);
    expect(o.baseUrl, 'https://fhir.example.org');
    expect(o.auditRetention, const Duration(days: 30));
  });

  test('the command line wins over the config file', () {
    final o = resolve(
      ['--config', 'server.yaml', '--port', '7000', '--no-dev-mode'],
      config: 'port: 9090\ndev-mode: true\n',
    );
    expect(o.port, 7000);
    expect(o.devMode, isFalse);
  });

  // The config file takes every option but `config` and `help`; the
  // storage-floor flag was first added to the parser and not to the
  // config keys, so a file that set it was refused as unknown.
  test('every option but config and help is a config key', () {
    expect(
      ServerOptions.parser().options.keys.toSet()
        ..removeAll(['config', 'help']),
      ServerOptions.configKeys,
    );
  });

  test('the storage floor is on unless turned off, here or in the file', () {
    expect(resolve([]).storageFloor, isTrue);
    expect(resolve(['--no-storage-floor']).storageFloor, isFalse);
    expect(
      resolve(['--config', 's.yaml'], config: 'storage-floor: false\n')
          .storageFloor,
      isFalse,
    );
  });

  test('an empty config file configures nothing', () {
    expect(resolve(['--config', 'e.yaml'], config: '').port, 8080);
  });

  test('a config key the CLI does not know is a usage error', () {
    expect(
      () => resolve(['--config', 'c.yaml'], config: 'prot: 1\n'),
      throwsA(
        isA<CliUsageException>().having(
          (e) => e.message,
          'message',
          contains('unknown option "prot"'),
        ),
      ),
    );
  });

  test('a config file that is not a map, or not YAML, is a usage error', () {
    expect(
      () => resolve(['--config', 'c.yaml'], config: '- a\n- b\n'),
      throwsA(isA<CliUsageException>()),
    );
    expect(
      () => resolve(['--config', 'c.yaml'], config: 'port: [unclosed\n'),
      throwsA(isA<CliUsageException>()),
    );
    expect(
      () => resolve(['--config', 'missing.yaml']),
      throwsA(isA<StateError>()),
      reason: 'the reader decides how a missing file surfaces',
    );
  });

  test('a port that is not a number, or out of range, is a usage error', () {
    for (final bad in ['abc', '0', '65536', '-1', '80.5']) {
      expect(
        () => resolve(['--port', bad]),
        throwsA(
          isA<CliUsageException>().having(
            (e) => e.message,
            'message',
            contains('port must be an integer from 1 to 65535'),
          ),
        ),
        reason: bad,
      );
    }
    expect(
      () => resolve(['--config', 'c.yaml'], config: 'port: 70000\n'),
      throwsA(isA<CliUsageException>()),
    );
  });

  test('a retention that is not a positive day count is a usage error', () {
    expect(
      () => resolve(['--audit-retention-days', '0']),
      throwsA(isA<CliUsageException>()),
    );
    expect(
      () => resolve(['--audit-retention-days', 'soon']),
      throwsA(isA<CliUsageException>()),
    );
  });

  group('the encryption key rule is independent of authentication (S4)', () {
    // REVIEW-2026-09-17 S4: --dev-mode both switched authentication off
    // and accepted the public default key.
    test('--dev-mode implies the public key: one flag for a test server', () {
      // Grey's ruling 2026-09-19: a server with authentication off is a
      // test server, so testers do not need a second flag.
      final o = resolve(['--dev-mode']);
      expect(o.devMode, isTrue);
      expect(o.allowPublicKey, isTrue);
      expect(
        encryptionKeyRefusal(
          'default-development-key',
          allowPublicKey: o.allowPublicKey,
        ),
        isNull,
      );
    });

    test('with authentication on, the public key needs its own flag', () {
      final o = resolve([]);
      expect(o.allowPublicKey, isFalse);
      expect(
        encryptionKeyRefusal(
          'default-development-key',
          allowPublicKey: o.allowPublicKey,
        ),
        contains('Refusing to start'),
      );
    });

    test('--allow-public-key alone leaves authentication on', () {
      final o = resolve(['--allow-public-key']);
      expect(o.devMode, isFalse);
      expect(
        encryptionKeyRefusal(
          'default-development-key',
          allowPublicKey: o.allowPublicKey,
        ),
        isNull,
      );
    });

    test('every published key is refused; a real key never is', () {
      for (final k in publicKeys) {
        expect(encryptionKeyRefusal(k, allowPublicKey: false), isNotNull);
      }
      expect(
        encryptionKeyRefusal('a-real-secret', allowPublicKey: false),
        isNull,
      );
    });

    test('an empty key is refused whatever the flags', () {
      // REVIEW-2026-10-06 finding 2: `FHIRANT_ENCRYPTION_KEY=` (set but
      // empty) passed this check and the store was written in the clear.
      for (final allow in [false, true]) {
        expect(
          encryptionKeyRefusal('', allowPublicKey: allow),
          contains('empty'),
        );
      }
    });

    test('the config file can carry it', () {
      final o = resolve(
        ['--config', 'c.yaml'],
        config: 'allow-public-key: true\n',
      );
      expect(o.allowPublicKey, isTrue);
    });
  });

  group('--trusted-proxy', () {
    test('none by default', () {
      expect(resolve([]).trustedProxies, isEmpty);
    });

    test('repeatable on the command line, a list or one value in the file', () {
      expect(
        resolve([
          '--trusted-proxy',
          '172.30.80.2',
          '--trusted-proxy',
          '10.0.0.0/8',
        ]).trustedProxies,
        ['172.30.80.2', '10.0.0.0/8'],
      );
      expect(
        resolve(['--config', 's.yaml'], config: 'trusted-proxy: 10.0.0.1\n')
            .trustedProxies,
        ['10.0.0.1'],
      );
      expect(
        resolve(
          ['--config', 's.yaml'],
          config: 'trusted-proxy:\n  - 10.0.0.1\n  - fd00::/8\n',
        ).trustedProxies,
        ['10.0.0.1', 'fd00::/8'],
      );
    });

    test('a name or a bad range is a usage error at start, not later', () {
      expect(
        () => resolve(['--trusted-proxy', 'caddy']),
        throwsA(isA<CliUsageException>()),
      );
      expect(
        () => resolve(['--trusted-proxy', '10.0.0.0/40']),
        throwsA(isA<CliUsageException>()),
      );
    });
  });

  // hipaa-program 02-risk-analysis.md R16: the command line served plain
  // HTTP unless started with --https.
  group('the server starts only behind TLS', () {
    test('with neither --https nor a trusted proxy it refuses', () {
      final why = transportRefusal(resolve([]));
      expect(why, startsWith('Refusing to start'));
      expect(why, contains('--trusted-proxy'));
    });

    test('--https without a certificate and key refuses', () {
      expect(
        transportRefusal(resolve(['--https', '--cert-path', 'c.pem'])),
        contains('--key-path'),
      );
    });

    final withTls = ['--https', '--cert-path', 'c.pem', '--key-path', 'k.pem'];

    test('--https with a certificate and key starts', () {
      expect(transportRefusal(resolve(withTls), exists: (_) => true), isNull);
    });

    test('--https naming a file that is not there refuses', () {
      expect(
        transportRefusal(resolve(withTls), exists: (p) => p != 'k.pem'),
        contains('k.pem does not exist'),
      );
    });

    test('behind a named proxy that ends TLS it starts', () {
      expect(
        transportRefusal(resolve(['--trusted-proxy', '172.30.80.2'])),
        isNull,
      );
    });

    test('--dev-mode does not open plain HTTP', () {
      expect(transportRefusal(resolve(['--dev-mode'])), isNotNull);
    });
  });
}
