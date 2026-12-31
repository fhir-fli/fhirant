import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show requireAdmin;
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:shelf/shelf.dart';

/// The Administration screen's view of where this device's access log goes
/// (sync/audit_forwarder.dart): what the receiving server's administrator
/// registers (`client_id`, `jwks`, `system_scopes`), the receiving server,
/// how far sending has
/// got, and how many records wait.
Future<Map<String, dynamic>> auditForwardingStatus(FhirAntDb db) async {
  final identity = await DeviceIdentity.load(db);
  final state = await db.auditForwarding();
  return {
    'client_id': identity.clientId,
    'jwks': identity.publicJwks,
    // The access log, and, once the receiving server's administrator ticks
    // "Keeps this server's records", this server's records
    // (sync/records_upload.dart).
    'system_scopes': [auditForwardScope, deviceRecordsScope],
    // The server on the ground passes its phones' logs on
    // (audit_forwarder.dart); the cloud server's administrator registers
    // it as an app that may (`audit_forwarder`, audit_feed.dart).
    if (await db.relaysDeviceLogs()) 'audit_forwarder': true,
    'receiver': state?.receiver,
    if (await db.receiverChange() case final change?)
      'pending_change': {
        'receiver': change.receiver,
        if (change.receiverCertificate != null)
          'receiver_certificate': change.receiverCertificate,
        'requested_by': change.requestedByName,
        'requested_at': change.requestedAt.toUtc().toIso8601String(),
      },
    if (state != null) ...{
      if (state.receiverCertificate != null)
        'receiver_certificate': state.receiverCertificate,
      'waiting': await db.countAuditEventsAfter(state.sentThrough),
      if (state.lastAttempt != null)
        'last_attempt': state.lastAttempt!.toIso8601String(),
      if (state.lastSuccess != null)
        'last_success': state.lastSuccess!.toIso8601String(),
      if (state.lastError != null) 'last_error': state.lastError,
      if (state.recordsLastAttempt != null)
        'records_last_attempt': state.recordsLastAttempt!.toIso8601String(),
      if (state.recordsLastSuccess != null)
        'records_last_success': state.recordsLastSuccess!.toIso8601String(),
      if (state.recordsLastError != null)
        'records_last_error': state.recordsLastError,
    },
  };
}

Response _json(int status, Object body) => Response(
      status,
      body: jsonEncode(body),
      headers: {'Content-Type': 'application/json'},
    );

/// `GET /admin/audit-forwarding`.
Future<Response> getAuditForwardingHandler(
  Request request,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  return _json(200, await auditForwardingStatus(db));
}

/// `PUT /admin/audit-forwarding`: `{"receiver": "https://…",
/// "receiver_certificate": "ab:cd:…"}` sends the log there from
/// now on; `{"receiver": null}` stops sending.
///
/// That holds while no receiving server is set (200). Once one is, the
/// same body asks for a change and changes nothing: 202, and the status
/// carries it as `pending_change` until another administrator approves it
/// ([approveReceiverChangeHandler]) or any cancels it
/// ([cancelReceiverChangeHandler]). The receiving server is the level
/// above: this server sends it every record and takes what it sends down
/// as that level's, so one administrator alone does not choose another
/// (Grey 2026-12-30; `FhirAntDb.requestReceiverChange`).
///
/// The fingerprint is for a
/// receiving server whose certificate no authority signed (a phone's), as
/// that server shows it. A new receiving server starts from the oldest
/// record this device holds.
/// https only: the TLS requirement of SMART Backend Services is quoted,
/// with where it was read, in sync/audit_forwarder.dart.
Future<Response> putAuditForwardingHandler(
  Request request,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final Object? body;
  try {
    body = jsonDecode(await request.readAsString());
  } on FormatException catch (e) {
    return _json(400, {'error': 'Body is not JSON: ${e.message}'});
  }
  if (body is! Map<String, dynamic> || !body.containsKey('receiver')) {
    return _json(
      400,
      {'error': 'The body must be {"receiver": <URL or null>}'},
    );
  }
  final by = await _administrator(request, db);
  if (by == null) return _noAccount;
  final asked = _receiverOf(body);
  if (asked.refusal != null) return asked.refusal!;
  final waits = await db.requestReceiverChange(
    asked.receiver,
    certificate: asked.certificate,
    by: by.accountKey,
    byName: by.username,
  );
  return _json(waits == null ? 200 : 202, await auditForwardingStatus(db));
}

/// The administrator's account [request] is made as, or null when it is
/// made as none here (authentication is off).
Future<User?> _administrator(Request request, FhirAntDb db) async {
  final caller = request.context['auth_user'];
  final id = caller is Map<String, dynamic> ? caller['userId'] : null;
  if (id is! int || id < 0) return null;
  return db.getUserById(id);
}

Response get _noAccount => _json(403, {
      'error': 'The receiving server is set and changed by an '
          "administrator's own account",
    });

/// The receiving server and fingerprint a [body] names, as the store
/// keeps them (null receiver: none), or the refusal.
({String? receiver, String? certificate, Response? refusal}) _receiverOf(
  Map<String, dynamic> body,
) {
  final receiver = body['receiver'];
  if (receiver == null) {
    return (receiver: null, certificate: null, refusal: null);
  }
  final uri = receiver is String ? Uri.tryParse(receiver.trim()) : null;
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return (
      receiver: null,
      certificate: null,
      refusal: _json(400, {
        'error': "receiver must be the receiving server's https address, "
            'like https://server.example:8443',
      }),
    );
  }
  final certificate = body['receiver_certificate'];
  String? pin;
  if (certificate != null) {
    pin = certificate is String
        ? AuditForwarder.normalFingerprint(certificate)
        : null;
    if (pin == null || pin.length != 64) {
      return (
        receiver: null,
        certificate: null,
        refusal: _json(400, {
          'error': 'receiver_certificate must be the SHA-256 fingerprint '
              'the receiving server shows (64 hex digits, colons allowed)',
        }),
      );
    }
    pin = [
      for (var i = 0; i < 64; i += 2) pin.substring(i, i + 2),
    ].join(':');
  }
  return (receiver: uri.toString(), certificate: pin, refusal: null);
}

/// `POST /admin/audit-forwarding/change/approve`: another administrator
/// approves the change that waits. The body names it as the approver saw
/// it (`{"receiver": …, "receiver_certificate": …}`, as the PUT's): 409
/// when none waits or another does now. 403 for an administrator who is
/// not another in their own right: the one who asked, an account that
/// one vouched for, or one vouched for since the ask
/// (`FhirAntDb.approveReceiverChange`).
///
/// What waits of the access log is sent to the receiving server as it
/// was before the change is made, the ask included (it was logged when
/// it was made), so who moved this server is on record where this
/// server cannot take it back; a receiving server that cannot be reached
/// does not hold the change up.
Future<Response> approveReceiverChangeHandler(
  Request request,
  FhirAntDb db,
  AuditForwarder forwarder,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final Object? body;
  try {
    body = jsonDecode(await request.readAsString());
  } on FormatException catch (e) {
    return _json(400, {'error': 'Body is not JSON: ${e.message}'});
  }
  if (body is! Map<String, dynamic> || !body.containsKey('receiver')) {
    return _json(
      400,
      {'error': 'The body must be {"receiver": <URL or null>}'},
    );
  }
  final by = await _administrator(request, db);
  if (by == null) return _noAccount;
  final seen = _receiverOf(body);
  if (seen.refusal != null) return seen.refusal!;
  await forwarder.run();
  switch (await db.approveReceiverChange(
    seen.receiver,
    certificate: seen.certificate,
    by: by.accountKey,
  )) {
    case ReceiverApproval.approved:
      return _json(200, await auditForwardingStatus(db));
    case ReceiverApproval.otherChange:
      return _json(409, {
        'error': 'No such change waits; read what waits and approve that',
        'status': await auditForwardingStatus(db),
      });
    case ReceiverApproval.notAnother:
      return _json(403, {
        'error': 'Another administrator approves this: not the one who '
            'asked, nor an account that one made, made an administrator, '
            'reset or restored, nor one made or reset since the ask',
      });
  }
}

/// `DELETE /admin/audit-forwarding/change`: any administrator drops the
/// change that waits; 404 when none does.
Future<Response> cancelReceiverChangeHandler(
  Request request,
  FhirAntDb db,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  if (!await db.cancelReceiverChange()) {
    return _json(404, {'error': 'No change waits'});
  }
  return _json(200, await auditForwardingStatus(db));
}

/// `POST /admin/audit-forwarding/send`: sends what waits now, and answers
/// with what happened and the status after it.
Future<Response> sendAuditForwardingHandler(
  Request request,
  FhirAntDb db,
  AuditForwarder forwarder,
) async {
  final refused = requireAdmin(request);
  if (refused != null) return refused;
  final result = await forwarder.run();
  if (result.notConfigured) {
    return _json(
      409,
      {'error': 'No receiving server is set to send the access log to'},
    );
  }
  return _json(200, {
    'sent': result.sent,
    'passed_over': result.passedOver,
    if (result.error != null) 'error': result.error,
    'status': await auditForwardingStatus(db),
  });
}
