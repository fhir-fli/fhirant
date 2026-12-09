import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show requireAdmin;
import 'package:fhirant_server/src/sync/audit_forwarder.dart';
import 'package:shelf/shelf.dart';

/// The Administration screen's view of where this device's access log goes
/// (sync/audit_forwarder.dart): what the site's administrator registers
/// (`client_id`, `jwks`, `system_scopes`), the site, how far sending has
/// got, and how many records wait.
Future<Map<String, dynamic>> auditForwardingStatus(FhirAntDb db) async {
  final identity = await DeviceIdentity.load(db);
  final state = await db.auditForwarding();
  return {
    'client_id': identity.clientId,
    'jwks': identity.publicJwks,
    'system_scopes': [auditForwardScope],
    // The server on the ground passes its phones' logs on
    // (audit_forwarder.dart); the cloud server's administrator registers
    // it as an app that may (`audit_forwarder`, audit_feed.dart).
    if (await db.hasRegisteredDevices()) 'audit_forwarder': true,
    'site': state?.site,
    if (state != null) ...{
      if (state.siteCertificate != null)
        'site_certificate': state.siteCertificate,
      'waiting': await db.countAuditEventsAfter(state.sentThrough),
      if (state.lastAttempt != null)
        'last_attempt': state.lastAttempt!.toIso8601String(),
      if (state.lastSuccess != null)
        'last_success': state.lastSuccess!.toIso8601String(),
      if (state.lastError != null) 'last_error': state.lastError,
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

/// `PUT /admin/audit-forwarding`: `{"site": "https://…",
/// "site_certificate": "ab:cd:…"}` sends the log there from
/// now on; `{"site": null}` stops sending. The fingerprint is for a site
/// whose certificate no authority signed (a phone's), as the site shows
/// it. A new site starts from the oldest record this device holds.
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
  if (body is! Map<String, dynamic> || !body.containsKey('site')) {
    return _json(400, {'error': 'The body must be {"site": <URL or null>}'});
  }
  final site = body['site'];
  if (site == null) {
    await db.setAuditForwardingSite(null);
    return _json(200, await auditForwardingStatus(db));
  }
  final uri = site is String ? Uri.tryParse(site.trim()) : null;
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return _json(400, {
      'error': 'site must be the site server https address, '
          'like https://site.example:8443',
    });
  }
  final certificate = body['site_certificate'];
  String? pin;
  if (certificate != null) {
    pin = certificate is String
        ? AuditForwarder.normalFingerprint(certificate)
        : null;
    if (pin == null || pin.length != 64) {
      return _json(400, {
        'error': 'site_certificate must be the SHA-256 fingerprint the '
            'site shows (64 hex digits, colons allowed)',
      });
    }
    pin = [
      for (var i = 0; i < 64; i += 2) pin.substring(i, i + 2),
    ].join(':');
  }
  await db.setAuditForwardingSite(uri.toString(), certificate: pin);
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
    return _json(409, {'error': 'No site is set to send the access log to'});
  }
  return _json(200, {
    'sent': result.sent,
    'passed_over': result.passedOver,
    if (result.error != null) 'error': result.error,
    'status': await auditForwardingStatus(db),
  });
}
