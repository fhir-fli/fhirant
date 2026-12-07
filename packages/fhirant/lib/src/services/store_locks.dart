import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:fhirant/src/services/store_vault.dart';
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show aes256GcmOpen, aes256GcmSeal, argon2id;
import 'package:fhirant_server/fhirant_server.dart'
    show lockoutDuration, maxFailedAttempts;
import 'package:flutter/foundation.dart' show visibleForTesting;

/// Argon2id settings for a lock, kept in each lock's file so they can be
/// raised later without breaking older locks.
class KdfParams {
  const KdfParams({
    required this.memoryKiB,
    required this.iterations,
    required this.lanes,
  });

  /// OWASP's minimum: "Use Argon2id with a minimum configuration of 19 MiB
  /// of memory, an iteration count of 2, and 1 degree of parallelism"
  /// (Password Storage Cheat Sheet), as scarab's PIN lock uses
  /// (scarab lib/core/security/pin_wrap.dart).
  static const owaspMinimum =
      KdfParams(memoryKiB: 19 * 1024, iterations: 2, lanes: 1);

  final int memoryKiB;
  final int iterations;
  final int lanes;
}

/// The saved recovery code: the way back in when nobody can sign in on this
/// phone. Ported from scarab (lib/core/security/recovery_code.dart): NIST SP
/// 800-63B-4 §4.2.1.1, at least 64 bits from an approved random generator,
/// printable for manual entry, replaced after each use. 24 characters of
/// base32 (RFC 4648, A-Z and 2-7) carry 120 bits; there is no 0, 1 or 8 to
/// confuse with O, I or B, and those are read as the letters.
abstract final class RecoveryCode {
  static const length = 24;
  static const _alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  static final _random = Random.secure();

  static String generate() => String.fromCharCodes(
        List<int>.generate(
          length,
          (_) => _alphabet.codeUnitAt(_random.nextInt(_alphabet.length)),
        ),
      );

  /// [input] as typed, made into a code: case, spaces and dashes ignored,
  /// 0/1/8 read as O/I/B. Null when it cannot be a code.
  static String? normalize(String input) {
    final s = input
        .toUpperCase()
        .replaceAll(RegExp(r'[\s-]'), '')
        .replaceAll('0', 'O')
        .replaceAll('1', 'I')
        .replaceAll('8', 'B');
    if (s.length != length) return null;
    for (final c in s.codeUnits) {
      if (!_alphabet.codeUnits.contains(c)) return null;
    }
    return s;
  }

  /// [code] in groups of four, for writing down: `ABCD-EFGH-…`.
  static String format(String code) => [
        for (var i = 0; i < code.length; i += 4)
          code.substring(i, min(i + 4, code.length)),
      ].join('-');
}

/// What an attempt to open the store with a password or the recovery code
/// came to.
sealed class UnlockResult {
  const UnlockResult();
}

/// The store key.
class Unlocked extends UnlockResult {
  const Unlocked(this.storeKey);
  final String storeKey;
}

/// The name and password (or the code) open nothing. One answer for an
/// unknown name and a wrong password.
class NotUnlocked extends UnlockResult {
  const NotUnlocked();
}

/// Too many wrong tries: none is taken until [until].
class UnlockWaiting extends UnlockResult {
  const UnlockWaiting(this.until);
  final DateTime until;
}

/// The phone's screen lock was not confirmed, or the vault refused.
class VaultRefused extends UnlockResult {
  const VaultRefused(this.failure);
  final VaultException failure;
}

/// The store key, locked under each phone administrator's password and
/// under the phone's screen lock, so the store cannot be opened without
/// both (HIPAA risk R1 in fhir-fli/hipaa-program 02-risk-analysis.md: a lost
/// site phone opened its records to anyone who could unlock the phone).
///
/// Each lock is the store key encrypted with AES-256-GCM under a key
/// Argon2id makes from the password ([KdfParams.owaspMinimum]), the
/// username bound in as associated data so one lock cannot pass for
/// another; that box is then sealed by the phone's vault ([StoreVault]), so
/// it cannot even be tried against passwords without the screen lock. A
/// wrong password fails the decryption itself: the password is checked by
/// cryptography, never by comparing values in app code (NIST SP 800-63B-4
/// §3.2.10, as scarab's pin_wrap.dart cites).
///
/// One more lock, under the recovery code, is the way in when every
/// administrator's password is forgotten.
///
/// Wrong tries are counted here, before the store opens: after
/// [maxFailedAttempts] in a row none is taken for [lockoutDuration], the
/// server's own sign-in limits.
///
/// Files, one per lock, in [dir] (the app's support directory, which
/// Android does not back up: `android:allowBackup="false"`).
class StoreLocks {
  StoreLocks(
    this.dir,
    this.vault, {
    this.params = KdfParams.owaspMinimum,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Directory dir;
  final StoreVault vault;
  final KdfParams params;
  final DateTime Function() _now;

  static const _adminPrefix = 'admin-';
  static const _recoveryFile = 'recovery.json';
  static const _canaryFile = 'canary.bin';
  static const _triesFile = 'tries.json';

  File _adminFile(String username) => File(
        '${dir.path}/$_adminPrefix'
        '${sha256.convert(utf8.encode(username))}.json',
      );

  /// The file [username]'s lock is kept in.
  @visibleForTesting
  File lockFileFor(String username) => _adminFile(username);

  static List<int> _adminAad(String username) =>
      utf8.encode('fhirant-store-lock:v1:$username');

  static final List<int> _recoveryAad =
      utf8.encode('fhirant-store-recovery:v1');

  /// Whether any administrator's lock exists.
  Future<bool> anyLock() async {
    if (!dir.existsSync()) return false;
    return dir
        .listSync()
        .whereType<File>()
        .any((f) => f.uri.pathSegments.last.startsWith(_adminPrefix));
  }

  /// Whether a recovery code has been made.
  bool get hasRecovery => File('${dir.path}/$_recoveryFile').existsSync();

  /// Locks [storeKey] under [username]'s [password], replacing any lock
  /// that name had. Needs no one at the phone.
  Future<void> lock(String username, String password, String storeKey) =>
      _write(_adminFile(username), password, _adminAad(username), storeKey);

  /// Removes [username]'s lock: their password no longer opens the store.
  Future<void> forget(String username) async {
    final f = _adminFile(username);
    if (f.existsSync()) await f.delete();
  }

  /// A new recovery code for [storeKey], replacing the old one, which stops
  /// working. The code is shown once and kept nowhere on the phone.
  Future<String> newRecoveryCode(String storeKey) async {
    final code = RecoveryCode.generate();
    await _write(
      File('${dir.path}/$_recoveryFile'),
      code,
      _recoveryAad,
      storeKey,
    );
    return code;
  }

  /// The store key, if [password] is [username]'s and the person confirms
  /// the phone's screen lock.
  Future<UnlockResult> unlock(String username, String password) =>
      _unlock(_adminFile(username), password, _adminAad(username));

  /// The store key, if [code] is the recovery code and the person confirms
  /// the phone's screen lock.
  Future<UnlockResult> unlockWithRecovery(String code) async {
    final normal = RecoveryCode.normalize(code);
    return _unlock(
      File('${dir.path}/$_recoveryFile'),
      // A code that cannot be one still costs a try and the same work.
      normal ?? code,
      _recoveryAad,
    );
  }

  Future<UnlockResult> _unlock(
    File file,
    String secret,
    List<int> aad,
  ) async {
    final waitUntil = await _waitingUntil();
    if (waitUntil != null) return UnlockWaiting(waitUntil);

    // A name with no lock asks for the screen lock and costs the same
    // derivation as one with a lock, so neither says which names have one.
    final exists = file.existsSync();
    final record = exists
        ? jsonDecode(await file.readAsString()) as Map<String, dynamic>
        : null;
    final Uint8List box;
    try {
      box = await vault.open(
        exists ? base64Decode(record!['sealed'] as String) : await _canary(),
      );
    } on VaultException catch (e) {
      return VaultRefused(e);
    }
    final p = record == null
        ? params
        : KdfParams(
            memoryKiB: record['m'] as int,
            iterations: record['t'] as int,
            lanes: record['p'] as int,
          );
    final salt = record == null
        ? _randomBytes(16)
        : base64Decode(record['salt'] as String);
    final kek = await _derive(secret, salt, p);
    if (record == null || box.length < 12) {
      await _failed();
      return const NotUnlocked();
    }
    final key = aes256GcmOpen(
      key: kek,
      nonce: box.sublist(0, 12),
      ciphertext: box.sublist(12),
      aad: aad,
    );
    if (key == null) {
      await _failed();
      return const NotUnlocked();
    }
    await _clearTries();
    return Unlocked(utf8.decode(key));
  }

  Future<void> _write(
    File file,
    String secret,
    List<int> aad,
    String storeKey,
  ) async {
    await dir.create(recursive: true);
    final salt = _randomBytes(16);
    final kek = await _derive(secret, salt, params);
    final nonce = _randomBytes(12);
    final box = Uint8List.fromList([
      ...nonce,
      ...aes256GcmSeal(
        key: kek,
        nonce: nonce,
        plaintext: utf8.encode(storeKey),
        aad: aad,
      ),
    ]);
    final sealed = await vault.seal(box);
    await _canary();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({
        'v': 1,
        'm': params.memoryKiB,
        't': params.iterations,
        'p': params.lanes,
        'salt': base64Encode(salt),
        'sealed': base64Encode(sealed),
      }),
      flush: true,
    );
    await tmp.rename(file.path);
  }

  /// A sealed box of nothing, opened when a name has no lock.
  Future<Uint8List> _canary() async {
    final f = File('${dir.path}/$_canaryFile');
    if (f.existsSync()) return f.readAsBytes();
    await dir.create(recursive: true);
    final sealed = await vault.seal(_randomBytes(32));
    await f.writeAsBytes(sealed, flush: true);
    return sealed;
  }

  static Future<Uint8List> _derive(
    String secret,
    List<int> salt,
    KdfParams p,
  ) {
    final password = utf8.encode(secret);
    // Argon2id holds its memory for a few hundred milliseconds: off the
    // screen's isolate.
    return Isolate.run(
      () => argon2id(
        password: password,
        salt: salt,
        memoryKiB: p.memoryKiB,
        iterations: p.iterations,
        lanes: p.lanes,
      ),
    );
  }

  static final _random = Random.secure();

  static Uint8List _randomBytes(int n) =>
      Uint8List.fromList(List<int>.generate(n, (_) => _random.nextInt(256)));

  File get _tries => File('${dir.path}/$_triesFile');

  Future<DateTime?> _waitingUntil() async {
    if (!_tries.existsSync()) return null;
    final t = jsonDecode(await _tries.readAsString()) as Map<String, dynamic>;
    final until = t['waitUntil'] as int?;
    if (until == null) return null;
    final at = DateTime.fromMillisecondsSinceEpoch(until);
    if (at.isAfter(_now())) return at;
    // The wait is over: the count starts again.
    await _tries.delete();
    return null;
  }

  Future<void> _failed() async {
    await dir.create(recursive: true);
    var failures = 0;
    if (_tries.existsSync()) {
      final t = jsonDecode(await _tries.readAsString()) as Map<String, dynamic>;
      failures = t['failures'] as int? ?? 0;
    }
    failures++;
    await _tries.writeAsString(
      jsonEncode({
        'failures': failures,
        if (failures >= maxFailedAttempts)
          'waitUntil': _now().add(lockoutDuration).millisecondsSinceEpoch,
      }),
      flush: true,
    );
  }

  Future<void> _clearTries() async {
    if (_tries.existsSync()) await _tries.delete();
  }
}
