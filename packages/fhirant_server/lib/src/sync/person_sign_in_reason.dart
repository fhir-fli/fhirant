/// Why a person could not be signed in at a main server
/// (main_server_sync.dart).
library;

/// Why a person could not be signed in at the main server.
enum PersonSignInReason {
  /// The main server waits for an administrator to approve them on this
  /// phone.
  waiting,

  /// An administrator refused them on this phone.
  refused,

  /// Their account there is deactivated, or there is none.
  deactivated,

  /// The main server does not know this phone (RFC 6749 §5.2
  /// `invalid_client`): it is not joined, or was removed.
  unknownPhone,

  /// They signed out of this phone while the sync ran.
  signedOut,

  /// Some could sign in, but none may read every record, so none can be
  /// taken down.
  cannotReadAll,

  /// Any other refusal, or an answer not understood. (A main server out
  /// of reach is not a refusal: its socket or format error is thrown as
  /// it is.)
  other;

  /// The `reason` the main server's token endpoint gives (person_grant.dart,
  /// client_credentials.dart).
  static PersonSignInReason? fromWire(Object? value) => switch (value) {
        'waiting' => waiting,
        'refused' => refused,
        'deactivated' => deactivated,
        'unknownPhone' => unknownPhone,
        _ => null,
      };
}
