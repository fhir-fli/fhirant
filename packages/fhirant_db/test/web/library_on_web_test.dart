@TestOn('browser')
library;

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_db/web.dart';
import 'package:test/test.dart';

/// The library compiles for the browser: scarab's web build opens the same
/// FhirAntDb, schema and search as on the phone. Run with
/// `dart test -p chrome test/web` (any Chromium, through CHROME_EXECUTABLE).
/// Before 2026-12-04 this file did not compile for the browser: the
/// library imported `package:drift/native.dart` and
/// `package:sqlite3/sqlite3.dart`, which need `dart:ffi`.
void main() {
  test('the store cipher settings are the same constants on the web', () {
    expect(storeCipherScheme, 'sqlcipher');
    expect(storeCipherLegacy, 4);
    expect(FhirAntDb.cipherScheme, storeCipherScheme);
  });

  test('the web opener is there for a browser build', () {
    expect(openUnencryptedWebStore, isA<Function>());
    expect(deleteWebStore, isA<Function>());
  });
}
