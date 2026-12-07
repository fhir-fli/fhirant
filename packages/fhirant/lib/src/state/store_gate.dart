import 'dart:async';

import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant/src/services/server_service.dart';
import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/services/store_vault.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant_db/fhirant_db.dart' show User;
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show
        AdminProvisioning,
        BreachedPasswordLookup,
        DeviceConsole,
        PasswordWatch,
        hibpBreachLookup;
import 'package:flutter/foundation.dart';

/// Where the app stands on its way to the records.
enum GateState {
  /// The store is closed: an administrator's password and the phone's
  /// screen lock open it, or the recovery code does.
  locked,

  /// The store was opened with the recovery code: an administrator's new
  /// password is set next.
  recovering,

  /// Secure mode and the store holds no active administrator: one is
  /// created first.
  needsAdministrator,

  /// The store is open; in Secure mode an administrator must sign in before
  /// any screen shows a record.
  signIn,

  /// The records may be shown.
  open,

  /// Secure mode, a store file, and no way to open it: no key kept in the
  /// clear, no lock and no recovery code.
  unopenable,
}

/// Stands between the phone and its records (HIPAA risk R1 in
/// fhir-fli/hipaa-program 02-risk-analysis.md: anyone who could unlock a
/// lost site phone read every record, exported or restored the store).
///
/// Experimentation mode (`kDefaultAuthDisabled`, Grey 2026-07-20) is as it
/// was: the store key is kept by the phone in the clear and nothing asks who
/// holds it. In Secure mode the store key is kept only locked
/// ([StoreLocks]), under each administrator's password and the phone's
/// screen lock, and the app opens on a sign-in: no record, Export, Restore
/// or server start before an administrator signs in. The sign-in is the
/// server's own (`/auth/login`, through [DeviceConsole]: lockout and audit
/// apply) and is the Administration section's too. It ends when the app
/// leaves the screen or after an hour unused ([AdminSession]); the store
/// stays open for the running server, and the next sign-in needs only the
/// password.
///
/// The lock follows each administrator's password: the server tells this
/// gate ([PasswordWatch]) when one is proven at a sign-in or changed, and
/// when an administrator's password is reset, the account switched off or
/// given another role.
class StoreGate extends ChangeNotifier implements PasswordWatch {
  StoreGate({
    required this.database,
    required this.locks,
    required bool secure,
    required this.openConsole,
    this.breachedPasswords = hibpBreachLookup,
    Duration idleLimit = const Duration(hours: 1),
  })  : _secure = secure,
        _idleLimit = idleLimit;

  final DatabaseService database;
  final StoreLocks locks;

  /// Makes the console the sign-in goes through, over the open store; the
  /// app's passes the running server and this gate as its password watch.
  final Future<DeviceConsole> Function(StoreGate gate) openConsole;

  final BreachedPasswordLookup? breachedPasswords;
  final Duration _idleLimit;

  bool _secure;
  bool get secure => _secure;

  GateState _state = GateState.locked;
  GateState get state => _state;

  AdminSession? _session;

  /// The sign-in the screens use, while one is open.
  AdminSession? get session => _session;

  /// Why the last attempt did not get in, for the screen.
  String? message;

  /// A recovery code to show once, then forget.
  String? recoveryCodeToShow;

  /// Why the store stays unlocked in Secure mode, to show once.
  String? lockProblem;

  bool get storeOpen => database.isInitialized;

  /// Opens what can be opened without anyone: the store kept in the clear.
  Future<void> start() async {
    if (!_secure) {
      await database.initialize();
      _set(GateState.open);
      return;
    }
    final plain = await database.plainKey();
    if (plain != null) {
      // Not yet locked: a store from before this change, or one just
      // switched to Secure mode. Locked at the first administrator's
      // sign-in.
      await database.open(plain);
      await _afterOpen();
      return;
    }
    if (await locks.anyLock() || locks.hasRecovery) {
      _set(GateState.locked);
      return;
    }
    if (await database.storeFileExists()) {
      _set(GateState.unopenable);
      return;
    }
    // A fresh install in Secure mode: a new store.
    await database.initialize();
    await _afterOpen();
  }

  Future<void> _afterOpen() async {
    if (await AdminProvisioning.hasActiveAdmin(database.db)) {
      _set(GateState.signIn);
    } else {
      _set(GateState.needsAdministrator);
    }
  }

  /// Signs [username] in, opening the store with their password first when
  /// it is closed. Only an administrator gets in.
  Future<bool> signIn(String username, String password) async {
    message = null;
    var openedHere = false;
    if (!storeOpen) {
      switch (await locks.unlock(username, password)) {
        case Unlocked(:final storeKey):
          try {
            await database.open(storeKey);
          } catch (e, stack) {
            FhirantLogging()
                .logError('The unlocked store did not open', e, stack);
            message = 'The store did not open: $e';
            notifyListeners();
            return false;
          }
          openedHere = true;
        case NotUnlocked():
          message = 'Wrong username or password.';
          notifyListeners();
          return false;
        case UnlockWaiting(:final until):
          message = _waitMessage(until);
          notifyListeners();
          return false;
        case VaultRefused(:final failure):
          message = _vaultMessage(failure);
          notifyListeners();
          return false;
      }
    }

    final session = _session ??= AdminSession(
      () => openConsole(this),
      idleLimit: _idleLimit,
    )..addListener(_sessionChanged);
    final result = await session.signIn(username, password);
    if (!result.ok || !session.session!.isAdmin) {
      message = result.ok
          ? 'Only an administrator can open FHIR ANT on this phone.'
          : result.refusal!.message;
      if (result.ok) await session.end();
      // The password opened the lock but the server refused it (switched
      // off, locked out): the store closes again, and the console over it
      // goes with it.
      if (openedHere) {
        session
          ..removeListener(_sessionChanged)
          ..dispose();
        _session = null;
        await database.close();
      }
      notifyListeners();
      return false;
    }

    if (_secure) await _finishLocking();
    _set(GateState.open);
    return true;
  }

  /// Once an administrator has signed in on a store that is not locked
  /// yet: their sign-in locked it ([proven]); a recovery code is made, and
  /// the copy of the key kept in the clear is deleted.
  Future<void> _finishLocking() async {
    final key = database.storeKey!;
    if (await database.plainKey() == null) return;
    if (!await locks.anyLock()) {
      // The watch should have locked it at the sign-in (the vault refused,
      // or this platform has none). Without a lock the key in the clear is
      // the only way in, and stays; the administrator is told.
      lockProblem = 'The records on this phone could not be locked: anyone '
          'who can unlock the phone can open them. The log says why.';
      return;
    }
    if (!locks.hasRecovery) {
      recoveryCodeToShow = await locks.newRecoveryCode(key);
    }
    await database.forgetPlainKey();
  }

  /// Creates the first administrator (Secure mode, a store with none).
  Future<String?> createAdministrator(String username, String password) async {
    final result = await AdminProvisioning.createInitialAdmin(
      database.db,
      username,
      password,
      breached: breachedPasswords,
    );
    if (!result.ok) {
      return result.message ?? 'Could not create the administrator.';
    }
    await signIn(username.trim(), password);
    return null;
  }

  /// Opens the store with the recovery code. The person then gives an
  /// administrator a new password ([finishRecovery]).
  Future<bool> recover(String code) async {
    message = null;
    switch (await locks.unlockWithRecovery(code)) {
      case Unlocked(:final storeKey):
        await database.open(storeKey);
        _set(GateState.recovering);
        return true;
      case NotUnlocked():
        message = 'That is not the recovery code.';
      case UnlockWaiting(:final until):
        message = _waitMessage(until);
      case VaultRefused(:final failure):
        message = _vaultMessage(failure);
    }
    notifyListeners();
    return false;
  }

  /// Gives the administrator [username] the password [password] after
  /// [recover], signs them in, and replaces the recovery code, which has
  /// been used. Returns why not, or null.
  Future<String?> finishRecovery(String username, String password) async {
    final refused = await AdminProvisioning.recoverAdministrator(
      database.db,
      username,
      password,
      breached: breachedPasswords,
    );
    if (refused != null) return refused;
    if (!await signIn(username.trim(), password)) {
      return message ?? 'The sign-in failed.';
    }
    recoveryCodeToShow = await locks.newRecoveryCode(database.storeKey!);
    notifyListeners();
    return null;
  }

  /// A new recovery code in place of the old one, for an administrator who
  /// has lost theirs.
  Future<void> replaceRecoveryCode() async {
    recoveryCodeToShow = await locks.newRecoveryCode(database.storeKey!);
    notifyListeners();
  }

  /// The person has written the code down: it is not shown again.
  void recoveryCodeShown() {
    recoveryCodeToShow = null;
    notifyListeners();
  }

  /// The administrator has read [lockProblem].
  void lockProblemShown() {
    lockProblem = null;
    notifyListeners();
  }

  /// Switches to Experimentation mode: the store key is kept in the clear
  /// again and no sign-in is asked.
  Future<void> useExperimentation() async {
    await database.keepPlainKey();
    _secure = false;
    _set(GateState.open);
  }

  /// Switches to Secure mode. Returns why not (the phone has no screen lock,
  /// or no secure hardware), or null; the next administrator's sign-in
  /// locks the store.
  Future<String?> useSecure() async {
    final VaultStatus status;
    try {
      status = await locks.vault.status();
    } on VaultException catch (e) {
      return e.message;
    }
    final refusal = status.refusal;
    if (refusal != null) return refusal;
    _secure = true;
    await _session?.end();
    await _afterOpen();
    return null;
  }

  void _sessionChanged() {
    final s = _session;
    if (s == null || s.signedIn) return;
    // The sign-in ended (left the screen, an hour unused, signed out): the
    // records are hidden again; the store stays open for the server.
    if (_secure && _state == GateState.open) {
      message = s.endedBecause;
      _set(GateState.signIn);
    }
  }

  void _set(GateState state) {
    _state = state;
    notifyListeners();
  }

  static String _waitMessage(DateTime until) {
    final minutes = until.difference(DateTime.now()).inMinutes + 1;
    return 'Too many wrong tries. Try again in $minutes '
        'minute${minutes == 1 ? '' : 's'}.';
  }

  static String _vaultMessage(VaultException e) => switch (e.failure) {
        VaultFailure.cancelled => "The phone's screen lock was not confirmed.",
        VaultFailure.invalidated =>
          "This phone's screen lock was removed or changed since the "
              'records were locked, which destroys the key that opened them. '
              'Restore a backup to read them again.',
        VaultFailure.noScreenLock =>
          'This phone has no screen lock, and the records need it to open.',
        VaultFailure.failure => 'The phone could not open the lock: '
            '${e.message}',
      };

  // PasswordWatch: the server's word that a password was proven or set, or
  // taken away.

  @override
  Future<void> proven(User user, String password) async {
    if (!_secure || !user.active || user.role != 'admin') return;
    final key = database.storeKey;
    if (key == null) return;
    await locks.lock(user.username, password, key);
  }

  @override
  Future<void> withdrawn(User user) => locks.forget(user.username);

  @override
  void dispose() {
    _session?.removeListener(_sessionChanged);
    _session?.dispose();
    super.dispose();
  }
}

/// The console the gate's sign-in goes through: over [server]'s pipeline
/// while it runs, its own otherwise, with [gate] as its password watch.
Future<DeviceConsole> appConsole(
  StoreGate gate,
  ServerService server,
  Future<String> Function() jwtSecret,
) async =>
    DeviceConsole(
      gate.database.db,
      jwtSecret: await jwtSecret(),
      exportDir: await gate.database.getExportDir(),
      syncJobs: server.syncJobs,
      running: () => server.running,
      passwordWatch: gate,
    );
