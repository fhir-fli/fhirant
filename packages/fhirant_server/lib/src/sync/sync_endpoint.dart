import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate, HttpException;

import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:fhirant_server/src/utils/fhir_id.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart';

/// One reply from a FHIR server: status, headers (lower-case names), body.
typedef SyncReply = ({int status, Map<String, String> headers, String body});

/// The longest a request may take for its `Date` to count as a reading
/// of the level above's clock ([SyncClient.scan]): the reading is right to
/// within half of it and the header's second.
const clockReadingRoundTrip = Duration(seconds: 10);

/// A FHIR server a sync reads and writes through its REST interface: the
/// peer over HTTP ([RemoteEndpoint]), or this server's own handlers in
/// process ([LocalEndpoint]). Both sides are read and written the same way,
/// so the checks a client's write goes through in the handlers (parsing,
/// the file scan, the required codes, If-Match) apply to what a sync
/// writes on either side.
abstract class SyncEndpoint {
  /// The base URL requests are addressed to.
  Uri get base;

  /// Sends [method] to [pathAndQuery] (relative to [base], no leading
  /// slash). [context] goes on the request's context in process (a
  /// [SyncWrittenHook]); a request over the network carries none.
  Future<SyncReply> send(
    String method,
    String pathAndQuery, {
    Map<String, String>? headers,
    String? body,
    Map<String, Object>? context,
  });
}

/// [base] with a path that ends in `/` and no query, so a relative path
/// resolves under it.
Uri _directory(Uri base) => Uri(
      scheme: base.scheme,
      userInfo: base.userInfo,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: base.path.endsWith('/') ? base.path : '${base.path}/',
    );

/// The peer server, over HTTP, with a bearer [token] when one is given.
///
/// A 429 is waited out and sent again: fhirant answers 429 past 600
/// requests a minute from one address (its default), and a sync of more
/// than a few hundred resources passes that. The wait is the reply's
/// `Retry-After` in seconds, else 5 s; after [maxRetries] in a row the 429
/// is returned.
class RemoteEndpoint implements SyncEndpoint {
  /// Creates an endpoint for the peer at [base].
  RemoteEndpoint(
    Uri base, {
    this.token,
    http.Client? client,
    this.maxRetries = 20,
    this.wait = _sleep,
    this.renewToken,
    this.refuseBefore,
  })  : base = _directory(base),
        _client = client ?? http.Client();

  @override
  final Uri base;

  /// The bearer token sent to the peer, or null.
  String? token;

  /// Gets a fresh token when the peer answers 401. A phone's token lasts
  /// five minutes (SMART Backend Services), and a first sync runs longer;
  /// the request is sent once more with the new token. When it answers
  /// null (the peer will not sign this one in again), the 401 is returned.
  final Future<String?> Function()? renewToken;

  /// Asked before each request: a reason when this endpoint may no longer
  /// be used (the person it signed in signed out of the phone), and the
  /// request is not sent; a 401 with the reason is returned instead.
  final String? Function()? refuseBefore;

  /// How many 429s in a row are waited out.
  final int maxRetries;

  /// Waits; replaced in tests.
  final Future<void> Function(Duration) wait;

  final http.Client _client;

  static Future<void> _sleep(Duration d) => Future<void>.delayed(d);

  @override
  Future<SyncReply> send(
    String method,
    String pathAndQuery, {
    Map<String, String>? headers,
    String? body,
    Map<String, Object>? context,
  }) async {
    final target = base.resolve(pathAndQuery);
    var renewed = false;
    for (var attempt = 0;; attempt++) {
      if (refuseBefore?.call() case final why?) {
        return (status: 401, headers: const <String, String>{}, body: why);
      }
      final request = http.Request(method, target)
        ..headers.addAll({
          'accept': 'application/fhir+json',
          if (token != null) 'authorization': 'Bearer $token',
          ...?headers,
        });
      if (body != null) request.body = body;
      final reply = await http.Response.fromStream(await _client.send(request));
      if (reply.statusCode == 401 && renewToken != null && !renewed) {
        renewed = true;
        final fresh = await renewToken!();
        if (fresh != null) {
          token = fresh;
          continue;
        }
      }
      if (reply.statusCode == 429 && attempt < maxRetries) {
        final seconds = int.tryParse(reply.headers['retry-after'] ?? '');
        await wait(Duration(seconds: seconds ?? 5));
        continue;
      }
      return (
        status: reply.statusCode,
        headers: reply.headers,
        body: reply.body,
      );
    }
  }

  /// Closes the HTTP client.
  void close() => _client.close();
}

/// This server, through its own router in process, as the account that
/// started the sync ([authUser]: the token claims the auth middleware put
/// on the kickoff request). The router's handlers do their own checks;
/// what the middleware adds (rate limit, audit, the storage floor) is not
/// on this path: the kickoff was audited and passed the floor, and the
/// sync checks the floor before each write here.
class LocalEndpoint implements SyncEndpoint {
  /// Creates an endpoint over [router], served at [base].
  LocalEndpoint(
    this.router,
    Uri base,
    this.authUser, {
    this.carried = const {},
  }) : base = _directory(base);

  /// What every request of this endpoint carries in its context beside
  /// the caller: what the server itself said of the request this endpoint
  /// acts for (that authentication is off, upper_side.dart `_asCaller`).
  /// It was dropped, so a note sent up by a sync to a test server was
  /// refused where a PUT of it was stored (review 2026-12-29).
  final Map<String, Object> carried;

  /// The server's router (`FhirAntServer.createRouter()`).
  final Handler router;

  @override
  final Uri base;

  /// The caller's claims, as `Principal.of` reads them.
  final Map<String, dynamic>? authUser;

  @override
  Future<SyncReply> send(
    String method,
    String pathAndQuery, {
    Map<String, String>? headers,
    String? body,
    Map<String, Object>? context,
  }) async {
    final request = Request(
      method,
      base.resolve(pathAndQuery),
      headers: {'accept': 'application/fhir+json', ...?headers},
      body: body,
      context: {
        ...?context,
        if (authUser != null) 'auth_user': authUser!,
        ...carried,
      },
    );
    final response = await router(request);
    return (
      status: response.statusCode,
      headers: response.headers,
      body: await response.readAsString(),
    );
  }
}

/// A sync step got an answer it cannot use.
class SyncFailure implements Exception {
  /// Creates a failure.
  SyncFailure(this.message, {this.status, this.answer});

  /// What went wrong, with the status and the start of the reply.
  final String message;

  /// The HTTP status the server answered; null when it answered nothing
  /// readable (no reply, or one of the wrong shape).
  final int? status;

  /// The server's reply body, whole, when it answered a status other than
  /// 200: its OperationOutcome, what a refusal is kept with. [message] is
  /// this side's account of the failure, for logs (Scarab security
  /// 2026-12-19: a refused change showed "POST history of 1 answered
  /// 403:" before the main server's own answer).
  final String? answer;

  @override
  String toString() => message;
}

/// What a sync reads and writes, over a [SyncEndpoint].
class SyncClient {
  /// Creates a client over [endpoint].
  SyncClient(this.endpoint);

  /// The server.
  final SyncEndpoint endpoint;

  /// The largest page asked for (fhirant's `kMaxPageSize`).
  static const pageSize = 500;

  /// Reads the server's history (`_history`) of everything saved at or
  /// after [since], or of everything when [since] is null, newest first,
  /// and calls [onEntry] for each entry in that order with its `Type/id`
  /// and its version (null when the entry carries no version id or time).
  /// Returns the latest `lastModified` seen, as the server wrote it, for the
  /// next `_since`; the server's clock when it answered (the reply's
  /// `Date`, else this machine's clock: the in-process side has no `Date`
  /// header); and whether the whole history was read.
  ///
  /// A server whose clock reads earlier than [since] (by more than the
  /// `Date` header's one-second grain) had its clock set back: what it
  /// saved since is stamped before the cursor and `_since` would never
  /// return it, so its whole history is read instead (review of PR #110:
  /// a version stamped 09:00 after one stamped 10:00 never reached the
  /// peer). That is decided on the first page, before any entry is given.
  ///
  /// R4B http.html §3.1.0.12 history (hl7.org/fhir/R4B/http.html, read
  /// 2026-11-19): `_since` is "Only include resource versions that were
  /// created at or after the given instant in time", and "The history
  /// interaction can be used to set up a subscription from one system to
  /// another, so that resources are synchronized between them".
  ///
  /// `ahead` is how far the server's clock read ahead of this machine's
  /// (behind when negative): its `Date` against the middle of the first
  /// request here, to within the round trip and the header's second; null
  /// with no `Date`. CommCare measures a phone's clock the same way, from
  /// every answer's `Date` (commcare-core CommCareNetworkServiceGenerator,
  /// `driftInterceptor`, read 2026-12-23).
  Future<({String? latest, DateTime now, bool whole, Duration? ahead})> scan(
    String? since,
    FutureOr<void> Function(String key, SyncVersion? version) onEntry,
  ) async {
    String first(String? from) => '_history?_count=$pageSize'
        '${from == null ? '' : '&_since=${Uri.encodeQueryComponent(from)}'}';
    var whole = since == null;
    var next = first(since);
    final sent = DateTime.now().toUtc();
    var reply = await endpoint.send('GET', next);
    final answered = DateTime.now().toUtc();
    final date = _dateOf(reply);
    // Only from a quick answer: the request may wait out 429s and sign in
    // again (RemoteEndpoint.send), and the Date is the last reply's, so a
    // long call reads the level above ahead by half the wait (review
    // 2026-12-23: up to 30 s).
    final took = answered.difference(sent);
    final ahead = date == null || took > clockReadingRoundTrip
        ? null
        : date.difference(sent.add(took ~/ 2));
    final now = date ?? answered;
    final cursorAt = since == null ? null : DateTime.tryParse(since);
    if (cursorAt != null &&
        now.isBefore(cursorAt.subtract(const Duration(seconds: 1)))) {
      whole = true;
      next = first(null);
      reply = await endpoint.send('GET', next);
    }
    String? latest;
    DateTime? latestAt;
    for (;;) {
      final page = _decode(reply, next);
      for (final entry in _entries(page)) {
        final key = _keyOf(entry);
        if (key == null) continue;
        final modified =
            (entry['response'] as Map?)?['lastModified'] as String?;
        final at = modified == null ? null : DateTime.tryParse(modified);
        if (at != null && (latestAt == null || at.isAfter(latestAt))) {
          latestAt = at;
          latest = modified;
        }
        await onEntry(key, _versionOf(entry));
      }
      final link = _nextLink(page);
      if (link == null) break;
      next = link;
      reply = await endpoint.send('GET', next);
    }
    return (latest: latest, now: now, whole: whole, ahead: ahead);
  }

  /// Sends [entries] (each a `Bundle.entry` with its `request`) as one
  /// Bundle of [type] `batch` or `transaction`. R4B http.html §3.1.0.11
  /// (hl7.org/fhir/R4B/http.html, read 2026-11-20): the entries "may be a
  /// mix of other interactions defined on this page (e.g. read, search,
  /// create, update, delete, etc.)"; "in the case of a batch each entry is
  /// treated as if an individual interaction or operation, in the case of
  /// a transaction all interactions or operations either succeed or fail
  /// together". Returns each entry's status, new version id (from its
  /// `etag`) and its outcome, whole, in order. A Bundle refused whole is a
  /// [SyncFailure].
  ///
  /// [context] goes on the request in process ([SyncEndpoint.send]).
  Future<List<({int status, String? versionId, String detail})>> bundle(
    String type,
    List<Map<String, dynamic>> entries, {
    Map<String, Object>? context,
  }) async {
    final what = '$type of ${entries.length}';
    final reply = await endpoint.send(
      'POST',
      '',
      headers: {'content-type': 'application/fhir+json'},
      body: jsonEncode({
        'resourceType': 'Bundle',
        'type': type,
        'entry': entries,
      }),
      context: context,
    );
    final answer = _decode(reply, what, 'POST');
    final answers = _entries(answer).toList();
    // A history Bundle is applied as a transaction and answered as one
    // (bundle_handler.dart `_historyAsTransaction`).
    final answerType = type == 'history' ? 'transaction' : type;
    if (answer['type'] != '$answerType-response' ||
        answers.length != entries.length) {
      throw SyncFailure('POST $what did not answer a $type-response with '
          'one entry each');
    }
    return [
      for (final a in answers)
        () {
          final response = a['response'] as Map? ?? const {};
          final status = int.tryParse(
                '${response['status'] ?? ''}'.split(' ').first,
              ) ??
              0;
          return (
            status: status,
            versionId: etagVersion(response['etag'] as String?),
            detail: jsonEncode(response['outcome'] ?? response),
          );
        }(),
    ];
  }

  static DateTime? _dateOf(SyncReply reply) {
    final date = reply.headers['date'];
    if (date == null) return null;
    try {
      return HttpDate.parse(date);
    } on FormatException {
      return null;
    } on HttpException {
      return null;
    }
  }

  /// Every version of [key] (`Type/id`), oldest first; empty when the
  /// server never had it.
  Future<List<SyncVersion>> history(String key) async {
    // In the server's order, which is newest first (http.html §3.1.0.12,
    // read 2026-11-19: "sorted with oldest versions last"). The order is
    // the server's, not the versions' times: a clock set back stamps a
    // newer version earlier, and two saves can share a millisecond.
    final byVersion = <String, SyncVersion>{};
    var next = '$key/_history?_count=$pageSize';
    for (;;) {
      final reply = await endpoint.send('GET', next);
      if (reply.status == 404 || reply.status == 410) break;
      final page = _decode(reply, next);
      for (final entry in _entries(page)) {
        final version = _versionOf(entry);
        // A page read after a new save repeats an entry; the first
        // reading keeps its place.
        if (version != null) {
          byVersion.putIfAbsent(version.versionId, () => version);
        }
      }
      final link = _nextLink(page);
      if (link == null) break;
      next = link;
    }
    return byVersion.values.toList().reversed.toList();
  }

  /// Every version of each of [keys], as [history] gives it, read in one
  /// batch Bundle of `GET [key]/_history` entries rather than a request
  /// each (R4B http.html §3.1.0.11, local copy of hl7.org/fhir/R4B/http.html
  /// read 2026-12-09, verbatim: "In the case of a batch each entry is
  /// treated as if an individual interaction or operation"). After a first
  /// sync, every record new on one side was read one request at a time:
  /// 1,000 new patients, 2,001 requests and 50 s
  /// (tool/idle_sync_cost_2026-12-09/result_before_batching.txt).
  ///
  /// A key whose entry the server does not answer with a whole history
  /// (refused, or longer than one page), and every key when the Bundle is
  /// refused or not answered, is left out: the caller reads it on its own
  /// ([history]), where a failure holds back only that key. A peer that
  /// does not take history entries is read as before.
  Future<Map<String, List<SyncVersion>>> histories(List<String> keys) async {
    final out = <String, List<SyncVersion>>{};
    if (keys.isEmpty) return out;
    List<Map<String, dynamic>>? answers;
    final SyncReply reply;
    try {
      reply = await endpoint.send(
        'POST',
        '',
        headers: {'content-type': 'application/fhir+json'},
        body: jsonEncode({
          'resourceType': 'Bundle',
          'type': 'batch',
          'entry': [
            for (final key in keys)
              {
                'request': {
                  'method': 'GET',
                  'url': '$key/_history?_count=$pageSize',
                },
              },
          ],
        }),
      );
    } on Exception {
      return out;
    }
    if (reply.status == 200) {
      try {
        final answer = jsonDecode(reply.body);
        if (answer is Map<String, dynamic> &&
            answer['type'] == 'batch-response') {
          final entries = _entries(answer).toList();
          if (entries.length == keys.length) answers = entries;
        }
      } on FormatException {
        answers = null;
      }
    }
    for (var i = 0; i < keys.length; i++) {
      final key = keys[i];
      final a = answers?[i];
      final status = int.tryParse(
        '${(a?['response'] as Map?)?['status'] ?? ''}'.split(' ').first,
      );
      if (status == 404 || status == 410) {
        out[key] = const [];
        continue;
      }
      final page = a?['resource'];
      if (status == 200 &&
          page is Map<String, dynamic> &&
          page['type'] == 'history' &&
          _nextLink(page) == null) {
        final byVersion = <String, SyncVersion>{};
        for (final entry in _entries(page)) {
          final version = _versionOf(entry);
          if (version != null) {
            byVersion.putIfAbsent(version.versionId, () => version);
          }
        }
        out[key] = byVersion.values.toList().reversed.toList();
      }
    }
    return out;
  }

  /// Writes [json] as [key] (update, or update as create), with
  /// `If-Match` on [ifMatch] when given. Returns the status, the new
  /// version id (from the reply's ETag) and the reply's body.
  Future<({int status, String? versionId, String body})> put(
    String key,
    Map<String, dynamic> json, {
    String? ifMatch,
  }) async {
    final reply = await endpoint.send(
      'PUT',
      key,
      headers: {
        'content-type': 'application/fhir+json',
        if (ifMatch != null) 'if-match': 'W/"$ifMatch"',
      },
      body: jsonEncode(json),
    );
    return (
      status: reply.status,
      versionId: etagVersion(reply.headers['etag']),
      body: reply.body,
    );
  }

  /// [versions] of one resource as the entries of a history Bundle. R4B
  /// http.html (hl7.org/fhir/R4B/http.html, read 2026-11-19), §3.1.0.11.4:
  /// "servers SHOULD accept a history Bundle - this makes it possible to
  /// replicate data from one server to another"; §3.1.0.12: a history is
  /// "sorted with oldest versions last". So [versions], given oldest
  /// first, are listed newest first, and the oldest carries `ifMatch` on
  /// [ifMatch] when given: the server applies them in the order they were
  /// saved, and only over the version the sync found there.
  static List<Map<String, dynamic>> historyEntries(
    String key,
    List<SyncVersion> versions, {
    String? ifMatch,
  }) =>
      [
        for (var i = versions.length - 1; i >= 0; i--)
          {
            if (!versions[i].deleted) 'resource': versions[i].json,
            'request': {
              'method': versions[i].deleted ? 'DELETE' : 'PUT',
              'url': key,
              if (i == 0 && ifMatch != null) 'ifMatch': 'W/"$ifMatch"',
            },
          },
      ];

  /// Sends [versions] to the level above with `$sync-up` (sync_wire.dart),
  /// and returns what it did with each record. A refusal of the whole call
  /// is a [SyncFailure].
  Future<List<UpResult>> syncUp(List<KeyedUp> versions) async {
    final reply = await endpoint.send(
      'POST',
      r'$sync-up',
      headers: {'content-type': 'application/fhir+json'},
      body: jsonEncode(upRequest(versions)),
    );
    return readUpResponse(_parameters(reply, r'$sync-up'));
  }

  /// The level above's current record of each of [keys], and of each key
  /// of [history] with every version after the one it names (null: every
  /// version), at most [syncWireMaxKeys] in all, with `$sync-down`
  /// (sync_wire.dart). A refusal of the whole call, or an answer naming
  /// something that is not a record, is a [SyncFailure].
  Future<List<DownRecord>> syncDown(
    List<String> keys, {
    Map<String, String?> history = const {},
  }) async {
    final reply = await endpoint.send(
      'POST',
      r'$sync-down',
      headers: {'content-type': 'application/fhir+json'},
      body: jsonEncode(downRequest(keys, history: history)),
    );
    try {
      return readDownResponse(
        _parameters(reply, r'$sync-down'),
        withHistory: history.keys.toSet(),
      );
    } on FormatException catch (e) {
      throw SyncFailure(r'$sync-down: ' '${e.message}');
    }
  }

  Map<String, dynamic> _parameters(SyncReply reply, String what) {
    if (reply.status != 200) {
      throw SyncFailure(
        'POST $what answered ${reply.status}: ${_start(reply.body)}',
        status: reply.status,
        answer: reply.body,
      );
    }
    final Object? body;
    try {
      body = jsonDecode(reply.body);
    } on FormatException {
      throw SyncFailure('POST $what did not answer JSON');
    }
    if (body is! Map<String, dynamic> || body['resourceType'] != 'Parameters') {
      throw SyncFailure('POST $what did not answer a Parameters');
    }
    return body;
  }

  /// Deletes [key], with `If-Match` on [ifMatch]; returns the reply.
  Future<SyncReply> delete(String key, {required String ifMatch}) =>
      endpoint.send('DELETE', key, headers: {'if-match': 'W/"$ifMatch"'});

  Map<String, dynamic> _decode(
    SyncReply reply,
    String what, [
    String method = 'GET',
  ]) {
    if (reply.status != 200) {
      throw SyncFailure(
        '$method $what answered ${reply.status}: ${_start(reply.body)}',
        status: reply.status,
        answer: reply.body,
      );
    }
    final body = jsonDecode(reply.body);
    if (body is! Map<String, dynamic> || body['resourceType'] != 'Bundle') {
      throw SyncFailure('$method $what did not answer a Bundle');
    }
    return body;
  }

  static Iterable<Map<String, dynamic>> _entries(Map<String, dynamic> b) =>
      (b['entry'] as List? ?? const []).whereType<Map<String, dynamic>>();

  /// The Bundle's `next` link, relative to the endpoint's base. The server
  /// builds it absolute from the URL it was asked on, which is under the
  /// base.
  String? _nextLink(Map<String, dynamic> bundle) {
    for (final link in (bundle['link'] as List? ?? const [])
        .whereType<Map<String, dynamic>>()) {
      if (link['relation'] != 'next' || link['url'] is! String) continue;
      final url = link['url'] as String;
      final base = endpoint.base.toString();
      if (url.startsWith(base)) return url.substring(base.length);
      // Under another name for the same server (a configured base URL):
      // keep the path after the base's own path.
      final uri = Uri.parse(url);
      final basePath = endpoint.base.path;
      final path = uri.path.startsWith(basePath)
          ? uri.path.substring(basePath.length)
          : uri.path.replaceFirst(RegExp('^/'), '');
      return '$path${uri.hasQuery ? '?${uri.query}' : ''}';
    }
    return null;
  }

  /// `Type/id` of a history entry: from its resource, else from its
  /// request URL or fullUrl (a delete carries no resource). The key becomes
  /// a request path on both servers, so a type that is not an R4 resource
  /// type or an id outside the `id` grammar (fhir_id.dart) stops the sync:
  /// `admin/users/2/role` from a peer would otherwise be a PUT to this
  /// server's account route (review of PR #110, reproduced).
  static String? _keyOf(Map<String, dynamic> entry) {
    final key = _rawKeyOf(entry);
    if (key == null) return null;
    final slash = key.indexOf('/');
    final type = key.substring(0, slash);
    final id = key.substring(slash + 1);
    if (R4ResourceType.fromString(type) == null ||
        !fhirIdGrammar.hasMatch(id)) {
      throw SyncFailure('history entry names "$key", which is not a '
          'resource type and id');
    }
    return key;
  }

  static String? _rawKeyOf(Map<String, dynamic> entry) {
    final resource = entry['resource'];
    if (resource is Map &&
        resource['resourceType'] is String &&
        resource['id'] is String) {
      return '${resource['resourceType']}/${resource['id']}';
    }
    for (final url in [
      (entry['request'] as Map?)?['url'] as String?,
      entry['fullUrl'] as String?,
    ]) {
      if (url == null) continue;
      final parts =
          Uri.parse(url).path.split('/').where((p) => p.isNotEmpty).toList();
      if (parts.length >= 2) {
        return '${parts[parts.length - 2]}/${parts.last}';
      }
    }
    return null;
  }

  static SyncVersion? _versionOf(Map<String, dynamic> entry) {
    final response = entry['response'] as Map?;
    final resource = entry['resource'];
    final json = resource is Map<String, dynamic> ? resource : null;
    final method = (entry['request'] as Map?)?['method'] as String?;
    final meta = json?['meta'] as Map?;
    final versionId = etagVersion(response?['etag'] as String?) ??
        meta?['versionId'] as String?;
    final modified =
        response?['lastModified'] as String? ?? meta?['lastUpdated'] as String?;
    final at = modified == null ? null : DateTime.tryParse(modified);
    if (versionId == null || at == null) return null;
    return SyncVersion(
      versionId,
      at,
      method == 'DELETE' ? null : json,
    );
  }
}

/// The version in an ETag (`W/"3"` → `3`), or null.
String? etagVersion(String? etag) {
  if (etag == null) return null;
  return RegExp('(?:W/)?"([^"]*)"').firstMatch(etag)?.group(1);
}

String _start(String body) =>
    body.length > 300 ? '${body.substring(0, 300)}…' : body;
