/// Sends this device's access log to a receiving server: the main server
/// for a phone, the cloud server for the main server.
///
/// IHE ITI TF-2, Record Audit Event [ITI-20], 3.20.4.1.1
/// (profiles.ihe.net/ITI/TF/Volume2/ITI-20.html, Rev 20.2, read 2026-12-06):
/// when a node "is unable to send the message to the Audit Record Repository
/// (e.g., it has lost network connectivity …) then the actor shall store the
/// audit record locally and send it when it is able"; a forwarder "may delete
/// its local copy of the Audit Record after this record has been transmitted".
/// A phone is offline most of the time, so every record is stored here first
/// (the audit middleware) and sent from here, in the order written, whenever
/// the receiving server answers; the hourly retention sweep keeps every record
/// not yet sent (fhirant_server.dart).
///
/// The receiving server is a fhirant server with the audit feed of fhirant #145
/// (audit_feed.dart): a batch of AuditEvent creates, from an app signed in as
/// itself whose client_id is the `source.observer` each entry names. The device
/// signs in with SMART Backend Services (auth/client_credentials.dart on the
/// receiving server), scope `system/AuditEvent.c`.
///
/// Records are sent as written: this device's own, which name it as their
/// `source.observer`.
///
/// A record another device wrote is sent too, as it is, when phones are
/// registered here as devices, or ever were (FhirAntDb.relaysDeviceLogs):
/// this is
/// the server on the ground, which holds its phones' access logs, and it
/// passes them on to the cloud server as an Audit Record Forwarder (IHE
/// ITI Supplement "Add RESTful ATNA (Query and Feed)" Rev. 3.6, PDF read
/// 2026-12-08, 3.20.4.2.4: it "shall: apply filtering rules ... forward
/// all AuditEvent Resources that match filters to their configured
/// destinations"). The cloud server takes them only from an app its
/// administrator registered as one (audit_feed.dart). On a phone, a record
/// another device wrote (one restored from a backup) is passed over: the
/// ground server would refuse it.
///
/// Only over TLS. backend-services.html (SMART App Launch 2.2.0, hl7.org,
/// read 2026-12-06): "All exchanges described herein between the client
/// and the FHIR server SHALL be secured using TLS V1.2 or a more recent
/// version". A receiving server on a phone has a certificate no authority
/// signed; the device pins its SHA-256 fingerprint, which that server shows
/// beside its address, as every device joining a phone does (fhirant
/// server_service.dart). The token endpoint must be on the receiving server
/// itself: the signed assertion goes nowhere else. Sending stops at the
/// first entry the receiving server does not accept, and the place is kept
/// there, so nothing is passed over unsent; the reason is shown on the
/// Administration screen. A reply lost after the receiving server stored a
/// batch means that batch is sent again: it may hold a record twice, never
/// none.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/audit_feed.dart' show deviceIdSystem;
import 'package:fhirant_server/src/auth/client_credentials.dart'
    show jwtBearerAssertionType;
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' show IOClient;

/// The one scope the device asks for: to add AuditEvents.
const auditForwardScope = 'system/AuditEvent.c';

/// The scope a phone that keeps the main server's records is registered
/// with, as well as [auditForwardScope]: read, write and search every record. A
/// phone so registered is a device (`"device": true`), which never has the
/// server's own authority (SmartScopeEnforcer.isSystemAuthorized).
const deviceRecordsScope = 'system/*.cruds';

/// Whether [scopes], what a device is granted, permit all that
/// [deviceRecordsScope] does: its registration has "Keeps this server's
/// records" ticked. The server writes a grant of all five permissions as
/// `system/*.*` (SmartScopeEnforcer.grantScopes), so a grant is compared
/// by what it permits, not as text.
bool keepsRecords(List<String> scopes) {
  const records = [deviceRecordsScope];
  final permitted =
      SmartScopeEnforcer.grantScopes(records, scopes, patientContext: false);
  final needed =
      SmartScopeEnforcer.grantScopes(records, records, patientContext: false);
  return permitted.length == needed.length && needed.every(permitted.contains);
}

/// What one run did.
class AuditForwardResult {
  AuditForwardResult({this.sent = 0, this.passedOver = 0, this.error});

  /// Records the receiving server accepted.
  int sent;

  /// Records not sent: on a phone, those another device wrote; anywhere,
  /// one naming no device.
  int passedOver;

  /// Why the run stopped early, or null.
  String? error;

  /// Whether no receiving server is set.
  bool notConfigured = false;
}

/// Sends the access log; one run at a time per instance.
class AuditForwarder {
  AuditForwarder(
    this.db, {
    http.Client Function(String? certificate)? client,
    this.batchSize = 25,
  }) : _client = client ?? pinnedClient;

  /// The store whose AuditEvents are sent.
  final FhirAntDb db;

  /// Records per batch Bundle. A choice, not a specification number. The
  /// receiving server validates every record it is sent, about 8.5 s apiece on
  /// the development desktop (tool/audit_feed_speed_2026-12-06/result.txt), so
  /// 25 is a request of about three and a half minutes, and the place is saved
  /// after each.
  final int batchSize;

  final http.Client Function(String? certificate) _client;

  /// An HTTP client for a server named by [certificate], its SHA-256
  /// fingerprint (colon-separated hex, as the receiving server shows it):
  /// that one certificate is trusted and no other, even one the platform
  /// trusts. A certificate a public authority signed for the same address
  /// says nothing about which server it is, and the fingerprint is the
  /// phone's only proof (auth/device_join.dart). The platform's roots are
  /// left out, so every certificate reaches the check below (before, a
  /// certificate the platform trusted was let through with any fingerprint).
  /// With no [certificate], the platform's trust alone.
  static http.Client pinnedClient(String? certificate) =>
      IOClient(pinnedHttpClient(certificate));

  /// [pinnedClient]'s dart:io client, for what `package:http` does not
  /// carry: the websocket a phone's live updates come over
  /// (live_client.dart).
  static HttpClient pinnedHttpClient(String? certificate) {
    final pin = certificate == null ? null : normalFingerprint(certificate);
    return HttpClient(
      // SecurityContext() holds no roots.
      context: pin == null ? null : SecurityContext(),
    )
      ..connectionTimeout = const Duration(seconds: 20)
      ..badCertificateCallback = (cert, host, port) =>
          pin != null &&
          normalFingerprint(sha256.convert(cert.der).toString()) == pin;
  }

  /// [fingerprint] as bare lower-case hex.
  static String normalFingerprint(String fingerprint) =>
      fingerprint.toLowerCase().replaceAll(RegExp('[^0-9a-f]'), '');

  Future<AuditForwardResult>? _running;

  /// How long a send holds the store's right to send before another may
  /// take it over (a send whose process died); renewed after each batch.
  /// More than a batch takes: [batchSize] records at about 8.5 s each.
  static const _hold = Duration(minutes: 10);

  /// Sends what is waiting; a call while a run is going joins it.
  Future<AuditForwardResult> run() => _running ??= _run().whenComplete(() {
        _running = null;
      });

  Future<AuditForwardResult> _run() async {
    final result = AuditForwardResult();
    final state = await db.auditForwarding();
    if (state == null) return result..notConfigured = true;
    // One send at a time across the processes on the store: the phone's
    // Administration screen and its server each hold a forwarder.
    if (!await db.claimAuditForwarding(_hold)) {
      return result..error = 'a send is already running';
    }
    try {
      // Read again under the hold: a send that ended just before it moved
      // the place on.
      final current = await db.auditForwarding();
      if (current == null) return result..notConfigured = true;
      return await _send(result, current);
    } finally {
      await db.releaseAuditForwarding();
    }
  }

  Future<AuditForwardResult> _send(
    AuditForwardResult result,
    AuditForwarding state,
  ) async {
    final receiver = state.receiver;
    var mark = state.sentThrough;

    Future<void> record({String? error}) =>
        db.recordAuditForwarding(receiver, sentThrough: mark, error: error);

    if (await db.countAuditEventsAfter(mark) == 0) {
      await record();
      return result;
    }
    final base = Uri.parse(receiver.endsWith('/') ? receiver : '$receiver/');
    if (base.scheme != 'https') {
      result.error = 'the receiving server address must be https';
      await record(error: result.error);
      return result;
    }

    final client = _client(state.receiverCertificate);
    try {
      final identity = await DeviceIdentity.load(db);
      final relay = await db.relaysDeviceLogs();
      String? token;
      Future<String> signIn() async =>
          token = await _signIn(client, base, identity);

      while (true) {
        final page = await db.auditEventsAfter(mark, limit: batchSize);
        if (page.isEmpty) break;
        // The records sent, each as it is sent: this device's own, and on
        // the ground server its phones'.
        final own = <(StoredResource, String)>[];
        for (final r in page) {
          final json = _observer(r.json) == identity.clientId ||
                  (relay && _namesADevice(r.json))
              ? r.json
              : null;
          if (json != null) {
            own.add((r, json));
          } else {
            result.passedOver++;
          }
        }
        if (own.isNotEmpty) {
          final bearer = token ?? await signIn();
          final bodies = [for (final o in own) o.$2];
          var reply = await _post(client, base, bearer, bodies);
          if (reply.statusCode == 401) {
            // The five-minute token ran out mid-run: sign in again once.
            reply = await _post(client, base, await signIn(), bodies);
          }
          if (reply.statusCode != 200) {
            throw _Stop(
              'the receiving server answered ${reply.statusCode} to the batch: '
              '${_short(reply.body)}',
            );
          }
          final statuses = _entryStatuses(reply.body);
          final reasons = _entryReasons(reply.body);
          for (var i = 0; i < own.length; i++) {
            final status = i < statuses.length ? statuses[i] : null;
            if (status == null || !status.startsWith('201')) {
              // Everything before it in the page, own or passed over, is
              // done; the place stops just before it.
              mark = own[i].$1.seq - 1;
              final why = i < reasons.length ? reasons[i] : null;
              throw _Stop(
                'the receiving server did not accept record '
                'AuditEvent/${own[i].$1.id}: '
                '${status ?? 'no answer for it'}${why == null ? '' : ' $why'}',
              );
            }
            result.sent++;
          }
        }
        mark = page.last.seq;
        await record();
        await db.renewAuditForwarding(_hold);
        if (page.length < batchSize) break;
      }
      await record();
    } on _Stop catch (e) {
      result.error = e.message;
      await record(error: e.message);
    } catch (e) {
      result.error = 'could not reach the receiving server: $e';
      await record(error: result.error);
    } finally {
      client.close();
    }
    if (result.sent > 0 || result.error != null) {
      FhirantLogging().logInfo(
        'Access log to $receiver: ${result.sent} sent'
        '${result.error == null ? '' : '; stopped: ${result.error}'}',
      );
    }
    return result;
  }

  /// Whether an AuditEvent names a device as its `source.observer`, as
  /// the receiving server's feed requires of it (audit_feed.dart): an
  /// identifier with the device id system and a value.
  static bool _namesADevice(String json) {
    try {
      final r = jsonDecode(json) as Map<String, dynamic>;
      final source = r['source'] as Map<String, dynamic>?;
      final observer = source?['observer'] as Map<String, dynamic>?;
      final id = observer?['identifier'] as Map<String, dynamic>?;
      final value = id?['value'];
      return id?['system'] == deviceIdSystem &&
          value is String &&
          value.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// The client_id an AuditEvent names as its `source.observer`, or null.
  static String? _observer(String json) {
    try {
      final r = jsonDecode(json) as Map<String, dynamic>;
      final source = r['source'] as Map<String, dynamic>?;
      final observer = source?['observer'] as Map<String, dynamic>?;
      final id = observer?['identifier'] as Map<String, dynamic>?;
      return id?['value'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Signs in to the receiving server as this device; the access token.
  static Future<String> _signIn(
    http.Client client,
    Uri base,
    DeviceIdentity identity,
  ) async {
    try {
      return await deviceSignIn(
        client,
        base,
        identity,
        scopes: const [auditForwardScope],
      );
    } on DeviceSignInFailure catch (e) {
      throw _Stop(e.message);
    }
  }

  /// POSTs [records] to the receiving server as one batch of creates.
  static Future<http.Response> _post(
    http.Client client,
    Uri base,
    String token,
    List<String> records,
  ) {
    final entries = [
      for (final json in records)
        '{"resource":$json,"request":{"method":"POST","url":"AuditEvent"}}',
    ].join(',');
    return client.post(
      base,
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/fhir+json',
        'Accept': 'application/fhir+json',
      },
      body: '{"resourceType":"Bundle","type":"batch","entry":[$entries]}',
    );
  }

  /// Each entry's `response.status` of a batch-response, in order.
  static List<String?> _entryStatuses(String body) {
    try {
      final bundle = jsonDecode(body) as Map<String, dynamic>;
      return [
        for (final e in (bundle['entry'] as List? ?? const <Object?>[]))
          _status(e),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// Each entry's `response.outcome` diagnostics of a batch-response, in
  /// order: why the receiving server refused it.
  static List<String?> _entryReasons(String body) {
    try {
      final bundle = jsonDecode(body) as Map<String, dynamic>;
      return [
        for (final e in (bundle['entry'] as List? ?? const <Object?>[]))
          () {
            if (e is! Map<String, dynamic>) return null;
            final outcome = (e['response'] as Map?)?['outcome'] as Map?;
            final issues = outcome?['issue'] as List?;
            final first = issues == null || issues.isEmpty ? null : issues[0];
            final text = first is Map ? first['diagnostics'] : null;
            // Whole up to 600 characters: the fix is said at the end.
            if (text is! String) return null;
            return text.length <= 600 ? text : '${text.substring(0, 600)}…';
          }(),
      ];
    } catch (_) {
      return const [];
    }
  }

  static String? _status(Object? entry) {
    if (entry is! Map<String, dynamic>) return null;
    final response = entry['response'];
    if (response is! Map<String, dynamic>) return null;
    final status = response['status'];
    return status is String ? status : null;
  }

  static String _short(String s) =>
      s.length <= 300 ? s : '${s.substring(0, 300)}…';
}

class _Stop implements Exception {
  _Stop(this.message);
  final String message;
}

/// The token endpoint the server at [base] names in its SMART
/// configuration, checked to be on that server itself: a signed assertion
/// goes there and nowhere else. Throws [DeviceSignInFailure].
Future<String> tokenEndpointOf(http.Client client, Uri base) async {
  // SMART App Launch 2.2.0 conformance.html: `token_endpoint` is
  // REQUIRED in `.well-known/smart-configuration`.
  final config = await client.get(
    base.resolve('.well-known/smart-configuration'),
    headers: {'Accept': 'application/json'},
  );
  if (config.statusCode != 200) {
    throw DeviceSignInFailure(
      'the server has no SMART configuration (${config.statusCode})',
    );
  }
  final endpoint = (jsonDecode(config.body)
      as Map<String, dynamic>)['token_endpoint'] as String?;
  if (endpoint == null) {
    throw DeviceSignInFailure('the server names no token endpoint');
  }
  // The signed assertion goes to that server and nowhere else.
  final tokenUrl = Uri.parse(endpoint);
  if (tokenUrl.scheme != base.scheme ||
      tokenUrl.host != base.host ||
      tokenUrl.port != base.port) {
    throw DeviceSignInFailure(
      'the server names a token endpoint elsewhere ($endpoint); '
      "set the server's own address",
    );
  }
  return endpoint;
}

/// Signs this device in at the server at [base] as itself (SMART Backend
/// Services, client_credentials with a signed assertion) for [scopes], and
/// returns the access token. The token endpoint must be on that server itself:
/// the signed assertion goes nowhere else. Throws [DeviceSignInFailure].
Future<String> deviceSignIn(
  http.Client client,
  Uri base,
  DeviceIdentity identity, {
  required List<String> scopes,
}) async =>
    (await deviceGrant(client, base, identity, scopes: scopes)).token;

/// [deviceSignIn], with the scopes the server granted: what was asked,
/// narrowed to what the device is registered for there
/// (auth/client_credentials.dart). RFC 6749 §5.1 (rfc-editor.org/rfc/rfc6749,
/// read 2026-12-09): `scope` is "OPTIONAL, if identical to the scope
/// requested by the client; otherwise, REQUIRED", so a reply without it
/// granted all of [scopes].
Future<({String token, List<String> scopes})> deviceGrant(
  http.Client client,
  Uri base,
  DeviceIdentity identity, {
  required List<String> scopes,
}) async {
  final endpoint = await tokenEndpointOf(client, base);
  final reply = await client.post(
    Uri.parse(endpoint),
    headers: {'Content-Type': 'application/x-www-form-urlencoded'},
    body: {
      'grant_type': 'client_credentials',
      'scope': scopes.join(' '),
      'client_assertion_type': jwtBearerAssertionType,
      'client_assertion': identity.signAssertion(endpoint),
    },
  );
  if (reply.statusCode != 200) {
    throw DeviceSignInFailure(
      'the server refused this device sign-in (${reply.statusCode}): '
      '${AuditForwarder._short(reply.body)}. Is it registered there as '
      '${identity.clientId}?',
      status: reply.statusCode,
    );
  }
  final body = jsonDecode(reply.body) as Map<String, dynamic>;
  final token = body['access_token'];
  if (token is! String) {
    throw DeviceSignInFailure('the server sent no access token');
  }
  final granted = body['scope'];
  return (
    token: token,
    scopes: granted is String
        ? granted.split(' ').where((s) => s.isNotEmpty).toList()
        : scopes,
  );
}

/// Why a device could not sign in at its server.
class DeviceSignInFailure implements Exception {
  /// Creates a failure.
  DeviceSignInFailure(this.message, {this.status});

  /// What went wrong, for the person setting the phone up.
  final String message;

  /// The server's HTTP status, when it answered no.
  final int? status;

  @override
  String toString() => message;
}
