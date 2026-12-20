import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:sqlite3/sqlite3.dart' show Database, SqliteException, sqlite3;
import 'package:test/test.dart';

/// A store opened under a raw 32-byte key: SQLCipher's "Raw Key Data
/// (Without Key Derivation)" form, `PRAGMA key = "x'<64 hex>'"`, which
/// "will be converted directly to 32 bytes (256 bits) of key data"
/// (zetetic.net/sqlcipher/sqlcipher-api). sqlite3mc's pragma page: with it
/// "the key derivation is bypassed", and "any value that does not exactly
/// match the raw key format is treated as an ordinary passphrase". So the
/// tests check the derivation really is skipped, not only that the store
/// opens: a store keyed raw opens with `kdf_iter = 1`, where one keyed by
/// passphrase does not. Here, in fhirant_server, because this package links
/// sqlite3mc; fhirant_db links plain SQLite, where every key looks the same.
void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('fhirant-raw-key-');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Uint8List keyBytes(int seed) =>
      Uint8List.fromList(List.generate(32, (i) => (i * 7 + seed) & 0xff));

  String hex(Uint8List b) =>
      b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

  Future<File> writeStore(QueryExecutorFactory open, String name) async {
    final file = File('${dir.path}/$name');
    final db = FhirAntDb(open(file));
    await db.initialize();
    await db.saveResource(
      fhir.Patient(
        id: fhir.FhirString('p1'),
        name: [fhir.HumanName(family: fhir.FhirString('PLAINTEXTMARKER'))],
      ),
    );
    await db.close();
    return file;
  }

  /// Opens [file] by hand under [keyPragma] with key derivation at one
  /// round, and counts its patients; throws when the key does not fit.
  int patientsWithOneRound(File file, String keyPragma) {
    final Database raw = sqlite3.open(file.path);
    try {
      raw
        ..execute("PRAGMA cipher = '$storeCipherScheme';")
        ..execute('PRAGMA legacy = $storeCipherLegacy;')
        ..execute('PRAGMA kdf_iter = 1;')
        ..execute('PRAGMA key = $keyPragma;');
      return raw.select('SELECT count(*) AS n FROM resources').first['n']
          as int;
    } finally {
      raw.close();
    }
  }

  test(
    'a raw key that is not 32 bytes, or is all zeros, is refused before '
    'any PRAGMA runs',
    () {
      final raw = sqlite3.open('${dir.path}/raw.db');
      try {
        for (final key in [
          for (final n in [0, 16, 31, 33, 64]) Uint8List(n)..fillRange(0, n, 1),
          Uint8List(32),
        ]) {
          expect(
            () => applyStoreCipherRawKey(raw, key),
            throwsArgumentError,
            reason: '${key.length} bytes: $key',
          );
          expect(
            () => openStoreFileRawKey(File('${dir.path}/x.db'), key),
            throwsArgumentError,
          );
        }
        // No PRAGMA ran: the journal is not yet WAL, and the file is
        // still plain SQLite, which only a keyed connection would change.
        expect(
            raw.select('PRAGMA journal_mode').first.values.first, isNot('wal'));
        expect(
          () => applyStoreCipherRawKey(raw, keyBytes(1)),
          returnsNormally,
        );
        expect(raw.select('PRAGMA journal_mode').first.values.first, 'wal');
      } finally {
        raw.close();
      }
    },
  );

  test('a store under a raw key is not plaintext on disk, and opens again',
      () async {
    final key = keyBytes(1);
    final file =
        await writeStore((f) => openStoreFileRawKey(f, key), 'store.db');
    final bytes = file.readAsBytesSync();
    expect(String.fromCharCodes(bytes.take(15)), isNot('SQLite format 3'));
    expect(String.fromCharCodes(bytes).contains('PLAINTEXTMARKER'), isFalse);

    final again = FhirAntDb(openStoreFileRawKey(file, Uint8List.fromList(key)));
    final read = await again.getResource(fhir.R4ResourceType.Patient, 'p1');
    await again.close();
    expect(read, isNotNull);
  });

  test('the raw key skips key derivation: the store opens at one round',
      () async {
    final key = keyBytes(1);
    final file =
        await writeStore((f) => openStoreFileRawKey(f, key), 'store.db');
    expect(patientsWithOneRound(file, "\"x'${hex(key)}'\""), 1);
  });

  test('control: a passphrase store does not open at one round', () async {
    final file =
        await writeStore((f) => openStoreFile(f, 'a-passphrase'), 'pass.db');
    expect(
      () => patientsWithOneRound(file, "'a-passphrase'"),
      throwsA(isA<SqliteException>()),
    );
  });

  test('a different raw key, or the hex as a passphrase, does not open it',
      () async {
    final key = keyBytes(1);
    final file =
        await writeStore((f) => openStoreFileRawKey(f, key), 'store.db');

    final wrong = FhirAntDb(openStoreFileRawKey(file, keyBytes(2)));
    await expectLater(
      wrong.getResource(fhir.R4ResourceType.Patient, 'p1'),
      throwsA(anything),
    );
    await wrong.close();

    final asPassphrase = FhirAntDb(openStoreFile(file, hex(key)));
    await expectLater(
      asPassphrase.getResource(fhir.R4ResourceType.Patient, 'p1'),
      throwsA(anything),
    );
    await asPassphrase.close();
  });
}

typedef QueryExecutorFactory = QueryExecutor Function(File file);
