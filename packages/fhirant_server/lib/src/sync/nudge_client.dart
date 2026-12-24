/// A device listening, as itself, for word that something changed for it
/// at the server above (Grey 2026-12-24: an open socket, never a timer or
/// polling).
///
/// The server's side is live/live_updates.dart: HL7's Subscriptions R5
/// Backport STU 1.1.0 for R4B, websocket channel, content `empty`
/// (payloads.html: no resource, no focus; "empty payloads expose the
/// lowest risk, since they contain no PHI"). Two topics use it:
///
/// - [LiveUpdates.phonePeopleTopicUrl]: a phone waiting for a person to
///   be approved hears when an administrator decides
///   (MainServerSync.watchApprovals), and signs the person in again.
/// - [LiveUpdates.topicUrl]: the ground server hears when the cloud
///   server's records change (MainServerSync.watchRecords), and syncs,
///   which brings every version. CouchDB's continuous replication works
///   the same way: its changes feed carries ids only, and the replicator
///   then fetches the revisions it lacks (Replication Protocol 2.4.2.4
///   and 2.4.2.5, docs.couchdb.org, read 2026-12-24).
///
/// The device makes its Subscription each time it starts listening; the
/// server keeps one per device per topic and deletes the one before
/// (LiveUpdates.recordOwner). It never reconnects by itself: a broken
/// line, missed heartbeats or a refusal end the stream with
/// [NudgeEnded], and its caller decides when to listen again.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/live/live_updates.dart'
    show LiveClose, LiveUpdates;
import 'package:fhirant_server/src/sync/live_client.dart';
import 'package:http/http.dart' as http;

/// What a device's listening did.
sealed class NudgeEvent {
  const NudgeEvent();
}

/// Bound: the server will tell of every change from now on. Whatever
/// changed before is not told, so the device asks now, as on [NudgeChanged].
final class NudgeConnected extends NudgeEvent {
  const NudgeConnected();
}

/// Something changed for the device at the server. The message says not
/// what: the device asks.
final class NudgeChanged extends NudgeEvent {
  const NudgeChanged();
}

/// The listening ended, for [reason] ([detail] says more). The last event.
/// A cancel ends it with no event.
final class NudgeEnded extends NudgeEvent {
  const NudgeEnded(this.reason, this.detail);

  /// Why, in the words a person's live updates use.
  final LiveSyncReason reason;

  /// The particulars.
  final String detail;

  @override
  String toString() => 'NudgeEnded(${reason.name}): $detail';
}

/// One device listening on one topic at one server: [token] signs the
/// device in as itself (throws to refuse; [fresh] signs in again rather
/// than reusing a sign-in the server answered 401 to).
class NudgeRun {
  /// A run, not started until its [stream] is listened to.
  NudgeRun({
    required this.base,
    required this.client,
    required this.socketClient,
    required this.token,
    required this.topic,
    required this.reason,
    required this.quiet,
    required this.handshakeWithin,
    required this.renewBefore,
    this.onFinished,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    _out = StreamController<NudgeEvent>(
      onListen: () => unawaited(_start()),
      onCancel: _cancel,
    );
  }

  /// The server's base URL, ending in `/`.
  final Uri base;

  /// The pinned HTTP client to the server; this run's alone.
  final http.Client client;

  /// The pinned dart:io client the websocket opens through; this run's
  /// alone.
  final HttpClient socketClient;

  /// The device's own access token at the server.
  final Future<String> Function({bool fresh}) token;

  /// The topic listened to ([LiveUpdates.topics]).
  final String topic;

  /// The Subscription's reason, for whoever reads it at the server.
  final String reason;

  /// How long with nothing from the server before the line counts as
  /// gone ([LiveSyncReason.heartbeatsMissed]).
  final Duration quiet;

  /// How long the server has to answer a request, the websocket's
  /// opening, and the bind. A refused bind is not answered.
  final Duration handshakeWithin;

  /// How long before the binding ends the device binds again on the
  /// same socket.
  final Duration renewBefore;

  /// Called once when the run has ended, either way, and nothing of it is
  /// under way.
  final void Function()? onFinished;

  final DateTime Function() _clock;

  late final StreamController<NudgeEvent> _out;

  /// The events, as they happen. Cancelling closes the socket; the cancel
  /// completes when nothing of the run is under way.
  Stream<NudgeEvent> get stream => _out.stream;

  WebSocket? _socket;
  String? _subscriptionId;
  int _events = 0;
  bool _ended = false;
  Completer<int>? _handshake;
  Timer? _quietTimer;
  Timer? _renewTimer;
  Future<void>? _starting;
  Future<void> _chain = Future<void>.value();
  Future<void>? _finishing;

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
        return _endWith(LiveRun.reasonFor(e), '$e');
      }
      if (binding == null || _ended) return;
      final url = _checkedUrl(binding.url);
      if (url == null) {
        return _endWith(
          LiveSyncReason.refused,
          'the server named a websocket at ${binding.url}, not at '
          '${base.host}:${base.port}',
        );
      }
      final WebSocket socket;
      try {
        socket = await WebSocket.connect(
          '$url',
          headers: {'Authorization': 'Bearer ${binding.bearer}'},
          customClient: socketClient,
        ).timeout(handshakeWithin);
      } on Object catch (e) {
        return _endWith(LiveSyncReason.unreachable, 'could not connect: $e');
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
      try {
        _events = await handshake.future.timeout(handshakeWithin);
      } on TimeoutException {
        return _endWith(
          LiveSyncReason.unreachable,
          'the server did not answer the bind',
        );
      }
      if (_ended) return;
      _listenQuietly();
      _renewAt(binding.expires);
      _out.add(const NudgeConnected());
    } on Object catch (e, st) {
      FhirantLogging().logError('Listening as this device failed', e, st);
      _endWith(LiveSyncReason.serverClosed, '$e');
    }
  }

  /// Makes the device's Subscription (once per run) and asks for a
  /// binding token, signing in again once when the server answers 401.
  /// Null with the run ended when the server refuses.
  Future<({String bearer, String token, DateTime expires, String url})?>
      _binding() async {
    var bearer = await token();
    var fresh = false;
    Map<String, String> headers(String bearer) => {
          'Authorization': 'Bearer $bearer',
          'Accept': 'application/fhir+json',
        };
    for (var attempt = 0; attempt < 3 && !_ended; attempt++) {
      var id = _subscriptionId;
      if (id == null) {
        final made = await client.post(
          base.resolve('Subscription'),
          headers: {
            ...headers(bearer),
            'Content-Type': 'application/fhir+json',
            'Prefer': 'return=representation',
          },
          body: jsonEncode(
            LiveRun.subscriptionFor(reason, topic: topic, content: 'empty'),
          ),
        );
        if (made.statusCode == 401 && !fresh) {
          fresh = true;
          bearer = await token(fresh: true);
          continue;
        }
        if (made.statusCode != 201) {
          _endWith(
            LiveRun.byStatus(made.statusCode),
            'the server did not make the Subscription (${made.statusCode})',
          );
          return null;
        }
        id = LiveRun.createdIdOf(made);
        if (id == null) {
          _endWith(LiveSyncReason.refused, 'the server named no Subscription');
          return null;
        }
        _subscriptionId = id;
      }
      final reply = await client.post(
        base.resolve('Subscription/$id/\$get-ws-binding-token'),
        headers: headers(bearer),
      );
      if (reply.statusCode == 200) {
        final parsed = LiveRun.bindingFrom(reply.body);
        if (parsed == null) {
          _endWith(LiveSyncReason.refused, 'the server sent no binding token');
          return null;
        }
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
      _endWith(
        LiveRun.byStatus(reply.statusCode),
        'the server gave no binding token (${reply.statusCode})',
      );
      return null;
    }
    if (!_ended) {
      _endWith(LiveSyncReason.refused, 'the server gave no binding token');
    }
    return null;
  }

  /// [url] when it is a secure websocket at the server's own host and
  /// port: the device's token goes with it, so no other server gets it.
  Uri? _checkedUrl(String url) {
    final u = Uri.tryParse(url);
    if (u == null || u.scheme != 'wss') return null;
    if (u.host != base.host || u.port != base.port) return null;
    return u;
  }

  void _arrived(dynamic message) {
    if (_ended || message is! String) return;
    final status = _statusIn(message);
    if (status == null) return;
    final (:type, :events) = status;
    final handshake = _handshake;
    if (type == 'handshake' && handshake != null && !handshake.isCompleted) {
      handshake.complete(events);
      return;
    }
    _listenQuietly();
    switch (type) {
      case 'event-notification':
        _events = events;
        _out.add(const NudgeChanged());
      case 'heartbeat' || 'handshake':
        // A count past the last told is an event this device missed
        // (errors.html); one behind is a count that started again. Either
        // way something may have changed unheard of.
        if (events != _events) {
          _events = events;
          _out.add(const NudgeChanged());
        }
    }
  }

  /// The status [message] carries, when it is a notification for this
  /// run's Subscription.
  ({String type, int events})? _statusIn(String message) {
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
    return (type: type, events: events);
  }

  void _listenQuietly() {
    if (_ended) return;
    _quietTimer?.cancel();
    _quietTimer = Timer(quiet, () {
      _endWith(
        LiveSyncReason.heartbeatsMissed,
        'nothing from the server for ${quiet.inSeconds} seconds',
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
            return _endWith(
              LiveSyncReason.refused,
              'the server named a websocket at ${binding.url}',
            );
          }
          _socket?.add('bind-with-token: ${binding.token}');
          _renewAt(binding.expires);
        } on Object catch (e) {
          _endWith(LiveRun.reasonFor(e), 'binding again failed: $e');
        }
      });
    });
  }

  void _closedByServer(WebSocket socket, [Object? error]) {
    if (_ended) return;
    final code = socket.closeCode;
    if (code == LiveClose.accessEnded) {
      return _endWith(
        LiveSyncReason.accessEnded,
        socket.closeReason ?? 'access ended',
      );
    }
    _endWith(
      LiveSyncReason.serverClosed,
      error != null
          ? '$error'
          : 'the server closed the socket (${code ?? 'no code'}'
              '${socket.closeReason == null ? '' : ': ${socket.closeReason}'})',
    );
  }

  /// Calls off whatever of this run waits on the network.
  void _callOff() {
    client.close();
    socketClient.close(force: true);
  }

  void _stop() {
    _ended = true;
    _callOff();
    _quietTimer?.cancel();
    _renewTimer?.cancel();
    final handshake = _handshake;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(TimeoutException('ended'));
    }
  }

  void _endWith(LiveSyncReason reason, String detail) {
    if (_ended) return;
    _stop();
    unawaited(_socket?.close(1000));
    if (!_out.isClosed) {
      _out.add(NudgeEnded(reason, detail));
      unawaited(_out.close());
    }
    unawaited(_finish());
  }

  Future<void> _finish() => _finishing ??= () async {
        await _starting;
        await _chain;
        onFinished?.call();
      }();

  Future<void> _cancel() async {
    _stop();
    await _socket?.close(1000);
    await _finish();
  }
}
