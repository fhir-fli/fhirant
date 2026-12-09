import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 39: an app registration may pass on other devices' access logs
/// (`oauth_clients.audit_forwarder`), and a store knows whether phones are
/// registered at it (`hasRegisteredDevices`).
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fhirant_db_forwarder_');
  });

  tearDown(() async {
    await dir.delete(recursive: true);
  });

  const ground = 'urn:uuid:0b6c7c38-7d55-4a43-9a51-6a1f0b8c2d11';

  test('a registration forwards only when registered to', () async {
    final db = FhirAntDb(NativeDatabase(File('${dir.path}/a.sqlite')));
    addTearDown(db.close);
    await db.putOAuthClient(
      ground,
      name: 'Ground server',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      auditForwarder: true,
    );
    expect((await db.getOAuthClient(ground))!.auditForwarder, isTrue);
    await db.putOAuthClient(
      ground,
      name: 'Ground server',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
    );
    expect((await db.getOAuthClient(ground))!.auditForwarder, isFalse);
  });

  test('a store that has had a phone registered as a device relays device logs',
      () async {
    final db = FhirAntDb(NativeDatabase(File('${dir.path}/b.sqlite')));
    addTearDown(db.close);
    expect(await db.relaysDeviceLogs(), isFalse);
    await db.putOAuthClient(
      'backend',
      name: 'Backend',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/*.rs'],
    );
    expect(await db.relaysDeviceLogs(), isFalse);
    await db.putOAuthClient(
      'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    expect(await db.relaysDeviceLogs(), isTrue);
    // The phone removed: its records may still wait to go on.
    await db.deleteOAuthClient('urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f');
    expect(await db.relaysDeviceLogs(), isTrue);
  });

  test('a schema-38 store gains the column; its apps do not forward', () async {
    final file = File('${dir.path}/c.sqlite');
    final first = FhirAntDb(NativeDatabase(file));
    await first.putOAuthClient(
      'app-before',
      name: 'Before',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
    );
    await first.putOAuthClient(
      'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
      name: 'Phone',
      redirectUris: const [],
      jwks: '{"keys":[]}',
      systemScopes: const ['system/AuditEvent.c'],
      device: true,
    );
    await first.customStatement(
      'ALTER TABLE oauth_clients DROP COLUMN audit_forwarder',
    );
    await first.customStatement('DROP TABLE device_log_relay');
    await first.customStatement('PRAGMA user_version = 38');
    await first.close();

    final second = FhirAntDb(NativeDatabase(file));
    addTearDown(second.close);
    expect(
      (await second.getOAuthClient('app-before'))!.auditForwarder,
      isFalse,
    );
    final columns = [
      for (final c in await second
          .customSelect('PRAGMA table_info(oauth_clients)')
          .get())
        c.read<String>('name'),
    ];
    expect(columns.last, 'audit_forwarder');
    // A phone was registered before the upgrade: the marker is set, and
    // stays when the phone goes.
    await second.deleteOAuthClient(
      'urn:uuid:4f6d0c1e-8a5b-4c3d-9e2f-1a2b3c4d5e6f',
    );
    expect(await second.relaysDeviceLogs(), isTrue);
  });
}
