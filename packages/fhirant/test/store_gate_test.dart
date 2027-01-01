// Real Argon2id on every lock, sign-in and password.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/services/store_vault.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_vault.dart';

class _MemoryStash implements PlainKeyStash {
  String? key;

  @override
  Future<String?> read() async => key;

  @override
  Future<void> write(String k) async => key = k;

  @override
  Future<void> delete() async => key = null;
}

/// The phone app's way to its records in Secure mode (HIPAA risk R1: a lost
/// phone opened them to anyone who could unlock it). A real store on
/// disk, the server's own sign-in, real Argon2id; the phone's vault is a
/// stand-in that really encrypts ([FakeVault]).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const admin = 'admin-one';
  const adminPassword = 'Admin-own-pass-7q';
  const second = 'admin-two';
  const secondPassword = 'Second-own-pass-7q';

  late Directory docs;
  late Directory lockDir;
  late _MemoryStash stash;
  late FakeVault vault;
  // The key the store file was made with: opening it with another fails,
  // as SQLCipher does.
  String? fileKey;
  final gates = <StoreGate>[];

  QueryExecutor opener(File file, String key) {
    fileKey ??= key;
    if (key != fileKey) {
      throw StateError('file is not a database (wrong key)');
    }
    return NativeDatabase(file);
  }

  DatabaseService newDatabase() => DatabaseService(
        stash: stash,
        documents: () async => docs,
        opener: opener,
      );

  StoreGate newGate({required bool secure}) {
    final gate = StoreGate(
      database: newDatabase(),
      locks: StoreLocks(lockDir, vault),
      secure: secure,
      breachedPasswords: null,
      openConsole: (gate) async => DeviceConsole(
        gate.database.db,
        jwtSecret: 'app-test-secret',
        breachedPasswords: null,
        passwordWatch: gate,
      ),
    );
    gates.add(gate);
    return gate;
  }

  /// The app closed and opened again: a new gate over the same files.
  Future<StoreGate> restart(StoreGate old, {bool secure = true}) async {
    await old.session?.end();
    await old.database.close();
    final gate = newGate(secure: secure);
    await gate.start();
    return gate;
  }

  /// A store from before this change, in Secure mode: its key in the clear,
  /// one administrator.
  Future<void> seedStore() async {
    final db = newDatabase();
    await db.initialize();
    await AdminProvisioning.createInitialAdmin(db.db, admin, adminPassword);
    await db.close();
  }

  Future<int> addSecondAdmin(FhirAntDb db) async {
    final salt = PasswordHasher.generateSalt();
    return db.createUser(
      username: second,
      passwordHash: await PasswordHasher.hashPassword(secondPassword, salt),
      salt: salt,
      role: 'admin',
    );
  }

  setUp(() async {
    docs = await Directory.systemTemp.createTemp('gate');
    lockDir = Directory('${docs.path}/store_locks');
    stash = _MemoryStash();
    vault = FakeVault();
    fileKey = null;
  });

  tearDown(() async {
    for (final g in gates) {
      await g.session?.end();
      await g.database.close();
      g.dispose();
    }
    gates.clear();
    await docs.delete(recursive: true);
  });

  test(
      'a Secure store from before is locked at the first administrator '
      'sign-in: a recovery code is made and the key in the clear deleted',
      () async {
    await seedStore();
    final gate = newGate(secure: true);
    await gate.start();
    expect(gate.state, GateState.signIn);
    expect(gate.storeOpen, isTrue);

    expect(await gate.signIn(admin, adminPassword), isTrue);
    expect(gate.state, GateState.open);
    expect(await gate.locks.anyLock(), isTrue);
    expect(gate.recoveryCodeToShow, isNotNull);
    expect(gate.locks.hasRecovery, isTrue);
    expect(stash.key, isNull);
  });

  test(
      'then the store opens only with the password and the screen lock; '
      'nothing opens it before', () async {
    await seedStore();
    var gate = newGate(secure: true);
    await gate.start();
    await gate.signIn(admin, adminPassword);

    gate = await restart(gate);
    expect(gate.state, GateState.locked);
    expect(gate.storeOpen, isFalse);

    expect(await gate.signIn(admin, 'not-the-password'), isFalse);
    expect(gate.message, 'Wrong username or password.');
    expect(gate.storeOpen, isFalse);

    vault.refuse = VaultFailure.cancelled;
    expect(await gate.signIn(admin, adminPassword), isFalse);
    expect(gate.message, "The phone's screen lock was not confirmed.");
    expect(gate.storeOpen, isFalse);

    vault.refuse = null;
    expect(await gate.signIn(admin, adminPassword), isTrue);
    expect(gate.state, GateState.open);
    expect(gate.storeOpen, isTrue);
  });

  test('a password changed through the server moves the lock', () async {
    await seedStore();
    var gate = newGate(secure: true);
    await gate.start();
    await gate.signIn(admin, adminPassword);
    final console = await gate.session!.console();
    final changed = await console.changeOwnPassword(
      gate.session!.session!,
      adminPassword,
      'Admin-new-pass-8q',
    );
    expect(changed.ok, isTrue, reason: '${changed.refusal?.message}');

    gate = await restart(gate);
    expect(await gate.signIn(admin, adminPassword), isFalse);
    expect(gate.storeOpen, isFalse);
    expect(await gate.signIn(admin, 'Admin-new-pass-8q'), isTrue);
  });

  test('switching an administrator off through the server takes their lock',
      () async {
    await seedStore();
    var gate = newGate(secure: true);
    await gate.start();
    final secondId = await addSecondAdmin(gate.database.db);
    await gate.signIn(second, secondPassword);
    expect(gate.locks.lockFileFor(second).existsSync(), isTrue);
    await gate.session!.end();
    await gate.signIn(admin, adminPassword);

    var console = await gate.session!.console();
    final off = await console.setActive(
      gate.session!.session!,
      secondId,
      active: false,
    );
    // With two administrators, switching one off waits for the other
    // (Grey 2026-12-31); nothing is taken until it is approved.
    expect(off.value, AdminStep.waits, reason: '${off.refusal?.message}');
    expect(gate.locks.lockFileFor(second).existsSync(), isTrue);
    await gate.session!.end();

    // The administrator it is about approves it, as their consent.
    await gate.signIn(second, secondPassword);
    console = await gate.session!.console();
    final waiting = await console.adminChanges(gate.session!.session!);
    final approved = await console.approveAdminChange(
      gate.session!.session!,
      waiting.value!.single.id,
    );
    expect(approved.ok, isTrue, reason: '${approved.refusal?.message}');
    expect(gate.locks.lockFileFor(second).existsSync(), isFalse);

    gate = await restart(gate);
    expect(await gate.signIn(second, secondPassword), isFalse);
    expect(gate.storeOpen, isFalse);
  });

  test(
      'a lock the server no longer honours opens the key, and the store '
      'closes again', () async {
    await seedStore();
    var gate = newGate(secure: true);
    await gate.start();
    final secondId = await addSecondAdmin(gate.database.db);
    await gate.signIn(second, secondPassword);
    await gate.session!.end();
    await gate.signIn(admin, adminPassword);
    // Switched off behind the server's back: no word reached the lock.
    await gate.database.db.deactivateUser(secondId);

    gate = await restart(gate);
    expect(await gate.signIn(second, secondPassword), isFalse);
    expect(gate.message, 'Invalid username or password');
    expect(gate.storeOpen, isFalse);
    expect(gate.state, GateState.locked);
    expect(await gate.signIn(admin, adminPassword), isTrue);
  });

  test('a clinician gets no further than the sign-in', () async {
    await seedStore();
    final gate = newGate(secure: true);
    await gate.start();
    final salt = PasswordHasher.generateSalt();
    await gate.database.db.createUser(
      username: 'nurse-one',
      passwordHash: await PasswordHasher.hashPassword('Nurse-pass-7q12', salt),
      salt: salt,
    );
    expect(await gate.signIn('nurse-one', 'Nurse-pass-7q12'), isFalse);
    expect(
      gate.message,
      'Only an administrator can open FHIR ANT on this phone.',
    );
    expect(gate.state, GateState.signIn);
    expect(gate.locks.lockFileFor('nurse-one').existsSync(), isFalse);
  });

  test('when the sign-in ends the records are hidden; the store stays open',
      () async {
    await seedStore();
    final gate = newGate(secure: true);
    await gate.start();
    await gate.signIn(admin, adminPassword);
    await gate.session!.end('Signed out when the app left the screen.');
    expect(gate.state, GateState.signIn);
    expect(gate.storeOpen, isTrue);
    expect(gate.message, 'Signed out when the app left the screen.');
    expect(await gate.signIn(admin, adminPassword), isTrue);
  });

  test(
      'the recovery code opens the store, an administrator gets a new '
      'password, and the code is replaced', () async {
    await seedStore();
    var gate = newGate(secure: true);
    await gate.start();
    await gate.signIn(admin, adminPassword);
    final firstCode = gate.recoveryCodeToShow!;

    gate = await restart(gate);
    expect(await gate.recover('not-a-code'), isFalse);
    expect(gate.storeOpen, isFalse);
    expect(await gate.recover(RecoveryCode.format(firstCode)), isTrue);
    expect(gate.state, GateState.recovering);
    expect(
      await gate.finishRecovery('nobody-here', 'Recovered-pass-9z'),
      'There is no active administrator by that name.',
    );
    expect(await gate.finishRecovery(admin, 'Recovered-pass-9z'), isNull);
    expect(gate.state, GateState.open);
    final nextCode = gate.recoveryCodeToShow!;
    expect(nextCode, isNot(firstCode));

    final events = (await gate.database.db
            .getResourcesByType(fhir.R4ResourceType.AuditEvent))
        .whereType<fhir.AuditEvent>()
        .where(
          (e) =>
              e.subtype?.any((c) => c.code?.valueString == '110137') ?? false,
        );
    expect(events, hasLength(1));

    gate = await restart(gate);
    expect(await gate.recover(firstCode), isFalse);
    expect(await gate.signIn(admin, adminPassword), isFalse);
    expect(await gate.signIn(admin, 'Recovered-pass-9z'), isTrue);
  });

  test('a fresh install in Secure mode asks for its administrator first',
      () async {
    final gate = newGate(secure: true);
    await gate.start();
    expect(gate.state, GateState.needsAdministrator);
    expect(
      await gate.createAdministrator(admin, adminPassword),
      isNull,
    );
    expect(gate.state, GateState.open);
    expect(await gate.locks.anyLock(), isTrue);
    expect(stash.key, isNull);
  });

  test('Experimentation mode opens with no one and locks nothing', () async {
    await seedStore();
    final gate = newGate(secure: false);
    await gate.start();
    expect(gate.state, GateState.open);
    // An administrator's sign-in through the server makes no lock.
    expect(await gate.signIn(admin, adminPassword), isTrue);
    expect(await gate.locks.anyLock(), isFalse);
    expect(stash.key, isNotNull);
  });

  test('back to Experimentation keeps the key in the clear again', () async {
    await seedStore();
    var gate = newGate(secure: true);
    await gate.start();
    await gate.signIn(admin, adminPassword);
    expect(stash.key, isNull);
    await gate.useExperimentation();
    expect(stash.key, isNotNull);
    gate = await restart(gate, secure: false);
    expect(gate.state, GateState.open);
  });

  test('Secure mode is refused on a phone with no screen lock', () async {
    vault = FakeVault(
      vaultStatus: const VaultStatus(
        screenLockSet: false,
        securityLevel: 'none',
        platform: 'test',
      ),
    );
    await seedStore();
    final gate = newGate(secure: false);
    await gate.start();
    expect(await gate.useSecure(), startsWith('Set a screen lock'));
    expect(gate.secure, isFalse);
    expect(gate.state, GateState.open);
  });

  test('switching to Secure mode asks for a sign-in, which locks the store',
      () async {
    await seedStore();
    final gate = newGate(secure: false);
    await gate.start();
    expect(await gate.useSecure(), isNull);
    expect(gate.state, GateState.signIn);
    expect(await gate.signIn(admin, adminPassword), isTrue);
    expect(await gate.locks.anyLock(), isTrue);
    expect(stash.key, isNull);
  });

  test(
      'when the vault cannot lock the store, the key stays in the clear and '
      'the administrator is told', () async {
    await seedStore();
    vault.failSeal = true;
    final gate = newGate(secure: true);
    await gate.start();
    expect(await gate.signIn(admin, adminPassword), isTrue);
    expect(await gate.locks.anyLock(), isFalse);
    expect(stash.key, isNotNull);
    expect(gate.lockProblem, startsWith('The records on this phone could not'));
    expect(gate.recoveryCodeToShow, isNull);
  });
}
