import 'dart:convert';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/admin_provisioning.dart';
import 'package:fhirant_server/src/auth/credential_check.dart';
import 'package:fhirant_server/src/auth/owner_claim.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:test/test.dart';

void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() async {
    await db.close();
  });

  group('AdminProvisioning.createInitialAdmin', () {
    const goodPassword = 'correct horse battery';

    test('creates the first admin on an empty database', () async {
      final result = await AdminProvisioning.createInitialAdmin(
        db,
        'operator',
        goodPassword,
      );

      expect(result.ok, isTrue);
      expect(result.status, AdminSetupStatus.created);
      expect(result.userId, isNotNull);

      final user = await db.getUserByUsername('operator');
      expect(user, isNotNull);
      expect(user!.role, 'admin');
      // Default admin scopes are system-level (grants the privileged ops).
      expect(
        (jsonDecode(user.scopes!) as List).cast<String>(),
        contains('system/*.*'),
      );
    });

    test('stores a salted hash, never the plaintext password', () async {
      await AdminProvisioning.createInitialAdmin(db, 'operator', goodPassword);
      final user = await db.getUserByUsername('operator');

      expect(user!.passwordHash, isNot(contains(goodPassword)));
      expect(user.salt, isNotEmpty);
      // The stored hash verifies against the original password.
      expect(
        await PasswordHasher.verifyPassword(
          goodPassword,
          user.salt,
          user.passwordHash,
        ),
        isTrue,
      );
    });

    test('refuses when a user already exists (bootstrap is one-time)',
        () async {
      final first = await AdminProvisioning.createInitialAdmin(
        db,
        'operator',
        goodPassword,
      );
      expect(first.ok, isTrue);

      final second = await AdminProvisioning.createInitialAdmin(
        db,
        'intruder',
        goodPassword,
      );
      expect(second.status, AdminSetupStatus.alreadyExists);
      expect(second.ok, isFalse);
      // No second account was created.
      expect(await db.getUserCount(), 1);
      expect(await db.getUserByUsername('intruder'), isNull);
    });

    test('rejects a too-short username without creating anything', () async {
      final result = await AdminProvisioning.createInitialAdmin(
        db,
        'ab',
        goodPassword,
      );
      expect(result.status, AdminSetupStatus.invalid);
      expect(result.message, contains('3'));
      expect(await db.getUserCount(), 0);
    });

    test('rejects a password that fails policy (too short)', () async {
      final result =
          await AdminProvisioning.createInitialAdmin(db, 'operator', 'short');
      expect(result.status, AdminSetupStatus.invalid);
      expect(result.message, isNotNull);
      expect(await db.getUserCount(), 0);
    });

    test('trims surrounding whitespace from the username', () async {
      final result = await AdminProvisioning.createInitialAdmin(
        db,
        '  operator  ',
        goodPassword,
      );
      expect(result.ok, isTrue);
      expect(await db.getUserByUsername('operator'), isNotNull);
    });
  });

  group('AdminProvisioning.recoverAdministrator', () {
    const newPassword = 'recovered at the main server 2026';

    Future<int> account(String name, String role, {bool active = true}) async {
      final salt = PasswordHasher.generateSalt();
      final id = await db.createUser(
        username: name,
        passwordHash: await PasswordHasher.hashPassword('forgotten-one', salt),
        salt: salt,
        role: role,
      );
      if (!active) await db.deactivateUser(id);
      return id;
    }

    test(
        'gives an administrator a new password, ends its wait, lock and '
        'sessions, and records it', () async {
      final id = await account('operator', 'admin');
      final none = await unusablePassword();
      await db.awaitOwner(
        id,
        none.hash,
        none.salt,
        DateTime.now().add(const Duration(hours: 1)),
        vouchedBy: FhirAntDb.vouchedByNobodyKnown,
      );
      await db.lockAccount(id, DateTime.now().add(const Duration(hours: 1)));
      final generation = (await db.getUserById(id))!.tokenGeneration;

      expect(
        await AdminProvisioning.recoverAdministrator(
          db,
          'operator',
          newPassword,
        ),
        isNull,
      );

      final user = (await db.getUserById(id))!;
      expect(user.awaitingOwnerUntil, isNull);
      expect(user.lockedUntil, isNull);
      expect(user.tokenGeneration, generation + 1);
      expect(
        await checkCredentials(db, 'operator', newPassword),
        isA<CredentialOk>(),
      );
      final events = await db.getResourcesByType(
        fhir.R4ResourceType.AuditEvent,
      );
      final recorded = events.whereType<fhir.AuditEvent>().single;
      expect(recorded.type.code?.valueString, '110113');
      expect(recorded.subtype!.single.code?.valueString, '110137');
      expect(recorded.agent.single.who?.display?.valueString, 'operator');
      expect(
        recorded.agent.single.who?.identifier?.value?.valueString,
        '$id',
      );
    });

    test('refuses an account that is not an active administrator', () async {
      await account('clinician-one', 'clinician');
      await account('switched-off', 'admin', active: false);
      for (final name in ['clinician-one', 'switched-off', 'nobody-here']) {
        expect(
          await AdminProvisioning.recoverAdministrator(db, name, newPassword),
          'There is no active administrator by that name.',
          reason: name,
        );
        expect(
          await checkCredentials(db, name, newPassword),
          isNot(isA<CredentialOk>()),
          reason: name,
        );
      }
    });

    test('holds the new password to the policy', () async {
      await account('operator', 'admin');
      expect(
        await AdminProvisioning.recoverAdministrator(db, 'operator', 'short'),
        isNotNull,
      );
      expect(
        await checkCredentials(db, 'operator', 'forgotten-one'),
        isA<CredentialOk>(),
      );
    });
  });
}
