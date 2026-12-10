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
/// now on; `{"receiver": null}` stops sending. The fingerprint is for a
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
  final receiver = body['receiver'];
  if (receiver == null) {
    await db.setAuditForwardingReceiver(null);
    return _json(200, await auditForwardingStatus(db));
  }
  final uri = receiver is String ? Uri.tryParse(receiver.trim()) : null;
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return _json(400, {
      'error': "receiver must be the receiving server's https address, "
          'like https://server.example:8443',
    });
  }
  final certificate = body['receiver_certificate'];
  String? pin;
  if (certificate != null) {
    pin = certificate is String
        ? AuditForwarder.normalFingerprint(certificate)
        : null;
    if (pin == null || pin.length != 64) {
      return _json(400, {
        'error': 'receiver_certificate must be the SHA-256 fingerprint '
            'the receiving server shows (64 hex digits, colons allowed)',
      });
    }
    pin = [
      for (var i = 0; i < 64; i += 2) pin.substring(i, i + 2),
    ].join(':');
  }
  await db.setAuditForwardingReceiver(uri.toString(), certificate: pin);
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
