import 'dart:math';
import 'dart:typed_data';

import 'package:fhirant/src/services/store_vault.dart';
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show aes256GcmOpen, aes256GcmSeal;

/// A vault for tests: it really encrypts, under a key of its own, so what
/// it seals cannot be read without it, and [open] asks a "person" first:
/// [confirm] answers whether the screen lock was confirmed.
class FakeVault implements StoreVault {
  FakeVault({
    this.vaultStatus = const VaultStatus(
      screenLockSet: true,
      securityLevel: 'tee',
      platform: 'test',
    ),
  });

  final VaultStatus vaultStatus;
  final Uint8List _key = _random(32);

  /// The person's answer to the screen-lock prompt.
  VaultFailure? refuse;

  /// How many times the screen lock was asked for.
  int opens = 0;

  @override
  Future<VaultStatus> status() async => vaultStatus;

  /// Whether sealing fails, as on a platform with no vault.
  bool failSeal = false;

  @override
  Future<Uint8List> seal(Uint8List secret) async {
    if (failSeal) {
      throw const VaultException(VaultFailure.failure, 'no vault here');
    }
    final nonce = _random(12);
    return Uint8List.fromList([
      ...nonce,
      ...aes256GcmSeal(key: _key, nonce: nonce, plaintext: secret),
    ]);
  }

  @override
  Future<Uint8List> open(Uint8List sealed) async {
    opens++;
    final why = refuse;
    if (why != null) throw VaultException(why, 'refused in the test');
    final plain = aes256GcmOpen(
      key: _key,
      nonce: sealed.sublist(0, 12),
      ciphertext: sealed.sublist(12),
    );
    if (plain == null) {
      throw const VaultException(VaultFailure.invalidated, 'not ours');
    }
    return plain;
  }

  static Uint8List _random(int n) {
    final r = Random.secure();
    return Uint8List.fromList(List<int>.generate(n, (_) => r.nextInt(256)));
  }
}
