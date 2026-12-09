import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/audit_feed.dart' show deviceIdSystem;
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show AuditQueue, auditUserIdentifierSystem;
import 'package:fhirant_server/src/utils/breached_passwords.dart';
import 'package:fhirant_server/src/utils/password_hasher.dart';
import 'package:fhirant_server/src/utils/password_policy.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';

/// Outcome of an admin-provisioning attempt.
enum AdminSetupStatus {
  /// The initial admin account was created.
  created,

  /// A user already exists — bootstrap is a one-time operation.
  alreadyExists,

  /// The username or password failed validation ([AdminSetupResult.message]).
  invalid,
}

/// Result of [AdminProvisioning.createInitialAdmin].
class AdminSetupResult {
  const AdminSetupResult(this.status, {this.message, this.userId});

  final AdminSetupStatus status;

  /// A human-readable reason when [status] is [AdminSetupStatus.invalid].
  final String? message;

  /// The new user's id when [status] is [AdminSetupStatus.created].
  final int? userId;

  bool get ok => status == AdminSetupStatus.created;
}

/// Creates the single initial administrator account for a fresh server.
///
/// This is the one credential a real (Secure-mode) deployment needs: the
/// administrator sets it up on first launch, and external LAN clients
/// authenticate with it. It is the same first-user bootstrap the HTTP
/// `/auth/register` endpoint performs, factored out so the app can provision
/// the admin directly against the local database without a running server.
class AdminProvisioning {
  AdminProvisioning._();

  /// Whether an active account with the admin role exists: the condition
  /// under which Secure mode has an administrator who can log in.
  static Future<bool> hasActiveAdmin(FhirAntDb db) async {
    final users = await db.getAllUsers();
    return users.any((u) => u.active && u.role == 'admin');
  }

  /// Minimum username length (mirrors the HTTP register handler).
  static const minUsernameLength = 3;

  /// Creates the initial admin account on a database that has **no users**.
  ///
  /// Fails with [AdminSetupStatus.alreadyExists] if any user already exists
  /// (bootstrap is one-time), or [AdminSetupStatus.invalid] if the username is
  /// too short or the password fails [PasswordPolicy], [breached] included
  /// (the server and the app pass `hibpBreachLookup`; null checks the local
  /// rules alone).
  static Future<AdminSetupResult> createInitialAdmin(
    FhirAntDb db,
    String username,
    String password, {
    BreachedPasswordLookup? breached,
  }) async {
    final trimmed = username.trim();
    if (trimmed.length < minUsernameLength) {
      return const AdminSetupResult(
        AdminSetupStatus.invalid,
        message: 'Username must be at least $minUsernameLength characters.',
      );
    }

    final policyError =
        await PasswordPolicy.check(password, breached: breached);
    if (policyError != null) {
      return AdminSetupResult(AdminSetupStatus.invalid, message: policyError);
    }

    // Bootstrap applies while the store has no active administrator. It
    // used to require an EMPTY user table, and the app's Secure switch
    // asked the same question, so a store holding only non-admin accounts
    // (or an account registered over the network in Experimentation mode)
    // was taken as provisioned and the dialog never shown
    // (REVIEW-2026-09-08 row 13).
    if (await hasActiveAdmin(db)) {
      return const AdminSetupResult(AdminSetupStatus.alreadyExists);
    }

    final salt = PasswordHasher.generateSalt();
    final hash = await PasswordHasher.hashPassword(password, salt);
    final scopes = jsonEncode(SmartScopeEnforcer.defaultScopesForRole('admin'));

    final id = await db.createUser(
      username: trimmed,
      passwordHash: hash,
      salt: salt,
      role: 'admin',
      scopes: scopes,
    );

    return AdminSetupResult(AdminSetupStatus.created, userId: id);
  }

  /// Gives the active administrator [username] the password [password],
  /// in the phone app's recovery, when nobody can sign in on the phone and
  /// the store was opened with its recovery code. Returns null when done,
  /// or why not: no such active administrator, or a password the policy
  /// refuses ([breached] as at [createInitialAdmin]).
  ///
  /// It ends the account's wait for its owner and its sessions, clears its
  /// lock, and records an AuditEvent naming the account: a Security Alert
  /// (DICOM 110113), "User security Attributes Changed" (DICOM 110137), the
  /// codes R4B's audit-event-type and audit-event-sub-type value sets list
  /// (hl7.fhir.r4b.core 4.3.0, CodeSystem-dicom-dcim.json).
  static Future<String?> recoverAdministrator(
    FhirAntDb db,
    String username,
    String password, {
    BreachedPasswordLookup? breached,
  }) async {
    final user = await db.getUserByUsername(username.trim());
    if (user == null || !user.active || user.role != 'admin') {
      return 'There is no active administrator by that name.';
    }
    final policyError =
        await PasswordPolicy.check(password, breached: breached);
    if (policyError != null) return policyError;

    final salt = PasswordHasher.generateSalt();
    await db.recoverPassword(
      user.id,
      await PasswordHasher.hashPassword(password, salt),
      salt,
    );

    final device = (await DeviceIdentity.load(db)).clientId;
    const dcm = 'http://dicom.nema.org/resources/ontology/DCM';
    final queue = AuditQueue(db)
      ..add(
        fhir.AuditEvent.fromJson({
          'resourceType': 'AuditEvent',
          'type': {
            'system': dcm,
            'code': '110113',
            'display': 'Security Alert',
          },
          'subtype': [
            {
              'system': dcm,
              'code': '110137',
              'display': 'User security Attributes Changed',
            },
          ],
          'action': 'U',
          'recorded': DateTime.now().toUtc().toIso8601String(),
          'outcome': '0',
          'outcomeDesc': 'The store was opened with its recovery code and '
              'this administrator was given a new password.',
          'agent': [
            {
              'who': {
                'identifier': {
                  'system': auditUserIdentifierSystem,
                  'value': '${user.id}',
                },
                'display': user.username,
              },
              'requestor': true,
            },
          ],
          'source': {
            'observer': {
              'identifier': {'system': deviceIdSystem, 'value': device},
              'display': 'FHIRant Server',
            },
          },
        }),
      );
    await queue.drain();
    return null;
  }
}
