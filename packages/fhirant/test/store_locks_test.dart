// Real Argon2id (19 MiB, OWASP's minimum) on every lock and try.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/services/store_vault.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_vault.dart';

/// The store key locked under each administrator's password and the
/// phone's screen lock (HIPAA risk R1: a lost site phone opened its
/// records to anyone who could unlock the phone).
void main() {
  const storeKey = 'the-store-key-0123456789abcdef0123456789abcdef';
  late Directory dir;
  late FakeVault vault;
  late StoreLocks locks;
  var now = DateTime(2026, 12, 7, 9);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('locks');
    vault = FakeVault();
    now = DateTime(2026, 12, 7, 9);
    locks = StoreLocks(dir, vault, now: () => now);
  });

  tearDown(() => dir.delete(recursive: true));

  test('the password opens the store key; a wrong one does not', () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    expect(await locks.anyLock(), isTrue);
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<Unlocked>().having((u) => u.storeKey, 'key', storeKey),
    );
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-8q'),
      isA<NotUnlocked>(),
    );
  });

  test('nothing on disk carries the key or the password', () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    for (final f in dir.listSync().whereType<File>()) {
      final bytes = await f.readAsBytes();
      final text = latin1.decode(bytes);
      expect(text, isNot(contains(storeKey)), reason: f.path);
      expect(text, isNot(contains('Admin-own-pass-7q')), reason: f.path);
      expect(text, isNot(contains('admin-one')), reason: f.path);
      expect(
        text,
        isNot(contains(base64Encode(utf8.encode(storeKey)))),
        reason: f.path,
      );
    }
  });

  test('without the screen lock nothing is tried, and no try is counted',
      () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    vault.refuse = VaultFailure.cancelled;
    for (var i = 0; i < 6; i++) {
      expect(
        await locks.unlock('admin-one', 'Admin-own-pass-7q'),
        isA<VaultRefused>(),
      );
    }
    vault.refuse = null;
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<Unlocked>(),
    );
  });

  test('a name with no lock asks for the screen lock as one with a lock does',
      () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    vault.opens = 0;
    expect(
      await locks.unlock('nobody-here', 'Admin-own-pass-7q'),
      isA<NotUnlocked>(),
    );
    expect(vault.opens, 1);
  });

  test("one name's lock does not open under another name", () async {
    await locks.lock('admin-one', 'Shared-pass-12345', storeKey);
    await locks.lock('admin-two', 'Other-pass-123456', storeKey);
    // admin-one's file put where admin-two's is looked for.
    final files = {
      for (final f in dir.listSync().whereType<File>())
        if (f.uri.pathSegments.last.startsWith('admin-')) f.path: f,
    };
    final one = locks.lockFileFor('admin-one');
    final two = locks.lockFileFor('admin-two');
    expect(files.keys, containsAll([one.path, two.path]));
    await one.copy(two.path);
    expect(
      await locks.unlock('admin-two', 'Shared-pass-12345'),
      isA<NotUnlocked>(),
    );
  });

  test('five wrong tries in a row stop every try for 15 minutes', () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    for (var i = 0; i < 5; i++) {
      expect(await locks.unlock('admin-one', 'wrong-$i'), isA<NotUnlocked>());
    }
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<UnlockWaiting>(),
    );
    now = now.add(const Duration(minutes: 14));
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<UnlockWaiting>(),
    );
    now = now.add(const Duration(minutes: 2));
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<Unlocked>(),
    );
  });

  test('a right password clears the count of wrong ones', () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    for (var i = 0; i < 4; i++) {
      await locks.unlock('admin-one', 'wrong-$i');
    }
    await locks.unlock('admin-one', 'Admin-own-pass-7q');
    for (var i = 0; i < 4; i++) {
      await locks.unlock('admin-one', 'wrong-$i');
    }
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<Unlocked>(),
    );
  });

  test('a forgotten lock opens nothing; a new password replaces the old',
      () async {
    await locks.lock('admin-one', 'Admin-own-pass-7q', storeKey);
    await locks.lock('admin-one', 'Admin-new-pass-8q', storeKey);
    expect(
      await locks.unlock('admin-one', 'Admin-own-pass-7q'),
      isA<NotUnlocked>(),
    );
    expect(
      await locks.unlock('admin-one', 'Admin-new-pass-8q'),
      isA<Unlocked>(),
    );
    await locks.forget('admin-one');
    expect(await locks.anyLock(), isFalse);
    expect(
      await locks.unlock('admin-one', 'Admin-new-pass-8q'),
      isA<NotUnlocked>(),
    );
  });

  test(
      'the recovery code opens the store, typed loosely; a new one '
      'replaces it', () async {
    final code = await locks.newRecoveryCode(storeKey);
    expect(code, hasLength(RecoveryCode.length));
    expect(locks.hasRecovery, isTrue);
    final typed = RecoveryCode.format(code).toLowerCase();
    expect(
      await locks.unlockWithRecovery(typed),
      isA<Unlocked>().having((u) => u.storeKey, 'key', storeKey),
    );
    final next = await locks.newRecoveryCode(storeKey);
    expect(next, isNot(code));
    expect(await locks.unlockWithRecovery(code), isA<NotUnlocked>());
    expect(await locks.unlockWithRecovery(next), isA<Unlocked>());
  });

  test('a recovery code is 120 bits of base32', () {
    final codes = {for (var i = 0; i < 200; i++) RecoveryCode.generate()};
    expect(codes, hasLength(200));
    for (final c in codes) {
      expect(c, matches(RegExp(r'^[A-Z2-7]{24}$')));
    }
    expect(
      RecoveryCode.normalize('abcd-efgh-ijkl-mnop-qrst-uvw0'),
      'ABCDEFGHIJKLMNOPQRSTUVWO',
    );
    expect(RecoveryCode.normalize('too-short'), isNull);
  });
}
