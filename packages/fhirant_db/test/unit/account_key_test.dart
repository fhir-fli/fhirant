import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Each account's own random name, which a token carries as `sub`
/// ([User.accountKey]; schema 31). Ids restart at 1 in every store, so a
/// token naming an id named whoever held that number in another store
/// sharing the signing secret (fhirant REVIEW-2026-10-17, ASVS 5.0.0
/// V10.3.3).
void main() {
  final hex32 = RegExp(r'^[0-9a-f]{32}$');

  test('every new account gets its own key, and is found by it', () async {
    final db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    addTearDown(db.close);
    final ids = [
      for (var k = 0; k < 50; k++)
        await db.createUser(username: 'user$k', passwordHash: 'h', salt: 's'),
    ];
    final keys = <String>{};
    for (final id in ids) {
      final user = (await db.getUserById(id))!;
      expect(user.accountKey, matches(hex32));
      keys.add(user.accountKey);
      expect((await db.getUserByAccountKey(user.accountKey))!.id, id);
    }
    expect(keys, hasLength(50));
    expect(await db.getUserByAccountKey('0' * 32), isNull);
  });

  test('two stores give their first accounts different keys', () async {
    final a = FhirAntDb(NativeDatabase.memory());
    final b = FhirAntDb(NativeDatabase.memory());
    await a.initialize();
    await b.initialize();
    addTearDown(a.close);
    addTearDown(b.close);
    final ia =
        await a.createUser(username: 'same', passwordHash: 'h', salt: 's');
    final ib =
        await b.createUser(username: 'same', passwordHash: 'h', salt: 's');
    expect(ia, ib);
    expect(
      (await a.getUserById(ia))!.accountKey,
      isNot((await b.getUserById(ib))!.accountKey),
    );
  });
}
