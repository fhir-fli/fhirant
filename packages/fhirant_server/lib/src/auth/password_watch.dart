import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';

/// Told when an account's password is proven or set, and when what the
/// account may do changes, so something locked under that password can
/// follow the account.
///
/// The phone app keeps its store key locked under each administrator's
/// password (fhirant `services/store_locks.dart`): the store cannot be
/// opened without one. The server is the only place the password is seen
/// in the clear after it is first chosen, so it tells the app here. The
/// command-line server has no such lock and passes none.
abstract interface class PasswordWatch {
  /// [user] proved [password] at `/auth/login`, or set it as their new
  /// password at `/auth/password`. [user] is the account as it now stands.
  Future<void> proven(User user, String password);

  /// [user]'s password stopped being theirs (an administrator reset it), or
  /// the account was switched off or given another role. Whatever was
  /// locked under its password for its role is no longer theirs to open.
  Future<void> withdrawn(User user);
}

/// Calls [watch] with [call]; a failure there is logged and never fails
/// the request: the account change itself has been made.
Future<void> tellWatch(
  PasswordWatch? watch,
  Future<void> Function(PasswordWatch watch) call,
) async {
  if (watch == null) return;
  try {
    await call(watch);
  } catch (e, stack) {
    FhirantLogging().logError('The password watch failed', e, stack);
  }
}
