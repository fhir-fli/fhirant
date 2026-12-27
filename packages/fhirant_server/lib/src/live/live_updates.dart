import 'dart:convert';
import 'dart:math';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/own_staff_read.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/token_bound.dart';
import 'package:fhirant_server/src/middlewares/auth_middleware.dart'
    show deviceRole, scopesNow;
import 'package:fhirant_server/src/sync/audit_forwarder.dart' show keepsRecords;
import 'package:fhirant_server/src/sync/sync_job.dart'
    show deviceSkippedTypes, isSpecVersion, syncSkippedTypes;
import 'package:fhirant_server/src/utils/jwt_service.dart';
import 'package:fhirant_server/src/utils/patient_scope.dart';
import 'package:fhirant_server/src/utils/token_hasher.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Why the server closed a live-update socket, as its websocket close code
/// (RFC 6455 §7.4.2: 4000–4999 are the application's own). A phone words
/// each one differently (Scarab's Sync page).
abstract final class LiveClose {
  /// The binding's hour ran out and the phone did not bind again.
  static const bindingExpired = 4000;

  /// The person's session no longer stands ([SessionEnded]).
  static const accessEnded = 4001;

  /// The Subscription was deleted, switched off, or is no longer the
  /// person's.
  static const subscriptionEnded = 4002;

  /// The store was restored from a backup: what the phone holds must be
  /// settled by a sync.
  static const storeRestored = 4003;

  /// The server is stopping. RFC 6455's 1001 (going away) is refused by
  /// the socket library (web_socket: 1000 or 3000–4999 only), so this.
  static const serverStopping = 4004;
}

/// One change for [LiveUpdates.deliver]: the version written, or a delete
/// of [key] ([resource] null).
typedef LiveChange = ({String key, Map<String, dynamic>? resource});

/// Live updates to phones: the websocket channel of HL7's Subscriptions R5
/// Backport STU 1.1.0 for R4B, with full-resource payloads, on one topic,
/// [topicUrl] — every record a person may read, created, changed or
/// deleted (SYNC-PLAN F2; Grey 2026-12-19 and 2026-12-21).
///
/// The workflow is channels.html, "Websockets" (read 2026-12-21): the
/// client creates a Subscription with channel.type websocket; asks
/// `$get-ws-binding-token`; connects to the `websocket-url` it is given;
/// sends `bind-with-token`; the server answers with a handshake and then
/// sends heartbeats and event notifications. "Either the server or the
/// client may close the websocket connection." Each notification is a
/// history Bundle whose first entry is a SubscriptionStatus
/// (Bundle-r4b-notification-full-resource.json in the IG package).
///
/// Numbered: every event a Subscription's owner may read is counted, in
/// the store, before it is sent ([FhirAntDb.countLiveEvent]; errors.html:
/// the server "SHALL ... Increment the eventsSinceSubscriptionStart
/// counter internally"), and every message carries the count, so a phone
/// that sees a number skipped knows to sync.
///
/// Who may hear: only the person who created the Subscription, from the
/// phone they created it on ([FhirAntDb.liveOwnerOf]); FHIR names no owner
/// of a Subscription, so the server records one (review of 2026-12-21:
/// readability alone let any clinician bind to another's). Each record is
/// checked against what that person may read when it is counted, and the
/// person's session is checked again, by the checks every request makes
/// ([userSessionNow]), at every send and every heartbeat, as Medplum does
/// at each send (packages/server/src/ws/subscriptions.ts,
/// notifySubscriber, read 2026-12-21). A session that no longer stands
/// closes the socket ([LiveClose.accessEnded]).
class LiveUpdates {
  /// Live updates over [db].
  LiveUpdates(
    this.db, {
    DateTime Function()? clock,
    this.bindingLasts = const Duration(hours: 1),
    String Function()? newToken,
  })  : _clock = clock ?? DateTime.now,
        _newToken = newToken ?? _randomToken;

  /// The store: owners, counts, and the records' read checks.
  final FhirAntDb db;
  final DateTime Function() _clock;
  final String Function() _newToken;

  /// How long a binding token is valid, and the binding made with it: its
  /// `expiration` (OperationDefinition
  /// backport-subscription-get-ws-binding-token: "The date and time this
  /// token is valid until"). Medplum gives an hour
  /// (getwsbindingtoken.ts, ONE_HOUR, read 2026-12-21), and its binding
  /// outlives the access token that asked for it, as this one does: the
  /// person's session is checked at every send instead. Before it ends the
  /// phone asks again and binds again on the same socket (channels.html
  /// steps 10–13); otherwise the server closes it. A token binds once
  /// (fhirant's choice; the spec sets no rule): one seen in a log after
  /// use is worth nothing.
  final Duration bindingLasts;

  /// The records topic: every record a person may read.
  static const topicUrl =
      'http://fhirfli.dev/fhirant/SubscriptionTopic/records';

  /// The approvals topic: a change to who may sign in on one phone, for
  /// that phone signed in as itself (Grey 2026-12-24). It fires when an
  /// administrator approves or refuses a person on the phone, or
  /// activates or deactivates the account of a person the phone asked
  /// for. Content `empty` only: the phone asks again by signing the
  /// person in, and that answer is the authority, so the message carries
  /// nothing anyone could forge or replay.
  static const phonePeopleTopicUrl =
      'http://fhirfli.dev/fhirant/SubscriptionTopic/phone-people';

  /// The topics this server serves.
  static const Set<String> topics = {topicUrl, phonePeopleTopicUrl};

  /// The extension that names a Subscription's payload content
  /// (StructureDefinition-backport-payload-content), on
  /// `Subscription.channel.payload`.
  static const payloadContentUrl = 'http://hl7.org/fhir/uv/'
      'subscriptions-backport/StructureDefinition/backport-payload-content';

  /// The extension that names a Subscription's heartbeat period in seconds
  /// (StructureDefinition-backport-heartbeat-period), on
  /// `Subscription.channel`. Its definition: "If not present, a heartbeat
  /// notification is not" sent.
  static const heartbeatPeriodUrl = 'http://hl7.org/fhir/uv/'
      'subscriptions-backport/StructureDefinition/backport-heartbeat-period';

  /// The heartbeat this server sends, in seconds. CouchDB's changes feed
  /// beats every 60 s by default (api/database/changes.html, read
  /// 2026-12-21); Medplum every 10 s.
  static const heartbeatSeconds = 60;

  final Map<String, _Issued> _issued = {};
  final Map<WebSocketSink, Map<String, _Binding>> _bound = {};

  /// The topic [subscription] is on, when it is one of [topics].
  static String? topicOf(fhir.Subscription subscription) {
    final criteria = subscription.criteria.valueString?.trim();
    return topics.contains(criteria) ? criteria : null;
  }

  /// Whether [subscription] is on one of this server's topics.
  static bool isLive(fhir.Subscription subscription) =>
      topicOf(subscription) != null;

  /// The payload content [subscription] asks for
  /// ([payloadContentUrl]), or null.
  static String? contentOf(fhir.Subscription subscription) =>
      subscription.channel.payload?.element?.extension_
          ?.where((e) => e.url.valueString == payloadContentUrl)
          .map((e) => e.valueX)
          .whereType<fhir.FhirCode>()
          .firstOrNull
          ?.valueString;

  /// Why [subscription], on one of this server's topics, cannot be
  /// honoured, or null. A websocket channel, JSON, and this server's
  /// heartbeat period; the rest of the Subscription is the client's.
  ///
  /// [byDevice] is whether a phone or server signed in as itself writes
  /// it. A person hears full records on the records topic; a device hears
  /// only that something changed (content `empty`), on either topic.
  /// payloads.html (Backport STU 1.1.0, read 2026-12-24, verbatim): "From
  /// a security perspective, empty payloads expose the lowest risk, since
  /// they contain no PHI." A device then asks: the server above syncs, a
  /// phone signs the waiting person in.
  static String? problemWith(
    fhir.Subscription subscription, {
    bool byDevice = false,
  }) {
    final topic = topicOf(subscription) ?? topicUrl;
    final channel = subscription.channel;
    if (channel.type.valueString != 'websocket') {
      return 'The topic $topic is sent over a websocket channel only.';
    }
    // channels.html, "Websockets" (read 2026-12-21): "Notifications sent
    // from the server SHALL be in the MIME Type specified by the
    // Subscription.channel.payload". This server sends JSON.
    if (channel.payload?.valueString != 'application/fhir+json') {
      return 'The topic $topic is sent as application/fhir+json only: '
          'channel.payload must say so.';
    }
    final content = contentOf(subscription);
    if (byDevice) {
      if (content != 'empty') {
        return 'A device signed in as itself hears that something changed, '
            'not what: channel.payload needs the extension '
            '$payloadContentUrl with the code empty.';
      }
      return null;
    }
    if (topic == phonePeopleTopicUrl) {
      return 'The topic $phonePeopleTopicUrl is for a phone signed in as '
          'itself.';
    }
    if (content != 'full-resource') {
      return 'The topic $topicUrl sends full-resource payloads only: '
          'channel.payload needs the extension $payloadContentUrl with the '
          'code full-resource.';
    }
    return null;
  }

  /// [subscription] with this server's heartbeat period, whatever the
  /// client sent there.
  static fhir.Subscription withHeartbeat(fhir.Subscription subscription) {
    final channel = subscription.channel;
    return subscription.copyWith(
      channel: channel.copyWith(
        extension_: [
          ...?channel.extension_
              ?.where((e) => e.url.valueString != heartbeatPeriodUrl),
          fhir.FhirExtension(
            url: fhir.FhirUri(heartbeatPeriodUrl),
            valueX: fhir.FhirUnsignedInt(heartbeatSeconds),
          ),
        ],
      ),
    );
  }

  /// Records [principal], the person writing [subscriptionId], as its
  /// owner, when it has none. A caller that is no person's session here
  /// (no account, an app signed in as itself) records nothing, and no
  /// token is ever issued for the Subscription.
  ///
  /// The first owner stays: another person's update of the Subscription
  /// does not make it theirs (review of 2026-12-21: it did, and the first
  /// owner's open socket then heard what the second may read). Called
  /// once the write is saved, never before: a write refused after this
  /// would have claimed an id someone else then made (review 3).
  ///
  /// No token generation is kept: the owner stands while the account is
  /// active, the phone's app registered and the person not refused on it;
  /// a session ended by a password or role change ends that socket's
  /// binding, and the phone binds again with its new session (review 3:
  /// the generation kept here ended the Subscription for good).
  ///
  /// A phone or server signed in as itself ([deviceRole]) owns the
  /// Subscription as that device, one per device per [topic]
  /// ([deviceOwner]); any other app owns none.
  Future<void> recordOwner(
    String subscriptionId,
    Principal? principal, {
    String topic = topicUrl,
  }) async {
    if (principal == null) return;
    final owner = await ownerKey(db, principal, topic: topic);
    if (owner == null) return;
    await db.setLiveOwner(subscriptionId, owner);
    if (await db.liveOwnerOf(subscriptionId) != owner) return;
    // One per person per phone: the one made last stands, and any made
    // before it by the same person on the same phone is deleted. Each
    // live Subscription costs a count in the store on every write here,
    // listened to or not, and an account that may only read may make them
    // (request_authorization.dart, mayCreateOwnLiveSubscription): without
    // this, one account could make the server do as many writes per write
    // as it made Subscriptions (review of 2026-12-22).
    for (final other in await db.liveSubscriptionsOwnedBy(owner)) {
      if (other == subscriptionId) continue;
      await db.deleteResource(fhir.R4ResourceType.Subscription, other);
      await forget(other);
    }
  }

  /// The owner [principal] is recorded as ([recordOwner]): the person's
  /// account and the phone they signed in on, or a device signed in as
  /// itself on [topic]; null for any other caller, who owns none.
  static Future<String?> ownerKey(
    FhirAntDb db,
    Principal principal, {
    String topic = topicUrl,
  }) async {
    if (principal.userId < 0) {
      final clientId = principal.clientId;
      if (clientId == null || principal.role != deviceRole) return null;
      return deviceOwner(clientId, topic);
    }
    final account = await db.getUserById(principal.userId);
    if (account == null) return null;
    return jsonEncode({
      'sub': account.accountKey,
      if (principal.clientId != null) 'client_id': principal.clientId,
    });
  }

  /// The owner recorded for a device, [clientId], on [topic]: one
  /// Subscription per device per topic.
  static String deviceOwner(String clientId, String topic) =>
      jsonEncode({'device': clientId, 'topic': topic});

  /// The answer to `$get-ws-binding-token` on [subscriptionId] for
  /// [principal], whose session [payload] and [tokenHash] are: a token,
  /// its expiration and the websocket url, or why none ([refused]).
  ///
  /// Only the owner gets one, from the phone the Subscription was made on.
  /// [base] is this server's FHIR base, for the references in each
  /// notification; [websocketUrl] where to connect.
  Future<({Map<String, dynamic>? parameters, String? refused})> issue({
    required String subscriptionId,
    required Principal principal,
    required Map<String, dynamic> payload,
    required String tokenHash,
    required String base,
    required String websocketUrl,
  }) async {
    final owner = await _ownerOf(subscriptionId);
    if (owner == null ||
        !_sameSession(owner, payload) ||
        (_isDevice(owner) && !await _deviceStands(owner, payload, tokenHash))) {
      return (
        parameters: null,
        refused: 'Only the person who made this Subscription, on the phone '
            'they made it on, or the device that made it, may bind to it.',
      );
    }
    final now = _clock();
    _dropStaleTokens(now);
    final token = _newToken();
    final expires = now.add(bindingLasts);
    _issued[TokenHasher.hash(token)] = _Issued(
      subscriptionId: subscriptionId,
      payload: payload,
      tokenHash: tokenHash,
      base: base,
      expires: expires,
    );
    return (
      parameters: {
        'resourceType': 'Parameters',
        'parameter': [
          {'name': 'token', 'valueString': token},
          {'name': 'expiration', 'valueDateTime': _instant(expires)},
          {'name': 'subscription', 'valueString': subscriptionId},
          {'name': 'websocket-url', 'valueUrl': websocketUrl},
        ],
      },
      refused: null,
    );
  }

  /// Handles one message from [sink]: a `bind-with-token` binds and is
  /// answered with the handshake; anything else is ignored, as an unknown
  /// message always was (websocket_subscriptions.dart). Returns whether
  /// the message was a bind this class handled, bound or not.
  ///
  /// The message is written two ways in channels.html's diagram
  /// (`bind-with-token token-abc`, `bind-with-token: token-def`) and as
  /// JSON by Medplum (`{"type": "bind-with-token", "payload": {"token":
  /// ...}}`); each is read.
  ///
  /// [connectedAs] is who opened the socket: it must be the owner, on the
  /// owner's phone, so a token seen by someone else binds nothing on their
  /// socket (review of 2026-12-21).
  Future<bool> handleMessage(
    String message,
    WebSocketSink sink, {
    required Principal? connectedAs,
  }) async {
    final token = bindTokenIn(message);
    if (token == null) return false;
    final now = _clock();
    final issued = _issued.remove(TokenHasher.hash(token));
    if (issued == null || now.isAfter(issued.expires)) {
      FhirantLogging().logInfo('Live update bind refused: unknown or late');
      return true;
    }
    final owner = await _ownerOf(issued.subscriptionId);
    final bool stands;
    if (owner == null || !_sameSession(owner, issued.payload)) {
      stands = false;
    } else if (_isDevice(owner)) {
      stands = connectedAs != null &&
          connectedAs.userId < 0 &&
          connectedAs.clientId == owner['device'] &&
          await _deviceStands(owner, issued.payload, issued.tokenHash);
    } else {
      final session =
          await userSessionNow(issued.payload, issued.tokenHash, db);
      stands = session.ended == null &&
          connectedAs != null &&
          connectedAs.userId == session.account?.id &&
          connectedAs.clientId == owner['client_id'];
    }
    if (!stands) {
      FhirantLogging().logInfo('Live update bind refused: access');
      return true;
    }
    final subscription = await _active(issued.subscriptionId);
    if (subscription == null) return true;
    final topic = topicOf(subscription)!;
    (_bound[sink] ??= {})[issued.subscriptionId] = _Binding(
      payload: issued.payload,
      tokenHash: issued.tokenHash,
      base: issued.base,
      expires: issued.expires,
      topic: topic,
    );
    sink.add(
      jsonEncode(
        _bundle(
          issued.base,
          issued.subscriptionId,
          topic,
          'handshake',
          await db.liveEventsOf(issued.subscriptionId),
        ),
      ),
    );
    return true;
  }

  /// The token in [message] when it is a `bind-with-token`, or null.
  static String? bindTokenIn(String message) {
    final trimmed = message.trim();
    if (trimmed.startsWith('{')) {
      try {
        final json = jsonDecode(trimmed);
        if (json is Map &&
            json['type'] == 'bind-with-token' &&
            json['payload'] is Map &&
            (json['payload'] as Map)['token'] is String) {
          return (json['payload'] as Map)['token'] as String;
        }
      } on FormatException {
        return null;
      }
      return null;
    }
    // `bind-with-token token-abc` or `bind-with-token: token-def`.
    final match =
        RegExp(r'^bind-with-token(?::\s*|\s+)(\S+)$').firstMatch(trimmed);
    return match?.group(1);
  }

  /// Ends the live updates of the session [claims] names, its person on
  /// its phone, at sign-out: every binding it made is closed
  /// ([LiveClose.accessEnded]) and every token not yet used is dropped.
  Future<void> signedOut(Map<String, dynamic> claims) async {
    _issued.removeWhere((_, issued) => _sameSession(issued.payload, claims));
    for (final sink in _bound.keys.toList()) {
      for (final entry in (_bound[sink] ?? const {}).entries.toList()) {
        if (_sameSession(entry.value.payload, claims)) {
          await _closeOne(
            sink,
            entry.key,
            LiveClose.accessEnded,
            'signed out',
            only: entry.value,
          );
        }
      }
    }
  }

  /// Drops [sink] from every Subscription it was bound to.
  void release(WebSocketSink sink) => _bound.remove(sink);

  /// The number of sockets bound to [subscriptionId].
  int socketsFor(String subscriptionId) =>
      _bound.values.where((b) => b.containsKey(subscriptionId)).length;

  /// Counts [change] for [subscription], when its owner may read it, and
  /// sends it to every socket bound to it.
  ///
  /// The owner's standing is checked first; when it no longer stands
  /// (account inactive, app removed, person refused on the phone) the
  /// Subscription's sockets are closed ([LiveClose.accessEnded]) and
  /// nothing is counted: the phone syncs at every bind before it applies
  /// what it hears (Scarab's `MainServerSync.live`, agreed 2026-12-21),
  /// so what changed meanwhile reaches it by that sync, not by the count.
  /// For a reader confined to a patient's compartment,
  /// see [_placeFor].
  ///
  /// [deletedVersion] is a delete's own version id, sent as the entry's
  /// `response.etag` (R4B Bundle.entry.response.etag: "The Etag for the
  /// resource, if the operation for the entry produced a versioned
  /// resource"), so a phone can tell a delete from before a record was
  /// made again from one after it (review of PR B, 2026-12-22).
  ///
  /// [writer] is the client_id of who wrote it. A device's own writes are
  /// not told to it: the ground server's upload to the cloud server would
  /// otherwise come back to it as a change, and it would sync for nothing.
  Future<void> deliver(
    fhir.Subscription subscription,
    LiveChange change, {
    String? deletedVersion,
    String? writer,
  }) async {
    final id = subscription.id?.valueString;
    if (id == null || topicOf(subscription) != topicUrl) return;
    final owner = await _ownerOf(id);
    if (owner != null && _isDevice(owner)) {
      return _deliverToDevice(id, owner, change, writer);
    }
    final reader = await _ownerPrincipal(id);
    if (reader == null) {
      await _closeAll(id, LiveClose.accessEnded, 'access ended');
      return;
    }
    final slash = change.key.indexOf('/');
    final type = change.key.substring(0, slash);
    final recordId = change.key.substring(slash + 1);
    // What a phone's sync leaves alone, the live updates leave alone: the
    // phone takes the rest of the record by them, and the sync is what
    // settles a gap (sync_job.dart).
    if (syncSkippedTypes.contains(type) ||
        deviceSkippedTypes.contains(type) ||
        isSpecVersion(change.resource)) {
      return;
    }
    // Where the change stands for each patient a reader is confined to,
    // worked out once each.
    final places = <String, _Place>{};
    Future<_Place> placeFor(Principal who) async {
      // A person who may not read [type] hears of their own staff record
      // still, as their sync takes it down (own_staff_read.dart).
      if (!who.may(type, 'r')) {
        return await mayReadOwnStaffRecord(who, type, recordId, db)
            ? _Place.inIt
            : _Place.never;
      }
      final patient = who.compartmentFor(type, 'r')?.id;
      if (patient == null) return _Place.inIt;
      return places[patient] ??=
          await _placeFor(type, recordId, change.resource, patient);
    }

    final place = await placeFor(reader);
    if (place == _Place.never) return;
    final number = await db.countLiveEvent(id);
    if (place != _Place.inIt) return;
    // Phones carry no local-save marks (Grey 2026-12-19): the main
    // server's own stamps stay on the main server.
    final record =
        change.resource == null ? null : withoutLocalSave(change.resource!);
    for (final entry in _bindingsOf(id)) {
      final sink = entry.key;
      final binding = entry.value;
      if (!await _stillStands(sink, id, binding)) continue;
      // Each socket hears what its own session may read: the phone may
      // have bound from a session narrower than the one that made the
      // Subscription (review 4). What it may not is the gap it syncs by.
      final account = await db.getUserByAccountKey(
        binding.payload['sub'] as String? ?? '',
      );
      if (account == null ||
          await placeFor(_readerFrom(binding.payload, account)) !=
              _Place.inIt) {
        continue;
      }
      _send(
        sink,
        id,
        _bundle(
          binding.base,
          id,
          topicUrl,
          'event-notification',
          number,
          change: (key: change.key, resource: record),
          deletedVersion: deletedVersion,
        ),
      );
    }
  }

  /// [deliver] for a Subscription a device owns ([owner]): counted when
  /// the device still keeps this server's records ([_deviceNow]: it may
  /// read every record) and did not write it, and told as an empty event
  /// (payloads.html: no focus, no entry but the status). The device
  /// syncs, which brings every version.
  Future<void> _deliverToDevice(
    String id,
    Map<String, dynamic> owner,
    LiveChange change,
    String? writer,
  ) async {
    final app = await _deviceNow(owner);
    if (app == null) {
      await _closeAll(id, LiveClose.accessEnded, 'access ended');
      return;
    }
    if (writer != null && writer == owner['device']) return;
    final type = change.key.substring(0, change.key.indexOf('/'));
    if (syncSkippedTypes.contains(type) ||
        deviceSkippedTypes.contains(type) ||
        isSpecVersion(change.resource)) {
      return;
    }
    await _tellDevice(id);
  }

  /// Tells the device [clientId] that something on [topic] changed for it:
  /// its Subscription there, when it has one, counts an event and sends it
  /// empty. For [phonePeopleTopicUrl], called when a person on the phone
  /// is approved or refused, or their account activated or deactivated.
  Future<void> nudge(String topic, String clientId) async {
    // A device no longer allowed is cut off at the send
    // ([_stillStands]).
    for (final id
        in await db.liveSubscriptionsOwnedBy(deviceOwner(clientId, topic))) {
      await _tellDevice(id);
    }
  }

  /// Counts an event for the device's Subscription [id] and sends it empty
  /// to every socket bound to it that still stands.
  Future<void> _tellDevice(String id) async {
    final subscription = await _active(id);
    if (subscription == null) return;
    final topic = topicOf(subscription)!;
    final number = await db.countLiveEvent(id);
    for (final entry in _bindingsOf(id)) {
      if (!await _stillStands(entry.key, id, entry.value)) continue;
      _send(
        entry.key,
        id,
        _bundle(
          entry.value.base,
          id,
          topic,
          'event-notification',
          number,
          empty: true,
        ),
      );
    }
  }

  /// Where [resource], the version of `[type]/[recordId]` just written
  /// (null for a delete), stands for a reader confined to [patient]'s
  /// compartment:
  ///
  /// - [_Place.inIt]: the version written is in the compartment, or the
  ///   record is deleted and some version of it was. Counted and sent; the
  ///   delete says nothing the reader could not read.
  /// - [_Place.left]: the version written is not in the compartment and
  ///   some earlier version was. Counted and not sent: the gap makes the
  ///   phone sync, which settles what it may keep, and nothing of the new
  ///   version is told.
  /// - [_Place.never]: no version was ever in it: another patient's
  ///   record. Not counted, so the reader's count says nothing of what
  ///   is written for others (review 3, 2026-12-21: every change on the
  ///   server was counted, and each made the phone sync).
  ///
  /// Every stored version is looked at, not just the one before: a Bundle
  /// tells of a record once, at its last write, and the queue may run
  /// behind later writes (review 4: a record moved twice in one Bundle,
  /// or deleted, recreated and deleted again, was never told). A record
  /// once the patient's keeps being counted, never sent, after it moved
  /// away; each such change only makes the phone sync.
  Future<_Place> _placeFor(
    String type,
    String recordId,
    Map<String, dynamic>? resource,
    String patient,
  ) async {
    if (resource != null &&
        await _inCompartment(fhir.Resource.fromJson(resource), patient)) {
      return _Place.inIt;
    }
    final resourceType = fhir.R4ResourceType.fromString(type);
    if (resourceType == null) return _Place.never;
    for (final entry in await db.getHistory(resourceType, recordId)) {
      final r = entry.resource;
      if (r is fhir.Resource && await _inCompartment(r, patient)) {
        return resource == null ? _Place.inIt : _Place.left;
      }
    }
    return _Place.never;
  }

  /// Whether the version [resource] is in [patient]'s compartment, as a
  /// read finds it ([isInPatientCompartment]). For a Patient that is the
  /// patient, or one whose `link` names them: the R4B Patient
  /// CompartmentDefinition gives Patient the parameter `link`, which
  /// [isNewResourceInPatientCompartment] (written for a patient creating
  /// their own record) does not look at (review 5: a linked record the
  /// reader may read was never told).
  Future<bool> _inCompartment(fhir.Resource resource, String patient) async {
    if (resource is fhir.Patient) {
      return resource.id?.valueString == patient ||
          namesPatientByCompartment(resource, patient);
    }
    return isNewResourceInPatientCompartment(resource, patient, db);
  }

  /// Sends a heartbeat to every bound socket whose binding and session
  /// still stand, and closes the rest. Run every [heartbeatSeconds].
  Future<void> beat() async {
    final now = _clock();
    _dropStaleTokens(now);
    for (final sink in _bound.keys.toList()) {
      for (final entry in (_bound[sink] ?? const {}).entries.toList()) {
        final id = entry.key;
        final binding = entry.value;
        if (await _active(id) == null) {
          await _closeOne(
            sink,
            id,
            LiveClose.subscriptionEnded,
            'subscription ended',
          );
          continue;
        }
        if (!await _stillStands(sink, id, binding)) continue;
        _send(
          sink,
          id,
          _bundle(
            binding.base,
            id,
            binding.topic,
            'heartbeat',
            await db.liveEventsOf(id),
          ),
        );
      }
    }
  }

  /// Forgets the deleted Subscription [id]: its owner and count, and every
  /// socket bound to it ([LiveClose.subscriptionEnded]). A new Subscription
  /// with the same id starts from no events ("Events since the
  /// Subscription was created", R4B SubscriptionStatus).
  Future<void> forget(String id) async {
    await db.forgetLiveSubscription(id);
    await _closeAll(id, LiveClose.subscriptionEnded, 'subscription ended');
  }

  /// Closes every live-update socket, with [code]: after a restore, what a
  /// phone holds is settled by a sync, not by the events since.
  Future<void> closeEverything(int code, String reason) async {
    for (final sink in _bound.keys.toList()) {
      _bound.remove(sink);
      await _close(sink, code, reason);
    }
  }

  /// Whether [binding] of [sink] to [id] still stands: its hour not out,
  /// its session not ended. One that does not is closed.
  Future<bool> _stillStands(
    WebSocketSink sink,
    String id,
    _Binding binding,
  ) async {
    if (_clock().isAfter(binding.expires)) {
      await _closeOne(
        sink,
        id,
        LiveClose.bindingExpired,
        'binding expired',
        only: binding,
      );
      return false;
    }
    final owner = await _ownerOf(id);
    final bool ended;
    if (owner == null) {
      ended = true;
    } else if (_isDevice(owner)) {
      ended = !await _deviceStands(owner, binding.payload, binding.tokenHash);
    } else {
      final session =
          await userSessionNow(binding.payload, binding.tokenHash, db);
      ended = session.ended != null;
    }
    if (ended) {
      await _closeOne(
        sink,
        id,
        LiveClose.accessEnded,
        'access ended',
        only: binding,
      );
      return false;
    }
    return true;
  }

  /// The owner of [id] as a reader now, by the checks every request
  /// makes, or null when there is no owner or their session no longer
  /// stands.
  Future<Principal?> _ownerPrincipal(String id) async {
    final owner = await _ownerOf(id);
    if (owner == null) return null;
    final sub = owner['sub'];
    final account = sub is String ? await db.getUserByAccountKey(sub) : null;
    if (account == null ||
        !account.active ||
        await tokenAppRemoved(owner, db) ||
        await tokenPersonRefusedOnPhone(owner, account, db)) {
      return null;
    }
    // What the account may read now, not the scope of the session that
    // made the Subscription: a widened account hears the more at once
    // (review 5: it heard nothing new until the Subscription was made
    // again). Each socket is narrowed to its own session in [deliver].
    return _readerFrom({'client_id': owner['client_id']}, account);
  }

  /// Whether [owner] is a device's ([deviceOwner]).
  static bool _isDevice(Map<String, dynamic> owner) =>
      owner['device'] is String;

  /// The registration of the device [owner] names while it may still
  /// hear its topic, or null: registered, a device, signing in as itself,
  /// and for [topicUrl] still keeping this server's records
  /// ([keepsRecords]).
  Future<OAuthClient?> _deviceNow(Map<String, dynamic> owner) async {
    final app = await db.getOAuthClient(owner['device'] as String);
    if (app == null || !app.device || !app.signsInAsItself) return null;
    if (owner['topic'] == topicUrl && !keepsRecords(app.systemScopes)) {
      return null;
    }
    return app;
  }

  /// Whether the device session [payload] (its own token, hashed
  /// [tokenHash]) still stands for [owner]: the token not revoked and the
  /// device still allowed its topic ([_deviceNow]).
  Future<bool> _deviceStands(
    Map<String, dynamic> owner,
    Map<String, dynamic> payload,
    String tokenHash,
  ) async =>
      await appSessionNow(payload, tokenHash, db) != null &&
      await _deviceNow(owner) != null;

  /// [account] as a reader with the scopes [claims] carry, narrowed to
  /// what the account may now have ([scopesNow]), as every request is.
  static Principal _readerFrom(Map<String, dynamic> claims, User account) {
    final scope = claims['scope'];
    return Principal(
      userId: account.id,
      username: account.username,
      role: account.role,
      scopes: scopesNow(
        scope is String && scope.isNotEmpty ? scope.split(' ') : null,
        account,
      ),
      patientId: account.patientId,
      clientId: claims['client_id'] as String?,
      personId: account.personId,
      canAddPeople: account.canAddPeople,
    );
  }

  /// Whether [payload], a session's claims, is [owner]'s person on
  /// [owner]'s phone, or [owner]'s device signed in as itself.
  static bool _sameSession(
    Map<String, dynamic> owner,
    Map<String, dynamic> payload,
  ) =>
      _isDevice(owner)
          ? JwtService.isAppToken(payload) && payload['sub'] == owner['device']
          : owner['sub'] == payload['sub'] &&
              owner['client_id'] == payload['client_id'];

  Future<Map<String, dynamic>?> _ownerOf(String id) async =>
      ownerJson(await db.liveOwnerOf(id));

  /// An owner as [FhirAntDb.liveOwnerOf] keeps it, read, or null.
  static Map<String, dynamic>? ownerJson(String? raw) {
    if (raw == null) return null;
    final json = jsonDecode(raw);
    return json is Map<String, dynamic> ? json : null;
  }

  /// [id] when it is stored, active and on one of [topics], or null.
  Future<fhir.Subscription?> _active(String id) async {
    final stored = await db.getResource(fhir.R4ResourceType.Subscription, id);
    if (stored is! fhir.Subscription ||
        !isLive(stored) ||
        stored.status.valueString != 'active') {
      return null;
    }
    return stored;
  }

  Iterable<MapEntry<WebSocketSink, _Binding>> _bindingsOf(String id) => [
        for (final e in _bound.entries)
          if (e.value[id] != null) MapEntry(e.key, e.value[id]!),
      ];

  /// Ends [sink]'s binding to [id], and closes the socket when it has no
  /// binding left. With [only], only when that is still the binding: one
  /// renewed while a send or heartbeat was waiting on the store stays
  /// (review of 2026-12-21).
  Future<void> _closeOne(
    WebSocketSink sink,
    String id,
    int code,
    String reason, {
    _Binding? only,
  }) async {
    final bindings = _bound[sink];
    if (only != null && !identical(bindings?[id], only)) return;
    bindings?.remove(id);
    if (bindings == null || bindings.isEmpty) {
      _bound.remove(sink);
      await _close(sink, code, reason);
    }
  }

  Future<void> _closeAll(String id, int code, String reason) async {
    for (final e in _bindingsOf(id).toList()) {
      await _closeOne(e.key, id, code, reason);
    }
  }

  Future<void> _close(WebSocketSink sink, int code, String reason) async {
    try {
      await sink.close(code, reason);
    } catch (e) {
      FhirantLogging().logError('Live update socket close failed', e);
    }
  }

  void _send(WebSocketSink sink, String id, Map<String, dynamic> bundle) {
    try {
      sink.add(jsonEncode(bundle));
    } catch (e) {
      // A socket that has gone away must not stop the others.
      FhirantLogging().logError('Live update send failed, dropping socket', e);
      _bound[sink]?.remove(id);
      if (_bound[sink]?.isEmpty ?? false) _bound.remove(sink);
    }
  }

  void _dropStaleTokens(DateTime now) =>
      _issued.removeWhere((_, issued) => now.isAfter(issued.expires));

  /// A notification Bundle: Bundle-r4b-notification-full-resource.json's
  /// shape (Backport IG package, example/), with the record when there is
  /// one, and a delete as its request with no resource (payloads.html:
  /// "If a server cannot include the resource contents ... the server
  /// SHALL populate the entry.request and/or entry.response elements").
  ///
  /// [empty] for a device's Subscription: payloads.html (read 2026-12-24,
  /// verbatim), "a server SHALL NOT include references to resources (e.g.,
  /// SubscriptionStatus.notificationEvent.focus ...)" and "notification
  /// bundles SHALL not contain Bundle.entry elements other than the
  /// SubscriptionStatus for the notification".
  Map<String, dynamic> _bundle(
    String base,
    String subscriptionId,
    String topic,
    String type,
    int events, {
    LiveChange? change,
    String? deletedVersion,
    bool empty = false,
  }) {
    final now = _instant(_clock());
    // An id of [A-Za-z0-9\-\.] (R4B StructureDefinition-id), and a
    // urn:uuid fullUrl, as the IG's examples have: the status is made for
    // this message and stored nowhere.
    final statusId = _uuid();
    return {
      'resourceType': 'Bundle',
      'type': 'history',
      'timestamp': now,
      'entry': [
        {
          'fullUrl': 'urn:uuid:$statusId',
          'resource': {
            'resourceType': 'SubscriptionStatus',
            'id': statusId,
            'status': 'active',
            'type': type,
            'eventsSinceSubscriptionStart': '$events',
            if (change != null)
              'notificationEvent': [
                {
                  'eventNumber': '$events',
                  'timestamp': now,
                  'focus': {'reference': '$base${change.key}'},
                },
              ]
            else if (empty)
              'notificationEvent': [
                {'eventNumber': '$events', 'timestamp': now},
              ],
            'subscription': {
              'reference': '${base}Subscription/$subscriptionId',
            },
            'topic': topic,
          },
          'request': {
            'method': 'GET',
            'url': '${base}Subscription/$subscriptionId/\$status',
          },
          'response': {'status': '200'},
        },
        if (change != null)
          {
            'fullUrl': '$base${change.key}',
            if (change.resource != null) 'resource': change.resource,
            'request': {
              'method': switch (_versionOf(change.resource)) {
                null when change.resource == null => 'DELETE',
                '1' => 'POST',
                _ => 'PUT',
              },
              'url': _versionOf(change.resource) == '1'
                  ? change.key.substring(0, change.key.indexOf('/'))
                  : change.key,
            },
            'response': {
              'status': change.resource == null
                  ? '204'
                  : _versionOf(change.resource) == '1'
                      ? '201'
                      : '200',
              if (change.resource == null && deletedVersion != null)
                'etag': 'W/"$deletedVersion"',
            },
          },
      ],
    };
  }

  static String _instant(DateTime at) => at.toUtc().toIso8601String();

  /// [resource]'s version id, or null.
  static String? _versionOf(Map<String, dynamic>? resource) {
    final meta = resource?['meta'];
    return meta is Map ? meta['versionId'] as String? : null;
  }

  /// A random (version 4) UUID, RFC 9562 §5.4.
  static String _uuid() {
    final random = Random.secure();
    final b = [for (var i = 0; i < 16; i++) random.nextInt(256)];
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = [for (final x in b) x.toRadixString(16).padLeft(2, '0')].join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }

  static String _randomToken() {
    final random = Random.secure();
    return base64UrlEncode([for (var i = 0; i < 32; i++) random.nextInt(256)])
        .replaceAll('=', '');
  }
}

class _Issued {
  _Issued({
    required this.subscriptionId,
    required this.payload,
    required this.tokenHash,
    required this.base,
    required this.expires,
  });

  final String subscriptionId;
  final Map<String, dynamic> payload;
  final String tokenHash;
  final String base;
  final DateTime expires;
}

class _Binding {
  _Binding({
    required this.payload,
    required this.tokenHash,
    required this.base,
    required this.expires,
    required this.topic,
  });

  final Map<String, dynamic> payload;
  final String tokenHash;
  final String base;
  final DateTime expires;
  final String topic;
}

/// Where a change stands for a reader confined to a patient's compartment
/// ([LiveUpdates._placeFor]).
enum _Place { inIt, left, never }
