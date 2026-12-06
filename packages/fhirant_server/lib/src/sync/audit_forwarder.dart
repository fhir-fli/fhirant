/// Sends this device's access log to a site server.
///
/// IHE ITI TF-2, Record Audit Event [ITI-20], 3.20.4.1.1
/// (profiles.ihe.net/ITI/TF/Volume2/ITI-20.html, Rev 20.2, read
/// 2026-12-06): when a node "is unable to send the message to the Audit
/// Record Repository (e.g., it has lost network connectivity …) then the
/// actor shall store the audit record locally and send it when it is
/// able"; a forwarder "may delete its local copy of the Audit Record after
/// this record has been transmitted". A phone is offline most of the time,
/// so every record is stored here first (the audit middleware) and sent
/// from here, in the order written, whenever the site answers; the hourly
/// retention sweep keeps every record not yet sent (fhirant_server.dart).
///
/// The site is a fhirant server with the audit feed of fhirant #145
/// (audit_feed.dart): a batch of AuditEvent creates, from an app signed in
/// as itself whose client_id is the `source.observer` each entry names.
/// The device signs in with SMART Backend Services
/// (auth/client_credentials.dart on the site), scope `system/AuditEvent.c`.
///
/// Records are sent unchanged (ITI-20 3.20.4.1.2: a forwarder sends
/// messages "unchanged"). A record this device holds that another device
/// wrote (one restored from a backup) is not this device's to send: the
/// site would refuse it, and it is passed over. Sending stops at the first
/// entry the site does not accept, and the place is kept there, so nothing
/// is passed over unsent; the reason is shown on the Administration screen.
/// A reply lost after the site stored a batch means that batch is sent
/// again: the site may hold a record twice, never none.
library;

import 'dart:async';
import 'dart:convert';

import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/client_credentials.dart'
    show jwtBearerAssertionType;
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:http/http.dart' as http;

/// The one scope the device asks for: to add AuditEvents.
const auditForwardScope = 'system/AuditEvent.c';

/// What one run did.
class AuditForwardResult {
  AuditForwardResult({this.sent = 0, this.passedOver = 0, this.error});

  /// Records the site accepted.
  int sent;

  /// Records another device wrote, not sent.
  int passedOver;

  /// Why the run stopped early, or null.
  String? error;

  /// Whether no site is set.
  bool notConfigured = false;
}

/// Sends the access log; one run at a time per instance.
class AuditForwarder {
  AuditForwarder(
    this.db, {
    http.Client Function()? client,
    this.batchSize = 25,
  }) : _client = client ?? http.Client.new;

  /// The store whose AuditEvents are sent.
  final FhirAntDb db;

  /// Records per batch Bundle. A choice, not a specification number. The
  /// site validates every record it is sent, about 8.5 s apiece on the
  /// development desktop (tool/audit_feed_speed_2026-12-06/result.txt), so
  /// 25 is a request of about three and a half minutes, and the place is
  /// saved after each.
  final int batchSize;

  final http.Client Function() _client;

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
    final site = state.site;
    var mark = state.sentThrough;
    var markId = state.sentThroughId;

    Future<void> record({String? error}) => db.recordAuditForwarding(
          site,
          sentThrough: mark,
          sentThroughId: markId,
          error: error,
        );

    if (await db.countResourcesWrittenAfter('AuditEvent', mark, markId) == 0) {
      await record();
      return result;
    }

    final client = _client();
    try {
      final identity = await DeviceIdentity.load(db);
      final base = site.endsWith('/') ? site : '$site/';
      String? token;
      Future<String> signIn() async =>
          token = await _signIn(client, Uri.parse(base), identity);

      while (true) {
        final page = await db.resourcesWrittenAfter(
          'AuditEvent',
          mark,
          markId,
          limit: batchSize,
        );
        if (page.isEmpty) break;
        // This device's own records, each with its place.
        final own = <StoredResource>[];
        for (final r in page) {
          if (_observer(r.json) == identity.clientId) {
            own.add(r);
          } else {
            result.passedOver++;
          }
        }
        var accepted = 0;
        if (own.isNotEmpty) {
          final bearer = token ?? await signIn();
          var reply = await _post(client, Uri.parse(base), bearer, own);
          if (reply.statusCode == 401) {
            // The five-minute token ran out mid-run: sign in again once.
            reply = await _post(client, Uri.parse(base), await signIn(), own);
          }
          if (reply.statusCode != 200) {
            throw _Stop(
              'the site answered ${reply.statusCode} to the batch: '
              '${_short(reply.body)}',
            );
          }
          final statuses = _entryStatuses(reply.body);
          for (var i = 0; i < own.length; i++) {
            final status = i < statuses.length ? statuses[i] : null;
            if (status == null || !status.startsWith('201')) {
              // Records before it in the page, own or passed over, are done.
              _advanceTo(page, own[i], (m, id) {
                mark = m;
                markId = id;
              });
              result.sent += accepted;
              throw _Stop(
                'the site did not accept record AuditEvent/${own[i].id}: '
                '${status ?? 'no answer for it'}',
              );
            }
            accepted++;
          }
        }
        result.sent += accepted;
        mark = page.last.lastUpdated;
        markId = page.last.id;
        await record();
        await db.renewAuditForwarding(_hold);
        if (page.length < batchSize) break;
      }
      await record();
    } on _Stop catch (e) {
      result.error = e.message;
      await record(error: e.message);
    } catch (e) {
      result.error = 'could not reach the site: $e';
      await record(error: result.error);
    } finally {
      client.close();
    }
    if (result.sent > 0 || result.error != null) {
      FhirantLogging().logInfo(
        'Access log to $site: ${result.sent} sent'
        '${result.error == null ? '' : '; stopped: ${result.error}'}',
      );
    }
    return result;
  }

  /// The place just before [stopAt] in [page]: the last record written
  /// before it, or the place the page started from when there is none.
  static void _advanceTo(
    List<StoredResource> page,
    StoredResource stopAt,
    void Function(int mark, String id) set,
  ) {
    final i = page.indexOf(stopAt);
    if (i > 0) set(page[i - 1].lastUpdated, page[i - 1].id);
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

  /// Signs in to the site as this device; the access token.
  static Future<String> _signIn(
    http.Client client,
    Uri base,
    DeviceIdentity identity,
  ) async {
    // SMART App Launch 2.2.0 conformance.html: `token_endpoint` is
    // REQUIRED in `.well-known/smart-configuration`.
    final config = await client.get(
      base.resolve('.well-known/smart-configuration'),
      headers: {'Accept': 'application/json'},
    );
    if (config.statusCode != 200) {
      throw _Stop(
        'the site has no SMART configuration (${config.statusCode})',
      );
    }
    final endpoint = (jsonDecode(config.body)
        as Map<String, dynamic>)['token_endpoint'] as String?;
    if (endpoint == null) {
      throw _Stop('the site names no token endpoint');
    }
    final reply = await client.post(
      Uri.parse(endpoint),
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'grant_type': 'client_credentials',
        'scope': auditForwardScope,
        'client_assertion_type': jwtBearerAssertionType,
        'client_assertion': identity.signAssertion(endpoint),
      },
    );
    if (reply.statusCode != 200) {
      throw _Stop(
        'the site refused this device sign-in (${reply.statusCode}): '
        '${_short(reply.body)}. Is it registered there as '
        '${identity.clientId}?',
      );
    }
    final token =
        (jsonDecode(reply.body) as Map<String, dynamic>)['access_token'];
    if (token is! String) throw _Stop('the site sent no access token');
    return token;
  }

  /// POSTs [records] to the site as one batch of creates.
  static Future<http.Response> _post(
    http.Client client,
    Uri base,
    String token,
    List<StoredResource> records,
  ) {
    final entries = [
      for (final r in records)
        '{"resource":${r.json},"request":{"method":"POST","url":"AuditEvent"}}',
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
