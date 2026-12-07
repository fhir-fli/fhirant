import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 35: an app registration may be a phone registered at the site
/// (`oauth_clients.device`), which the server never gives its own
/// authority.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_db_device_');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  test('a registration is not a device unless it is registered as one',
      () async {
    final db = FhirAntDb(NativeDatabase(File('${dir.path}/a.sqlite')));
    addTearDown(db.close);
    await db.putOAuthClient(
      'backend',
      name: 'Backend',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/*.rs'],
    );
    await db.putOAuthClient(
      'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c', 'system/*.cruds'],
      device: true,
    );
    expect((await db.getOAuthClient('backend'))!.device, isFalse);
    final phone = await db.getOAuthClient(
      'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
    );
    expect(phone!.device, isTrue);

    // A change that does not say device makes it an ordinary app again.
    await db.putOAuthClient(
      'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
    );
    expect(
      (await db.getOAuthClient(
        'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
      ))!
          .device,
      isFalse,
    );
  });

  test('a schema-34 store gains the column; its apps are not devices',
      () async {
    final file = File('${dir.path}/b.sqlite');
    final first = FhirAntDb(NativeDatabase(file));
    await first.putOAuthClient(
      'app-before',
      name: 'Before',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
    );
    await first.customStatement('ALTER TABLE oauth_clients DROP COLUMN device');
    await first.customStatement('PRAGMA user_version = 34');
    await first.close();

    final second = FhirAntDb(NativeDatabase(file));
    addTearDown(second.close);
    final kept = await second.getOAuthClient('app-before');
    expect(kept!.device, isFalse);
    expect(kept.systemScopes, ['system/AuditEvent.c']);
    await second.putOAuthClient(
      'app-before',
      name: 'Before',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      device: true,
    );
    expect((await second.getOAuthClient('app-before'))!.device, isTrue);
    final version =
        await second.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), second.schemaVersion);
    // Schema 36: the clock of the field stamps.
    final clock = await second
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'table' "
          "AND name = 'sync_clock'",
        )
        .get();
    expect(clock, hasLength(1));
  });
}
