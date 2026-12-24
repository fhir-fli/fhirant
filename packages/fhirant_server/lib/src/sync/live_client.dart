/// A phone's live updates from its main server (SYNC-PLAN F2; Grey
/// 2026-12-19: an open socket, never a timer or polling).
///
/// The main server's side is live/live_updates.dart: HL7's Subscriptions
/// R5 Backport STU 1.1.0 for R4B, websocket channel, full-resource
/// payloads, every event numbered. This is the phone's side
/// ([MainServerSync.live]): it makes the person's Subscription once, asks
/// `$get-ws-binding-token`, connects to the `websocket-url` it is given,
/// binds, and takes each record that arrives into the phone's store as a
/// sync would.
///
/// The order closes the gap between a sync and the bind (review of
/// 2026-12-21, R1): bind first, hold what arrives, sync, then take what
/// was held. Whatever changed before the bind the sync brings; whatever
/// changed after it is held and taken. A record that arrives already
/// taken, or older than the one taken, is left alone
/// ([Synchronizer.takeLive]).
///
/// It never reconnects by itself. A number skipped, heartbeats missed, the
/// socket closed, a refusal or a failed sync each end the stream with
/// [LiveSyncNeeded]: the phone's app decides when to sync and listen again
/// (Scarab's foreground service; agreed with Scarab security 2026-12-21).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/live/live_updates.dart'
    show LiveClose, LiveUpdates;
import 'package:fhirant_server/src/sync/audit_forwarder.dart'
    show DeviceSignInFailure;
import 'package:fhirant_server/src/sync/main_server_sync.dart'
    show PersonSignInFailure;
import 'package:fhirant_server/src/sync/sync_job.dart';
import 'package:fhirant_server/src/sync/sync_wire.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart' show visibleForTesting;

/// What a phone's live updates did ([MainServerSync.live]).
sealed class LiveEvent {
  const LiveEvent();
}

/// The socket is bound: the main server answered the bind with a
/// handshake. The sync the order needs runs next ([LiveSynced]).
final class LiveConnected extends LiveEvent {
  const LiveConnected();
}

/// The sync after the bind ran through ([report]); what arrived while it
/// ran is taken next.
final class LiveSynced extends LiveEvent {
  const LiveSynced(this.report);

  /// What the sync did.
  final SyncReport report;
}

/// One update was taken: [keys] are the records written or deleted here
/// (empty when the record was already as the main server has it, older
/// than the one here, or held here as changed since it last went up);
/// [report] says which.
final class LiveApplied extends LiveEvent {
  const LiveApplied(this.keys, this.report);

  /// The records written or deleted here, `Type/id`.
  final List<String> keys;

  /// What taking it did: [SyncReport.retryLater] names a record kept here
  /// because it changed here since it last went up (it goes up at the next
  /// sync), [SyncReport.failures] one that could not be written.
  final SyncReport report;
}

/// The stream ended and the phone should sync, then listen again:
/// [reason] says why, [detail] in words.
final class LiveSyncNeeded extends LiveEvent {
  const LiveSyncNeeded(this.reason, this.detail);

  /// Why.
  final LiveSyncReason reason;

  /// Why, in words, for a log.
  final String detail;

  @override
  String toString() => 'LiveSyncNeeded(${reason.name}): $detail';
}

/// The stream ended because the phone asked it to: the person signed out
/// ([MainServerSync.forget]) or live updates were started for them again.
final class LiveClosed extends LiveEvent {
  const LiveClosed();
}

/// Why live updates ended with a sync needed ([LiveSyncNeeded]).
enum LiveSyncReason {
  /// A number was skipped: an event was missed (errors.html: the client
  /// spots a gap by `eventsSinceSubscriptionStart`).
  gap,

  /// Nothing came for [MainServerSync.liveQuiet]: the main server beats
  /// every 60 seconds, so the line is gone.
  heartbeatsMissed,

  /// The main server closed the socket, or it broke.
  serverClosed,

  /// The main server answered no (a 4xx): the person's sign-in, the
  /// Subscription or the binding token; or named a websocket elsewhere.
  /// Trying again at once gets the same answer: a phone waits for the
  /// next sync that gets through.
  refused,

  /// The main server could not be reached, answered with a server error
  /// (5xx) or too many requests (429), or did not answer a request, the
  /// websocket's opening or the bind in time: a network or a busy
  /// server, worth trying again after a wait (Scarab security,
  /// 2026-12-22: a refusal and a broken line call for different retries).
  unreachable,

  /// The main server closed the socket because the person's access ended:
  /// signed out, deactivated, password changed, refused on this phone
  /// ([LiveClose.accessEnded]).
  accessEnded,

  /// The sync after the bind failed, or another sync on this store held
  /// it when an update had to be taken.
  syncFailed,
}

/// One person's live updates from one main server, as
/// [MainServerSync.live] wires them: [token] signs the person in (throws
/// to refuse), [sync] runs a sync for them, [take] takes records under the
/// store's sync lease (null when another sync holds it), [subscriptionHere]
/// and [keepSubscription] read and keep the Subscription this phone made.
class LiveRun {
  /// A run, not started until its [stream] is listened to.
  LiveRun({
    required this.base,
    required this.client,
    required this.socketClient,
    required this.token,
    required this.sync,
    required this.take,
    required this.subscriptionHere,
    required this.keepSubscription,
    required this.reason,
    required this.quiet,
    required this.handshakeWithin,
    required this.renewBefore,
    this.onFinished,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _out = StreamController<LiveEvent>(
      onListen: () => unawaited(_start()),
      onCancel: _cancel,
    );
  }

  /// The main server's base URL, ending in `/`.
  final Uri base;

  /// The pinned HTTP client to the main server.
  final http.Client client;

  /// The pinned dart:io client the websocket opens through.
  final HttpClient socketClient;

  /// The person's access token at the main server; throws when refused.
  /// [fresh] signs them in again rather than using a sign-in kept: one the
  /// main server answered 401 to.
  final Future<String> Function({bool fresh}) token;

  /// Runs the person's sync; null when one is running and does not end.
  final Future<SyncJob?> Function(bool Function() shouldStop) sync;

  /// Takes [records] here, or null when another sync holds the store.
  final Future<SyncReport?> Function(List<DownRecord> records) take;

  /// The Subscription this phone made at [base] for the person, or null.
  final Future<String?> Function() subscriptionHere;

  /// Keeps [id] as that Subscription; null forgets it.
  final Future<void> Function(String? id) keepSubscription;

  /// The Subscription's reason, for whoever reads it at the main server.
  final String reason;

  /// How long with nothing from the main server before the line counts as
  /// gone ([LiveSyncReason.heartbeatsMissed]).
  final Duration quiet;

  /// How long the main server has to answer a bind. A refused bind is not
  /// answered (live_updates.dart, as an unknown message is not), so this
  /// is how a refusal shows.
  final Duration handshakeWithin;

  /// How long before the binding ends the phone binds again on the same
  /// socket (channels.html: the client asks for a new token before the
  /// current one expires).
  final Duration renewBefore;

  /// Called once when the run has ended, either way, and nothing of it is
  /// under way: its clients may be closed.
  final void Function()? onFinished;

  final DateTime Function() _clock;

  late final StreamController<LiveEvent> _out;

  Future<void>? _finishing;

  /// Waits until nothing of the run is under way, then calls [onFinished]
  /// once; every caller, the first or a later one, waits for the same.
  Future<void> _finish() => _finishing ??= () async {
        await _settled();
        onFinished?.call();
      }();

  /// The events, as they happen. Cancelling closes the socket and stops
  /// the sync running for it; the cancel completes when no write of this
  /// run is under way and the store's lease is released.
  Stream<LiveEvent> get stream => _out.stream;

  WebSocket? _socket;
  String? _subscriptionId;

  /// The Subscription bound, once one is.
  String? get subscriptionId => _subscriptionId;
  int _expected = 0;
  bool _ended = false;
  bool _syncing = true;
  final List<String> _held = [];
  Future<void> _chain = Future<void>.value();
  Completer<int>? _handshake;
  Timer? _quietTimer;
  Timer? _renewTimer;
  SyncJob? _job;
  Future<void>? _starting;

  /// Ends the run as the phone asked ([LiveClosed]).
  Future<void> close() async {
    if (_ended) return;
    _end(const LiveClosed());
    await _settled();
  }

  Future<void> _start() async {
    final started = _run();
    _starting = started;
    await started;
  }

  Future<void> _run() async {
    try {
      final ({
        String bearer,
        String token,
        DateTime expires,
        String url
      })? binding;
      try {
        binding = await _binding();
      } on Object catch (e) {
        return _needed(reasonFor(e), '$e');
      }
      if (binding == null || _ended) return;
      final url = _checkedUrl(binding.url);
      if (url == null) {
        return _needed(
          LiveSyncReason.refused,
          'the main server named a websocket at ${binding.url}, not at '
          '${base.host}:${base.port}',
        );
      }
      final WebSocket socket;
      try {
        // A main server that takes the connection and never answers the
        // upgrade would hold this for good: the client's connection
        // timeout covers only reaching it (Scarab security's review,
        // 2026-12-22). Socket.IO gives each attempt 20 s.
        socket = await WebSocket.connect(
          '$url',
          headers: {'Authorization': 'Bearer ${binding.bearer}'},
          customClient: socketClient,
        ).timeout(handshakeWithin);
      } on Object catch (e) {
        return _needed(LiveSyncReason.unreachable, 'could not connect: $e');
      }
      if (_ended) {
        await socket.close(1000);
        return;
      }
      _socket = socket;
      socket.listen(
        _arrived,
        onDone: () => _closedByServer(socket),
        onError: (Object e) => _closedByServer(socket, e),
        cancelOnError: true,
      );
      final handshake = _handshake = Completer<int>();
      socket.add('bind-with-token: ${binding.token}');
      final int events;
      try {
        events = await handshake.future.timeout(handshakeWithin);
      } on TimeoutException {
        return _needed(
          LiveSyncReason.unreachable,
          'the main server did not answer the bind',
        );
      }
      if (_ended) return;
      _expected = events;
      _out.add(const LiveConnected());
      _listenQuietly();
      _renewAt(binding.expires);

      // What changed before the bind, the sync brings; what arrives from
      // now on is held until it is done.
      SyncJob? job;
      try {
        job = _job = await sync(() => _ended);
      } on Object catch (e) {
        return _needed(LiveSyncReason.syncFailed, '$e');
      }
      if (job == null) {
        return _needed(
          LiveSyncReason.syncFailed,
          'another sync was running on this phone',
        );
      }
      await job.done;
      _job = null;
      if (_ended) return;
      if (job.error != null) {
        return _needed(LiveSyncReason.syncFailed, job.error!);
      }
      _out.add(LiveSynced(job.report));
      _syncing = false;
      final held = List<String>.of(_held);
      _held.clear();
      held.forEach(_queue);
    } on Object catch (e, st) {
      FhirantLogging().logError('Live updates failed', e, st);
      _needed(LiveSyncReason.serverClosed, '$e');
    }
  }

  /// The Subscription's binding token, its expiry and the websocket url,
  /// and the person's access token that asked for it, or null with the
  /// run ended. Makes the Subscription first when this phone has none for
  /// the person, and again once when the one kept is refused (deleted at
  /// the main server, or that server restored from before it was made).
  /// A kept sign-in the main server no longer takes (401) is signed in
  /// again once. Throws when the person cannot sign in.
  Future<({String bearer, String token, DateTime expires, String url})?>
      _binding() async {
    var bearer = await token();
    var fresh = false;
    var id = _subscriptionId ?? await subscriptionHere();
    var kept = id != null;
    Map<String, String> headers(String bearer) => {
          'Authorization': 'Bearer $bearer',
          'Accept': 'application/fhir+json',
        };
    for (var attempt = 0; attempt < 4 && !_ended; attempt++) {
      if (id == null) {
        final made = await client.post(
          base.resolve('Subscription'),
          headers: {
            ...headers(bearer),
            'Content-Type': 'application/fhir+json',
            'Prefer': 'return=representation',
          },
          body: jsonEncode(subscriptionFor(reason)),
        );
        if (made.statusCode == 401 && !fresh) {
          fresh = true;
          bearer = await token(fresh: true);
          continue;
        }
        if (made.statusCode != 201) {
          _needed(
            byStatus(made.statusCode),
            'the main server did not make the Subscription '
            '(${made.statusCode})',
          );
          return null;
        }
        id = createdIdOf(made);
        if (id == null) {
          _needed(
            LiveSyncReason.refused,
            'the main server named no Subscription',
          );
          return null;
        }
        await keepSubscription(id);
        kept = false;
      }
      final reply = await client.post(
        base.resolve('Subscription/$id/\$get-ws-binding-token'),
        headers: headers(bearer),
      );
      if (reply.statusCode == 200) {
        final parsed = bindingFrom(reply.body);
        if (parsed == null) {
          _needed(
            LiveSyncReason.refused,
            'the main server sent no binding token',
          );
          return null;
        }
        _subscriptionId = id;
        return (
          bearer: bearer,
          token: parsed.token,
          expires: parsed.expires,
          url: parsed.url,
        );
      }
      if (reply.statusCode == 401 && !fresh) {
        fresh = true;
        bearer = await token(fresh: true);
        continue;
      }
      if (kept &&
          (reply.statusCode == 403 ||
              reply.statusCode == 404 ||
              reply.statusCode == 410)) {
        // The one kept is gone, or not this person's on this phone there.
        await keepSubscription(null);
        id = null;
        kept = false;
        continue;
      }
      _needed(
        byStatus(reply.statusCode),
        'the main server gave no binding token (${reply.statusCode})',
      );
      return null;
    }
    _needed(LiveSyncReason.refused, 'the main server gave no binding token');
    return null;
  }

  /// The id of the Subscription [made] reports made.
  static String? createdIdOf(http.Response made) {
    try {
      final json = jsonDecode(made.body);
      final id = json is Map ? json['id'] : null;
      if (id is String && id.isNotEmpty) return id;
    } on FormatException {
      // Read from the Location header instead.
    }
    final location = made.headers['location'];
    final match = location == null
        ? null
        : RegExp('Subscription/([^/]+)').firstMatch(location);
    return match?.group(1);
  }

  /// The Subscription a phone makes for a person's live updates: the
  /// main server's records topic, websocket, full records, a heartbeat
  /// each [LiveUpdates.heartbeatSeconds]. A device signed in as itself
  /// makes one on [topic] with [content] `empty` (nudge_client.dart).
  static Map<String, dynamic> subscriptionFor(
    String reason, {
    String topic = LiveUpdates.topicUrl,
    String content = 'full-resource',
  }) =>
      {
        'resourceType': 'Subscription',
        'status': 'requested',
        'reason': reason,
        'criteria': topic,
        'channel': {
          'extension': [
            {
              'url': LiveUpdates.heartbeatPeriodUrl,
              'valueUnsignedInt': LiveUpdates.heartbeatSeconds,
            },
          ],
          'type': 'websocket',
          'payload': 'application/fhir+json',
          '_payload': {
            'extension': [
              {
                'url': LiveUpdates.payloadContentUrl,
                'valueCode': content,
              },
            ],
          },
        },
      };

  /// The token, expiry and websocket url a `$get-ws-binding-token`
  /// answer, [body], carries, or null when it carries no such three.
  static ({String token, DateTime expires, String url})? bindingFrom(
    String body,
  ) {
    try {
      final json = jsonDecode(body);
      if (json is! Map || json['resourceType'] != 'Parameters') return null;
      String? token;
      DateTime? expires;
      String? url;
      for (final p in (json['parameter'] as List? ?? const [])) {
        if (p is! Map) continue;
        switch (p['name']) {
          case 'token':
            token = p['valueString'] as String?;
          case 'expiration':
            expires = DateTime.tryParse('${p['valueDateTime']}');
          case 'websocket-url':
            url = (p['valueUrl'] ?? p['valueString']) as String?;
        }
      }
      if (token == null || expires == null || url == null) return null;
      return (token: token, expires: expires, url: url);
    } on Object {
      return null;
    }
  }

  /// The reason an answer with [status] ends the run: a server error is
  /// worth trying again after a wait, anything else is a no.
  static LiveSyncReason byStatus(int status) => _tryAgainLater(status)
      ? LiveSyncReason.unreachable
      : LiveSyncReason.refused;

  /// A server error, or too many requests (RFC 6585 section 4: "too many
  /// requests in a given amount of time"), which a wait cures.
  static bool _tryAgainLater(int status) => status >= 500 || status == 429;

  /// The reason [error], thrown while signing in or asking for the
  /// binding, ends the run: the main server's own no
  /// ([PersonSignInFailure], unless it was a server error) is
  /// [LiveSyncReason.refused]; a network that failed, or no answer in
  /// time, is [LiveSyncReason.unreachable].
  static LiveSyncReason reasonFor(Object error) {
    if (error is PersonSignInFailure || error is DeviceSignInFailure) {
      final status = error is PersonSignInFailure
          ? error.status
          : (error as DeviceSignInFailure).status;
      return status != null && _tryAgainLater(status)
          ? LiveSyncReason.unreachable
          : LiveSyncReason.refused;
    }
    if (error is http.ClientException ||
        error is SocketException ||
        error is TlsException ||
        error is HttpException ||
        error is WebSocketException ||
        error is TimeoutException) {
      return LiveSyncReason.unreachable;
    }
    return LiveSyncReason.refused;
  }

  /// [url] when it is a secure websocket at the main server's own host and
  /// port: the person's token goes with it, so no other server gets it.
  Uri? _checkedUrl(String url) {
    final u = Uri.tryParse(url);
    if (u == null || u.scheme != 'wss') return null;
    if (u.host != base.host || u.port != base.port) return null;
    return u;
  }

  void _arrived(dynamic message) {
    if (_ended || message is! String) return;
    _listenQuietly();
    if (_syncing && !(_handshake?.isCompleted == false)) {
      _held.add(message);
      return;
    }
    _queue(message);
  }

  void _queue(String message) {
    _chain = _chain.then((_) => _handle(message)).catchError(
      (Object e, StackTrace st) {
        FhirantLogging().logError('Live update not taken', e, st);
        _needed(LiveSyncReason.syncFailed, '$e');
      },
    );
  }

  Future<void> _handle(String message) async {
    if (_ended) return;
    final status = _statusIn(message);
    if (status == null) return;
    final (:type, :events, :bundle) = status;
    final handshake = _handshake;
    if (type == 'handshake' && handshake != null && !handshake.isCompleted) {
      handshake.complete(events);
      return;
    }
    switch (type) {
      case 'handshake' || 'heartbeat':
        // Every event counted before it was sent: a count past the last
        // taken is one missed (errors.html), and one behind it a count
        // that started again.
        if (events != _expected) {
          _needed(
            LiveSyncReason.gap,
            'the main server has counted $events events, this phone '
            '$_expected',
          );
        }
      case 'event-notification':
        if (events <= _expected) return;
        if (events != _expected + 1) {
          return _needed(
            LiveSyncReason.gap,
            'event $events came after event $_expected',
          );
        }
        final record = recordIn(bundle, base);
        if (record == null) {
          return _needed(
            LiveSyncReason.gap,
            'event $events carried no record this phone can take',
          );
        }
        final report = await take([record]);
        if (_ended) return;
        if (report == null) {
          return _needed(
            LiveSyncReason.syncFailed,
            'another sync held this phone when ${record.key} arrived',
          );
        }
        _expected = events;
        final written = report.writtenHere + report.deletedHere > 0;
        _out.add(LiveApplied(written ? [record.key] : const [], report));
    }
  }

  /// The status a notification carries, when it is one for this run's
  /// Subscription.
  ({String type, int events, Map<String, dynamic> bundle})? _statusIn(
    String message,
  ) {
    final Object? json;
    try {
      json = jsonDecode(message);
    } on FormatException {
      return null;
    }
    if (json is! Map<String, dynamic> || json['resourceType'] != 'Bundle') {
      return null;
    }
    final entries = json['entry'];
    if (entries is! List || entries.isEmpty || entries.first is! Map) {
      return null;
    }
    final status = (entries.first as Map)['resource'];
    if (status is! Map || status['resourceType'] != 'SubscriptionStatus') {
      return null;
    }
    final reference = status['subscription'];
    final ref = reference is Map ? reference['reference'] : null;
    if (ref is! String || !ref.endsWith('Subscription/$_subscriptionId')) {
      return null;
    }
    final type = status['type'];
    final events = int.tryParse('${status['eventsSinceSubscriptionStart']}');
    if (type is! String || events == null) return null;
    return (type: type, events: events, bundle: json);
  }

  /// The record an event notification carries, as a sync takes it down:
  /// the version written, or a delete of the record named with its own
  /// version id (`response.etag`, live_updates.dart). Null for anything
  /// else, which the phone settles by a sync: a key that is not an R4 type
  /// and a FHIR id, as the sync refuses it (sync_wire.dart
  /// [isResourceKey]: `admin/users/2/role` from a peer would otherwise be
  /// a write to the phone's own account route, review of PR #110), or a
  /// delete with no
  /// version (it could not be told from one before the record was made
  /// again).
  @visibleForTesting
  static DownRecord? recordIn(Map<String, dynamic> bundle, Uri base) {
    final entries = bundle['entry'];
    if (entries is! List || entries.length < 2 || entries[1] is! Map) {
      return null;
    }
    final entry = entries[1] as Map;
    final resource = entry['resource'];
    final request = entry['request'];
    final response = entry['response'];
    final method = request is Map ? request['method'] : null;
    if (resource is Map<String, dynamic>) {
      final type = resource['resourceType'];
      final id = resource['id'];
      final meta = resource['meta'];
      final versionId = meta is Map ? meta['versionId'] : null;
      if (type is! String || id is! String || versionId is! String) {
        return null;
      }
      final key = '$type/$id';
      if (!isResourceKey(key)) return null;
      return (
        key: key,
        status: 200,
        versionId: versionId,
        json: resource,
        deletedBy: null,
        deletedSavedAt: null,
        deletedClockAhead: false,
        history: null,
      );
    }
    if (method != 'DELETE') return null;
    final url = (request as Map)['url'];
    if (url is! String) return null;
    final key = url.startsWith('$base') ? url.substring('$base'.length) : url;
    if (!isResourceKey(key)) return null;
    final etag = response is Map ? response['etag'] : null;
    final version = etag is String
        ? RegExp(r'^(?:W/)?"([^"]+)"$').firstMatch(etag)?.group(1)
        : null;
    if (version == null) return null;
    return (
      key: key,
      status: 200,
      versionId: version,
      json: null,
      deletedBy: null,
      deletedSavedAt: null,
      deletedClockAhead: false,
      history: null,
    );
  }

  void _listenQuietly() {
    if (_ended || _handshake == null || !_handshake!.isCompleted) {
      return;
    }
    _quietTimer?.cancel();
    _quietTimer = Timer(quiet, () {
      _needed(
        LiveSyncReason.heartbeatsMissed,
        'nothing from the main server for ${quiet.inSeconds} seconds',
      );
    });
  }

  /// Binds again on the same socket before the binding ends.
  void _renewAt(DateTime expires) {
    _renewTimer?.cancel();
    final wait = expires.difference(_clock()) - renewBefore;
    _renewTimer = Timer(wait.isNegative ? Duration.zero : wait, () {
      _chain = _chain.then((_) async {
        if (_ended) return;
        try {
          final binding = await _binding();
          if (binding == null || _ended) return;
          if (_checkedUrl(binding.url) == null) {
            return _needed(
              LiveSyncReason.refused,
              'the main server named a websocket at ${binding.url}',
            );
          }
          _socket?.add('bind-with-token: ${binding.token}');
          _renewAt(binding.expires);
        } on Object catch (e) {
          _needed(reasonFor(e), 'binding again failed: $e');
        }
      });
    });
  }

  void _closedByServer(WebSocket socket, [Object? error]) {
    if (_ended) return;
    final code = socket.closeCode;
    if (code == LiveClose.accessEnded) {
      return _needed(
        LiveSyncReason.accessEnded,
        socket.closeReason ?? 'access ended',
      );
    }
    _needed(
      LiveSyncReason.serverClosed,
      error != null
          ? '$error'
          : 'the main server closed the socket (${code ?? 'no code'}'
              '${socket.closeReason == null ? '' : ': ${socket.closeReason}'})',
    );
  }

  void _needed(LiveSyncReason reason, String detail) =>
      _end(LiveSyncNeeded(reason, detail));

  /// Calls off whatever of this run is waiting on the network: a sign-in,
  /// a request for the binding, a websocket being opened. Without it, a
  /// main server that stopped answering held the run, and every wait for
  /// its end, for good (Scarab security's review, 2026-12-22). Both
  /// clients are this run's alone.
  void _callOff() {
    client.close();
    socketClient.close(force: true);
  }

  void _end(LiveEvent last) {
    if (_ended) return;
    _ended = true;
    _callOff();
    _quietTimer?.cancel();
    _renewTimer?.cancel();
    final handshake = _handshake;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(TimeoutException('ended'));
    }
    unawaited(_socket?.close(1000));
    if (!_out.isClosed) {
      _out.add(last);
      unawaited(_out.close());
    }
    unawaited(_finish());
  }

  /// Completes when nothing of this run is under way: the sync it started
  /// has stopped and the update being taken is written or not.
  Future<void> _settled() async {
    await _job?.done;
    await _chain;
    await _starting;
  }

  Future<void> _cancel() async {
    _ended = true;
    _callOff();
    _quietTimer?.cancel();
    _renewTimer?.cancel();
    final handshake = _handshake;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(TimeoutException('cancelled'));
    }
    await _socket?.close(1000);
    await _finish();
  }
}

/// [inner], with each request given [within] to start answering: a main
/// server that takes a request and never answers ends it with a
/// [TimeoutException] instead of holding it for good. dart:io's client
/// limits only reaching the server (`connectionTimeout`).
class AnswerWithin extends http.BaseClient {
  /// [inner], each request limited to [within].
  AnswerWithin(this.inner, this.within);

  /// The client the requests go through.
  final http.Client inner;

  /// How long the server has to start answering.
  final Duration within;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      inner.send(request).timeout(within);

  @override
  void close() => inner.close();
}
