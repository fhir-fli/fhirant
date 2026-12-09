import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:test/test.dart';

/// REVIEW-2026-09-17 A11. A login was 290–337 ms of PBKDF2 on the server
/// isolate, at 120,000 iterations. OWASP Password Storage Cheat Sheet (raw
/// markdown read 2026-09-17), verbatim: "Use Argon2id with a minimum
/// configuration of 19 MiB of memory, an iteration count of 2, and 1
/// degree of parallelism." New hashes are that, computed off the server
/// isolate; the two older formats still verify and are re-hashed on the
/// next login.
void main() {
  group('PasswordHasher', () {
    test('hash + verify roundtrip succeeds', () async {
      final salt = PasswordHasher.generateSalt();
      final hash = await PasswordHasher.hashPassword('MySecureP@ss1', salt);
      expect(
        await PasswordHasher.verifyPassword('MySecureP@ss1', salt, hash),
        isTrue,
      );
    });

    test('wrong password fails verification', () async {
      final salt = PasswordHasher.generateSalt();
      final hash = await PasswordHasher.hashPassword('MySecureP@ss1', salt);
      expect(
        await PasswordHasher.verifyPassword('WrongPassword', salt, hash),
        isFalse,
      );
    });

    test("new hashes are Argon2id at OWASP's minimum, self-describing",
        () async {
      final salt = PasswordHasher.generateSalt();
      final hash = await PasswordHasher.hashPassword('MySecureP@ss1', salt);
      // argon2id$m=<KiB>,t=<iterations>,p=<lanes>$<hex>
      final parts = hash.split(r'$');
      expect(parts, hasLength(3));
      expect(parts[0], 'argon2id');
      expect(parts[1], 'm=19456,t=2,p=1');
      expect(parts[2], hasLength(64));
      final legacyHmac = Hmac(sha256, utf8.encode(salt))
          .convert(utf8.encode('MySecureP@ss1'))
          .toString();
      expect(hash, isNot(contains(legacyHmac)));
    });

    test('the salt changes the derived hash', () async {
      final hashA =
          await PasswordHasher.hashPassword('same-password', 'salt-aaa');
      final hashB =
          await PasswordHasher.hashPassword('same-password', 'salt-aab');
      expect(hashA, isNot(hashB));
    });

    test('a salt under 8 bytes is refused, not hashed', () {
      // The RustCrypto argon2 crate's MIN_SALT_LEN, after the reference
      // implementation; pointycastle took any length. generateSalt's are
      // 44 bytes, and every account's salt comes from it.
      expect(PasswordHasher.generateSalt(), hasLength(44));
      expect(
        () => PasswordHasher.hashPasswordSync('p', 'salt-12'),
        throwsArgumentError,
      );
      expect(PasswordHasher.hashPasswordSync('p', 'salt-123'), isNotEmpty);
    });

    test('the hash is computed off the calling isolate', () async {
      // A zero timer on this isolate runs before the hash's result arrives;
      // it could not if the hash held the isolate, because the result is
      // then already there when the timer runs. Judged by order, not by
      // time: a 5 ms timer against half the hash time failed in CI
      // 2026-12-07 once the hash took 11.8 ms (timer at 5.99 ms), and a
      // 50 ms bound failed at load average 22.6.
      var hashDone = false;
      final hashing = PasswordHasher.hashPassword('p', 'salt-for-timer')
          .then((_) => hashDone = true);
      await Future<void>.delayed(Duration.zero);
      expect(
        hashDone,
        isFalse,
        reason: 'the isolate was held: the hash was done before a zero '
            'timer on this isolate could run',
      );
      await hashing;
    });

    test('a hash in any other format does not verify', () async {
      // A bare HMAC-SHA256 of the password with its salt is the right
      // digest of the right inputs, and still not a hash this server wrote.
      final hmac = Hmac(sha256, utf8.encode('salt-123'))
          .convert(utf8.encode('p'))
          .toString();
      expect(
        await PasswordHasher.verifyPassword('p', 'salt-123', hmac),
        isFalse,
      );
    });
  });
}
