import 'package:flutter/services.dart';

/// What the phone's vault reports about itself.
class VaultStatus {
  const VaultStatus({
    required this.screenLockSet,
    required this.securityLevel,
    required this.platform,
  });

  /// Whether the phone has a screen lock (PIN, pattern or password).
  final bool screenLockSet;

  /// Where the vault's key is held: `strongbox`, `tee`, `software`,
  /// `unknown`, or `none` when there is no screen lock to bind it to.
  final String securityLevel;

  final String platform;

  /// Whether the store may be locked on this phone: a screen lock, and a key
  /// held in secure hardware. A key in software protects nothing from
  /// someone who can read the app's files.
  bool get usable =>
      screenLockSet && (securityLevel == 'strongbox' || securityLevel == 'tee');

  /// Why [usable] is false, in words for the administrator; null when usable.
  String? get refusal {
    if (!screenLockSet) {
      return 'Set a screen lock (PIN, pattern or password) on this phone '
          'first. Secure mode locks the records with it.';
    }
    if (!usable) {
      return 'This phone cannot keep a key in secure hardware '
          '($securityLevel), so Secure mode cannot lock the records here.';
    }
    return null;
  }
}

/// Why the vault refused.
enum VaultFailure {
  /// The person closed the screen-lock prompt.
  cancelled,

  /// The phone's screen lock was removed or reset, which destroys the
  /// vault's key: what it sealed can never be opened again.
  invalidated,

  /// The phone has no screen lock.
  noScreenLock,

  /// Anything else; [VaultException.message] says what.
  failure,
}

class VaultException implements Exception {
  const VaultException(this.failure, this.message);
  final VaultFailure failure;
  final String message;

  @override
  String toString() => 'VaultException(${failure.name}): $message';
}

/// The phone's half of the store lock: a key in the phone's secure
/// hardware that opens only after the person confirms the phone's screen
/// lock (android StoreVault.kt).
///
/// [seal] needs no one at the phone, so the server can lock the store key
/// again when a password changes; [open] asks for the screen lock.
abstract interface class StoreVault {
  Future<VaultStatus> status();

  /// [secret] sealed so that only [open] can read it.
  Future<Uint8List> seal(Uint8List secret);

  /// What [seal] sealed, after the person confirms the phone's screen lock.
  /// Throws [VaultException].
  Future<Uint8List> open(Uint8List sealed);
}

/// The Android vault, over the `fhirant/store_vault` channel.
class PlatformStoreVault implements StoreVault {
  const PlatformStoreVault();

  static const _channel = MethodChannel('fhirant/store_vault');

  @override
  Future<VaultStatus> status() async {
    final map = await _call<Map<Object?, Object?>>('status', const {});
    return VaultStatus(
      screenLockSet: map['screenLockSet']! as bool,
      securityLevel: map['securityLevel']! as String,
      platform: map['platform']! as String,
    );
  }

  @override
  Future<Uint8List> seal(Uint8List secret) =>
      _call<Uint8List>('seal', {'secret': secret});

  @override
  Future<Uint8List> open(Uint8List sealed) => _call<Uint8List>('open', {
        'sealed': sealed,
        'title': 'Open FHIR ANT',
        'subtitle': 'Use the code that unlocks this phone',
        // The second prompt, when the phone dropped the first because it
        // stayed open too long (StoreVault.kt, confirm).
        'retry': 'That took too long. Please try again.',
      });

  static Future<T> _call<T>(String method, Map<String, Object?> args) async {
    try {
      final answer = await _channel.invokeMethod<T>(method, args);
      if (answer == null) {
        throw VaultException(VaultFailure.failure, '$method answered nothing');
      }
      return answer;
    } on PlatformException catch (e) {
      final failure = VaultFailure.values.firstWhere(
        (f) => f.name == e.code,
        orElse: () => VaultFailure.failure,
      );
      throw VaultException(failure, e.message ?? e.code);
    } on MissingPluginException {
      throw const VaultException(
        VaultFailure.failure,
        'This platform has no vault: the store lock is built for Android',
      );
    }
  }
}
