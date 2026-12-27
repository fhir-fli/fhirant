import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/search_reach.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/services/websocket_subscriptions.dart';
import 'package:fhirant_server/src/sync/sync_version.dart'
    show tombstoneMetas, versionAfter;
import 'package:fhirant_server/src/utils/search_parser.dart';
import 'package:http/http.dart' as http;

/// A criteria string split into the type it watches and the search it runs.
typedef ParsedCriteria = ({
  fhir.R4ResourceType resourceType,
  Map<String, List<String>> parameters,
});

/// Evaluates `Subscription` criteria against resources as they are written and
/// delivers notifications.
///
/// R4 subscription.html: criteria "are search strings interpreted identically
/// to REST API queries", so this parses them with the same
/// [SearchParameterParser] the REST endpoint uses and runs them through the
/// same database search. A criteria string that behaves one way as a GET and
/// another way here would be a defect the spec explicitly rules out.
///
/// Matching is done by running the criteria **with `_id` pinned to the resource
/// that just changed**. One resource either comes back or does not, which is
/// exactly the question, and it reuses the search engine rather than
/// reimplementing parameter semantics beside it.
///
/// 🛑 No notification is sent for a delete on an R4 criteria Subscription.
/// That is the spec's rule, not an omission: "there is no notification when
/// a resource is deleted, or when a resource is updated so that it no
/// longer meets the criteria." A Subscription on the live topic
/// ([LiveUpdates]) is the Backport's, whose topic triggers on delete (R4B
/// SubscriptionTopic.resourceTrigger.supportedInteraction, bound to
/// interaction-trigger: create, update, delete), and is told of deletes.
class SubscriptionService {
  /// Creates a service over [db], optionally with an injected [httpClient] so
  /// rest-hook delivery can be tested without a network.
  SubscriptionService(
    this.db, {
    http.Client? httpClient,
    DateTime Function()? clock,
    WebSocketSubscriptions? websockets,
    LiveUpdates? live,
    this.maxConsecutiveFailures = 5,
    this.deliveryTimeout = const Duration(seconds: 10),
    this.maxQueued = 10000,
    this.onChange,
  })  : _http = httpClient ?? http.Client(),
        websockets = websockets ?? WebSocketSubscriptions(),
        live = live ?? LiveUpdates(db),
        _clock = clock ?? DateTime.now;

  /// The database subscriptions are read from and status written back to.
  final FhirAntDb db;
  final http.Client _http;
  final DateTime Function() _clock;

  /// The sockets clients have bound, for the websocket channel.
  final WebSocketSubscriptions websockets;

  /// Live updates: Subscriptions on [LiveUpdates.topics].
  final LiveUpdates live;

  /// Told of every change reported here, at once, with its key
  /// (`Type/id`) and the client_id of who wrote it, when known: the
  /// ground server uploads to the cloud server on it
  /// (sync/records_upload.dart). Never awaited; what it throws is logged.
  void Function(String key, String? writer)? onChange;

  void _told(String key, String? writer) {
    final tell = onChange;
    if (tell == null) return;
    try {
      tell(key, writer);
    } catch (e, stackTrace) {
      FhirantLogging().logError('A change listener failed', e, stackTrace);
    }
  }

  /// Consecutive delivery failures before a subscription is switched `off`.
  ///
  /// 🛑 **This number is fhirant's policy, not a specification rule.** R4
  /// subscription.html delegates it: "The server **may** retry the notification
  /// a fixed number of times", and "If a subscription fails consistently a
  /// server **may** choose set the subscription status to off and stop trying
  /// to send notifications." There is no mandated count, interval or
  /// escalation.
  ///
  /// Five is chosen to ride out a subscriber restarting or a phone changing
  /// network, while stopping a permanently dead endpoint from being dialled on
  /// every single write. Configurable because the right number depends on the
  /// deployment, not on the standard.
  final int maxConsecutiveFailures;

  /// How long one rest-hook delivery may take before it counts as a failure.
  ///
  /// Ten seconds is fhirant's choice, not a specification number: R4
  /// subscription.html sets no delivery deadline. Without one, a subscriber
  /// that accepts the TCP connection and never answers held the delivery
  /// worker for the socket's own timeout, which on a phone can be minutes.
  final Duration deliveryTimeout;

  /// The most changes waiting for the delivery worker. A write that would
  /// queue more than this waits for the worker to take one first, so a burst
  /// (a 20,000-entry transaction, say) is bounded in memory and nothing is
  /// dropped. Ten thousand is a choice; at ~1 KB a resource it is ~10 MB.
  final int maxQueued;

  /// Changes the worker has not evaluated yet, oldest first: a version
  /// written, or a delete ([_Change.resource] null).
  final Queue<_Change> _queue = Queue<_Change>();

  /// The running worker, or null while the queue is empty.
  Future<void>? _worker;

  /// Completed each time the worker takes a change, for back-pressure.
  Completer<void> _taken = Completer<void>();

  /// How many changes are waiting for the worker.
  int get queued => _queue.length;

  /// Where the consecutive-failure count is kept.
  ///
  /// R4 has no element for it: `Subscription.error` is `0..1` free text, "a
  /// record of the LAST error". An extension is the mechanism the standard
  /// provides for server data it does not itself model, and this one is under
  /// our own namespace so it can never be mistaken for an HL7 extension.
  /// It persists in the stored resource on purpose — an in-memory counter
  /// would reset every time the phone backgrounds the server, so a dead
  /// endpoint would never reach the threshold. Defined, with
  /// [compartmentExtensionUrl], in assets/fhir_spec/fhirant-extensions.ndjson
  /// (tool/make_own_extension_definitions.py), so `$validate` and HL7's
  /// validator accept a Subscription this server wrote.
  static const failureCountExtensionUrl =
      'http://fhirfli.dev/fhirant/StructureDefinition/'
      'subscription-consecutive-failures';

  /// Where the compartment the creator's search of the criteria type was
  /// confined to is kept, as a `Patient/[id]` reference.
  ///
  /// R4B subscription.html 2.46.6, Managing Subscriptions and Errors (read
  /// 2026-10-06, verbatim): "The criteria are subject to the same
  /// limitations as the client that created it, such as access to patient
  /// compartments etc."
  /// The criteria used to run against the whole store, so a token confined
  /// to one patient's Observations was pinged whenever ANOTHER patient's
  /// matching Observation was written: a ping carries no payload, but the
  /// criteria are the client's, so the existence of a named patient's named
  /// lab was one subscription away (fhirant REVIEW-2026-10-06 finding 3,
  /// probe P11). Written by [activate] from the creator's principal on
  /// every save, so a client cannot set or clear it; read by [matches].
  static const compartmentExtensionUrl =
      'http://fhirfli.dev/fhirant/StructureDefinition/'
      'subscription-compartment';

  /// Channel types this server delivers to. A subscription asking for anything
  /// else is refused at activation rather than accepted and silently ignored,
  /// so a client is never told a subscription is `active` when nothing will
  /// ever be sent.
  static const supportedChannels = {'rest-hook', 'websocket'};

  /// Splits a criteria string into its resource type and search parameters.
  ///
  /// Returns null when the type is unknown, which the caller reports as the
  /// reason a subscription cannot be activated.
  static ParsedCriteria? parseCriteria(String criteria) {
    final trimmed = criteria.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    final split = trimmed.indexOf('?');
    final typeName = split == -1 ? trimmed : trimmed.substring(0, split);
    final query = split == -1 ? '' : trimmed.substring(split + 1);

    final resourceType = fhir.R4ResourceType.fromString(typeName);
    if (resourceType == null) {
      return null;
    }

    // Parsed as a URI so repeated keys survive: splitQueryString keeps only
    // the last value, and a repeated parameter is an AND join.
    final raw = query.isEmpty
        ? <String, List<String>>{}
        : Uri(query: query).queryParametersAll;
    final parsed = SearchParameterParser.parseQueryParameters(raw);
    final parameters = (parsed.searchParams) ?? {};
    return (resourceType: resourceType, parameters: parameters);
  }

  /// Whether [changed] satisfies [subscription]'s criteria.
  Future<bool> matches(
    fhir.Subscription subscription,
    fhir.Resource changed,
  ) async {
    final id = changed.id?.valueString;
    if (id == null || id.isEmpty) {
      return false;
    }
    final criteria = parseCriteria(subscription.criteria.valueString ?? '');
    if (criteria == null) {
      return false;
    }
    if (criteria.resourceType != changed.resourceType) {
      return false;
    }
    // Inside the creator's compartment when its search of this type was
    // confined ([compartmentExtensionUrl]): the same search the creator
    // could run, no wider.
    final hits = await db.search(
      resourceType: criteria.resourceType,
      searchParameters: {
        ...criteria.parameters,
        '_id': [id],
      },
      compartment: compartmentOf(subscription),
    );
    return hits.isNotEmpty;
  }

  /// The compartment [subscription]'s criteria run inside, or null.
  static CompartmentScope? compartmentOf(fhir.Subscription subscription) {
    for (final extension in subscription.extension_ ?? <fhir.FhirExtension>[]) {
      if (extension.url.valueString != compartmentExtensionUrl) continue;
      final reference = extension.valueX;
      final value =
          reference is fhir.Reference ? reference.reference?.valueString : null;
      if (value == null) return null;
      final slash = value.indexOf('/');
      if (slash <= 0) return null;
      return CompartmentScope(
        value.substring(0, slash),
        value.substring(slash + 1),
      );
    }
    return null;
  }

  /// [subscription] carrying [scope] under [compartmentExtensionUrl], or
  /// with that extension removed when [scope] is null. The server's
  /// statement, never the client's: whatever the client sent there goes.
  static fhir.Subscription _withCompartment(
    fhir.Subscription subscription,
    CompartmentScope? scope,
  ) {
    final others = (subscription.extension_ ?? <fhir.FhirExtension>[])
        .where((e) => e.url.valueString != compartmentExtensionUrl)
        .toList();
    return subscription.copyWith(
      extension_: [
        ...others,
        if (scope != null)
          fhir.FhirExtension(
            url: fhir.FhirUri(compartmentExtensionUrl),
            valueX: fhir.Reference(
              reference: fhir.FhirString('${scope.type}/${scope.id}'),
            ),
          ),
      ],
    );
  }

  /// Decides whether the server can honour [subscription], and writes the
  /// resulting status back.
  ///
  /// R4 subscription.html: the client creates a subscription as `requested`,
  /// and the server moves it to `active` once it has validated that it can
  /// process it. A subscription it cannot process becomes `error` with the
  /// reason in `Subscription.error`, so the client is never told a
  /// subscription is live when nothing will ever be delivered.
  ///
  /// [principal] is the caller writing the subscription. When its search of
  /// the criteria type is confined to a patient compartment, the stored
  /// subscription carries that compartment ([compartmentExtensionUrl]) and
  /// [matches] runs the criteria inside it; otherwise any such extension the
  /// client sent is removed. Null (dev mode, a handler test) confines
  /// nothing.
  /// Any failure count the client sent ([failureCountExtensionUrl]) is
  /// removed too: the count is what this server saw.
  Future<fhir.Subscription> activate(
    fhir.Subscription original, {
    Principal? principal,
  }) async {
    if (LiveUpdates.isLive(original)) return _activateLive(original, principal);
    final criteria = parseCriteria(original.criteria.valueString ?? '');
    // Both extensions are the server's statement, never the client's: the
    // compartment is set from the caller, and the failure count starts from
    // none (a client-sent 4 meant off at the first failed delivery).
    final subscription = _withFailureCount(
      _withCompartment(
        original,
        criteria == null
            ? null
            : principal?.compartmentFor(criteria.resourceType.toString(), 's'),
      ),
      0,
    );
    final status = subscription.status.valueString;
    if (status == 'off') {
      return subscription;
    }

    if (criteria == null) {
      return _withStatus(
        subscription,
        'error',
        'criteria is not a search on a known resource type: '
            '${subscription.criteria.valueString}',
      );
    }

    // "The criteria are subject to the same limitations as the client that
    // created it" (R4B subscription.html 2.46.6, read whole 2026-10-17): a
    // chain or `_has` in them reads other types (security.html 6.1.0.5.1;
    // REVIEW-2026-10-17 finding 6), so the creator must be able to search
    // those. A Subscription that may not run is kept in `error`, as an
    // unknown criteria type is.
    // The type watched is searched too: it used to go unchecked, so any
    // caller who could create a Subscription was told whenever a record of
    // a type it may not search changed, the access log among them
    // ([Principal.mayReadAuditLog]; 2026-12-19).
    final watched = criteria.resourceType.toString();
    if (principal != null && !principal.may(watched, 's')) {
      return _withStatus(
        subscription,
        'error',
        'The criteria watch $watched, which this token may not search.',
      );
    }
    final unreachable = unsearchableTypesReachedBy(
      principal,
      db,
      watched,
      criteria.parameters,
    );
    if (unreachable.isNotEmpty) {
      return _withStatus(
        subscription,
        'error',
        unsearchableTypesMessage(unreachable),
      );
    }

    final channelType = subscription.channel.type.valueString;
    if (!supportedChannels.contains(channelType)) {
      return _withStatus(
        subscription,
        'error',
        'channel.type "$channelType" is not supported by this server; '
            'supported: ${supportedChannels.join(", ")}',
      );
    }

    // A websocket subscription needs no endpoint: the client dials the server
    // and binds by id, so there is nothing for the server to connect out to.
    final endpoint = subscription.channel.endpoint?.valueString;
    if (channelType == 'rest-hook' &&
        (endpoint == null || Uri.tryParse(endpoint) == null)) {
      return _withStatus(
        subscription,
        'error',
        'a rest-hook channel needs channel.endpoint to be a URL',
      );
    }

    final outbound = channelType == 'rest-hook'
        ? _outboundProblem(subscription, endpoint!)
        : null;
    if (outbound != null) {
      return _withStatus(subscription, 'error', outbound);
    }

    if (_hasEnded(subscription)) {
      return _withStatus(subscription, 'off', null);
    }

    return _withStatus(subscription, 'active', null);
  }

  /// [subscription], on the live topic, made `active` with this server's
  /// heartbeat and its writer recorded as its owner, or `error` with why
  /// it cannot be honoured. The R4 extensions ([compartmentExtensionUrl],
  /// [failureCountExtensionUrl]) are the criteria channel's and are
  /// removed: what a live Subscription's owner may read is checked at
  /// each event ([LiveUpdates.deliver]).
  Future<fhir.Subscription> _activateLive(
    fhir.Subscription original,
    Principal? principal,
  ) async {
    final subscription = LiveUpdates.withHeartbeat(
      original.copyWith(
        extension_: original.extension_
            ?.where(
              (e) =>
                  e.url.valueString != compartmentExtensionUrl &&
                  e.url.valueString != failureCountExtensionUrl,
            )
            .toList(),
      ),
    );
    if (subscription.status.valueString == 'off') return subscription;
    final problem = LiveUpdates.problemWith(
      subscription,
      byDevice: principal != null && principal.userId < 0,
    );
    if (problem != null) return _withStatus(subscription, 'error', problem);
    if (_hasEnded(subscription)) {
      return _withStatus(subscription, 'off', null);
    }
    return _withStatus(subscription, 'active', null);
  }

  /// Queues [changed] for evaluation and delivery, and returns.
  ///
  /// The write that calls this has already been committed; it is answered
  /// without waiting for any subscriber. One worker takes the queue in order,
  /// so a subscription sees changes in the order they were written, and a
  /// dead endpoint costs the worker at most [deliveryTimeout] per delivery
  /// rather than holding the request. Before 2026-09-08 every POST and PUT
  /// waited for each rest-hook to answer, with no deadline
  /// (REVIEW-2026-09-06 finding 37).
  ///
  /// Only waits when [maxQueued] changes are already queued, and then only
  /// until the worker takes one. Never throws.
  ///
  /// [newest] false for a version a later write in the same Bundle
  /// replaced: live Subscriptions hear of the record once, at its newest.
  ///
  /// [writtenBy] is who wrote it: for a live Subscription now saved, its
  /// owner when it has none ([LiveUpdates.recordOwner]), recorded before
  /// this returns so the owner can ask for a token at once.
  Future<void> onResourceChanged(
    fhir.Resource changed, {
    bool newest = true,
    Principal? writtenBy,
  }) async {
    final id = changed.id?.valueString;
    if (changed is fhir.Subscription &&
        id != null &&
        changed.status.valueString == 'active' &&
        LiveUpdates.isLive(changed)) {
      try {
        await live.recordOwner(
          id,
          writtenBy,
          topic: LiveUpdates.topicOf(changed)!,
        );
      } catch (e, stackTrace) {
        FhirantLogging().logError(
          'Recording a live Subscription owner failed',
          e,
          stackTrace,
        );
      }
    }
    final key = _keyOf(changed);
    _told(key, writtenBy?.clientId);
    await _enqueue(
      (
        resource: changed,
        key: key,
        newest: newest,
        deletedVersion: null,
        writer: writtenBy?.clientId,
      ),
    );
  }

  /// Queues the delete of [resourceType]/[id], for live Subscriptions
  /// alone ([LiveUpdates]), and returns; waits as [onResourceChanged]
  /// does. Never throws.
  ///
  /// A deleted Subscription's live owner and count are forgotten before
  /// this returns ([subscriptionDeleted]).
  ///
  /// The delete's own version id goes with it, read now, before the queue:
  /// by the time the queue reaches it the record may be made again
  /// ([LiveUpdates.deliver]'s `deletedVersion`). The newest delete in its
  /// history is this one, or one after it that is heard of too.
  ///
  /// [writtenBy] is who deleted it, as for [onResourceChanged].
  Future<void> onResourceDeleted(
    String resourceType,
    String id, {
    Principal? writtenBy,
  }) async {
    if (resourceType == 'Subscription') await subscriptionDeleted(id);
    final key = '$resourceType/$id';
    _told(key, writtenBy?.clientId);
    String? deletedVersion;
    try {
      final deletes = (await tombstoneMetas(db, [key]))[key]?.keys ?? const [];
      for (final v in deletes) {
        if (deletedVersion == null || versionAfter(v, deletedVersion)) {
          deletedVersion = v;
        }
      }
    } catch (e, stackTrace) {
      FhirantLogging()
          .logError('Reading a delete version failed', e, stackTrace);
    }
    await _enqueue(
      (
        resource: null,
        key: key,
        newest: true,
        deletedVersion: deletedVersion,
        writer: writtenBy?.clientId,
      ),
    );
  }

  /// Forgets the deleted Subscription [id]'s live owner and count, and
  /// closes its sockets ([LiveUpdates.forget]), at once, not by the queue:
  /// a write that makes it again, next in the same batch or the next
  /// request, records its new owner only after this (review 4: in a
  /// batch the old owner stayed). Never throws.
  Future<void> subscriptionDeleted(String id) async {
    try {
      await live.forget(id);
    } catch (e, stackTrace) {
      FhirantLogging().logError(
        'Forgetting a live Subscription failed',
        e,
        stackTrace,
      );
    }
  }

  Future<void> _enqueue(_Change change) async {
    while (_queue.length >= maxQueued) {
      await _taken.future;
    }
    _queue.add(change);
    _worker ??= _run();
  }

  static String _keyOf(fhir.Resource resource) =>
      '${resource.resourceType}/${resource.id?.valueString ?? ''}';

  /// Completes when every queued change has been evaluated and delivered.
  /// For tests and for an orderly stop; a write never waits on it.
  Future<void> drain() => _worker ?? Future<void>.value();

  Future<void> _run() async {
    try {
      while (_queue.isNotEmpty) {
        final changed = _queue.removeFirst();
        final taken = _taken;
        _taken = Completer<void>();
        taken.complete();
        await _evaluate(changed);
      }
    } finally {
      _worker = null;
    }
  }

  /// Delivers [changed] to every active subscription whose criteria it meets.
  ///
  /// Never throws: a subscriber that is unreachable must not stop the worker.
  /// A delivery failure is recorded on the subscription itself, which is what
  /// `Subscription.error` is for.
  Future<void> _evaluate(_Change change) async {
    final changed = change.resource;
    try {
      // `error` is deliverable, not terminal. R4 subscription.html: "The
      // server may retry the notification a fixed number of times", and "If
      // the notification succeeds, the server should update the status to
      // active again" — neither is reachable if a subscription in `error` is
      // never dialled again. Only `off` (given up) and `requested` (not yet
      // accepted by the server) are excluded.
      final stored = await db.search(
        resourceType: fhir.R4ResourceType.Subscription,
        searchParameters: {
          // One element, comma-separated: this is an OR. Separate elements
          // would be an AND (R4 3.1.1.4.17), and no Subscription is both
          // active and error at once, so the sweep would find nothing.
          'status': ['active,error'],
        },
      );
      for (final resource in stored.whereType<fhir.Subscription>()) {
        if (_hasEnded(resource)) {
          await db.saveResource(_withStatus(resource, 'off', null));
          continue;
        }
        if (LiveUpdates.isLive(resource)) {
          if (resource.status.valueString != 'active' || !change.newest) {
            continue;
          }
          await live.deliver(
            resource,
            (key: change.key, resource: changed?.toJson()),
            deletedVersion: change.deletedVersion,
            writer: change.writer,
          );
          continue;
        }
        if (changed == null || !await matches(resource, changed)) {
          continue;
        }
        await _deliver(resource, changed);
      }
    } catch (e, stack) {
      // A failure here means notifications were missed, never that the write
      // failed. Logged rather than swallowed silently.
      FhirantLogging().logError('Subscription evaluation failed', e, stack);
    }
  }

  /// Switches off every subscription whose `Subscription.end` has passed.
  ///
  /// R4 defines `end` as "the time for the server to turn the subscription
  /// off", which is an instruction to the server, not merely a filter to apply
  /// when convenient. Delivery already respects it: [onResourceChanged] checks
  /// before it matches, so an expired subscription never receives a
  /// notification. What this fixes is the STORED STATUS, which otherwise stays
  /// `active` until some unrelated write happens to trigger an evaluation. On
  /// a quiet server a client reading the resource would be told `active`
  /// indefinitely about a subscription that is finished.
  ///
  /// Returns how many were switched off.
  Future<int> sweepExpired() async {
    var switchedOff = 0;
    try {
      final stored = await db.search(
        resourceType: fhir.R4ResourceType.Subscription,
        searchParameters: {
          // One element, comma-separated: this is an OR. Separate elements
          // would be an AND (R4 3.1.1.4.17), and no Subscription is both
          // active and error at once, so the sweep would find nothing.
          'status': ['active,error'],
        },
      );
      for (final subscription in stored.whereType<fhir.Subscription>()) {
        if (!_hasEnded(subscription)) {
          continue;
        }
        await db.saveResource(_withStatus(subscription, 'off', null));
        switchedOff++;
      }
    } catch (e, stack) {
      FhirantLogging().logError('Subscription sweep failed', e, stack);
    }
    return switchedOff;
  }

  /// Sends one notification, and records the outcome on the subscription.
  Future<void> _deliver(
    fhir.Subscription subscription,
    fhir.Resource changed,
  ) async {
    if (subscription.channel.type.valueString == 'websocket') {
      // The whole websocket protocol is `ping :id`. No payload travels over the
      // socket; the client re-runs its own criteria to find what changed. A
      // subscription nobody is bound to is not a failure — the client may
      // reconnect, and the spec has no queued websocket notification — so this
      // never marks the subscription in error.
      websockets.ping(subscription.id?.valueString ?? '');
      return;
    }

    final endpoint = subscription.channel.endpoint?.valueString;
    if (endpoint == null) {
      return;
    }
    final payload = subscription.channel.payload?.valueString;
    final headers = _headers(subscription);

    try {
      final http.Response response;
      if (payload == null || payload.isEmpty) {
        // "the server POSTs an empty body to the endpoint", and the client
        // then re-runs its own criteria to find what changed.
        response = await _http
            .post(Uri.parse(endpoint), headers: headers)
            .timeout(deliveryTimeout);
      } else {
        // "the server forwards a copy of any matching resource ... as an
        // Update operation using the nominated URL as the service base".
        final type = changed.resourceType.toString();
        final id = changed.id?.valueString ?? '';
        response = await _http
            .put(
              Uri.parse('${endpoint.replaceAll(RegExp(r"/+$"), "")}/$type/$id'),
              headers: {...headers, 'Content-Type': payload},
              body: changed.toJsonString(),
            )
            .timeout(deliveryTimeout);
      }

      if (response.statusCode >= 200 && response.statusCode < 300) {
        await _recordSuccess(subscription);
        return;
      }
      await _recordFailure(
        subscription,
        'delivery to $endpoint returned ${response.statusCode}',
      );
    } on TimeoutException {
      await _recordFailure(
        subscription,
        'delivery to $endpoint did not answer within '
        '${deliveryTimeout.inSeconds} s',
      );
    } catch (e) {
      await _recordFailure(subscription, 'delivery to $endpoint failed: $e');
    }
  }

  /// "If the notification succeeds, the server should update the status to
  /// active again." The failure count goes back to zero with it, so five
  /// failures spread over a year never add up to a shutdown.
  Future<void> _recordSuccess(fhir.Subscription subscription) async {
    if (subscription.error == null && _failureCount(subscription) == 0) {
      return;
    }
    await db.saveResource(
      _withFailureCount(_withStatus(subscription, 'active', null), 0),
    );
  }

  /// "If the notification fails, the server should set the status to error and
  /// mark the error in the resource", and after
  /// [maxConsecutiveFailures] of them this server stops trying.
  Future<void> _recordFailure(
    fhir.Subscription subscription,
    String message,
  ) async {
    final failures = _failureCount(subscription) + 1;
    final givenUp = failures >= maxConsecutiveFailures;
    final withStatus = _withStatus(
      subscription,
      givenUp ? 'off' : 'error',
      givenUp
          ? '$message (switched off after $failures consecutive failures)'
          : message,
    );
    await db.saveResource(_withFailureCount(withStatus, failures));
  }

  int _failureCount(fhir.Subscription subscription) {
    for (final extension in subscription.extension_ ?? <fhir.FhirExtension>[]) {
      if (extension.url.valueString == failureCountExtensionUrl) {
        return (extension.valueX as fhir.FhirInteger?)?.valueInt ?? 0;
      }
    }
    return 0;
  }

  fhir.Subscription _withFailureCount(
    fhir.Subscription subscription,
    int failures,
  ) {
    final others = (subscription.extension_ ?? <fhir.FhirExtension>[])
        .where((e) => e.url.valueString != failureCountExtensionUrl)
        .toList();
    return subscription.copyWith(
      extension_: [
        ...others,
        if (failures > 0)
          fhir.FhirExtension(
            url: fhir.FhirUri(failureCountExtensionUrl),
            valueX: fhir.FhirInteger(failures),
          ),
      ],
    );
  }

  /// The longest line, in bytes, a delivery may send: the request line, or
  /// one header field line. OWASP ASVS 5.0.0 V4.2.5 (read 2026-10-21): a
  /// server that "builds and sends requests" avoids "URIs ... or HTTP
  /// request header fields ... which are too long to be accepted by the
  /// receiving component". 8190 is Apache httpd 2.4's default for both,
  /// "LimitRequestFieldSize 8190" and "LimitRequestLine 8190" (core.html,
  /// read 2026-10-21); nginx's default "large_client_header_buffers 4 8k"
  /// refuses either past one 8k buffer (ngx_http_core_module.html).
  static const int maxOutboundLine = 8190;

  /// Why a rest-hook delivery of [subscription] to [endpoint] could not be
  /// sent as asked, or null. dart:io refuses a header with CR or LF at
  /// every send (tool/review_2026-10-17/outbound_crlf_probe.tsv); a line
  /// over [maxOutboundLine] would go out and be refused by the receiver.
  String? _outboundProblem(fhir.Subscription subscription, String endpoint) {
    for (final MapEntry(key: name, :value) in _headers(subscription).entries) {
      if ('$name$value'.contains(RegExp('[\r\n]'))) {
        return 'channel.header "$name" contains a line break';
      }
      final line = utf8.encode(name).length + 2 + utf8.encode(value).length;
      if (line > maxOutboundLine) {
        return 'channel.header "$name" is $line bytes as sent; a receiver '
            'may refuse a header line over $maxOutboundLine';
      }
    }
    // The request line: "POST <target> HTTP/1.1", or with a payload
    // "PUT <endpoint>/<type>/<id> HTTP/1.1" for the longest type and a
    // 64-character id (R4B datatypes.html, id: "Any combination of upper-
    // or lower-case ASCII letters ..., numerals ..., '-' and '.', with a
    // length limit of 64 characters").
    final payload = subscription.channel.payload?.valueString;
    final hasPayload = payload != null && payload.isNotEmpty;
    final target = _requestTarget(
      Uri.parse(
        hasPayload
            ? '${endpoint.replaceAll(RegExp(r"/+$"), "")}/'
                '${_longestTypeName()}/${'i' * 64}'
            : endpoint,
      ),
    );
    final line =
        (hasPayload ? 'PUT ' : 'POST ').length + target + ' HTTP/1.1'.length;
    if (line > maxOutboundLine) {
      return 'channel.endpoint makes a $line-byte request line; a receiver '
          'may refuse one over $maxOutboundLine';
    }
    return null;
  }

  /// The bytes of [uri]'s request target in origin form (RFC 9112 3.2.1):
  /// the path, "/" when empty, and the query.
  static int _requestTarget(Uri uri) {
    final path = uri.path.isEmpty ? '/' : uri.path;
    return utf8.encode(path).length +
        (uri.hasQuery ? 1 + utf8.encode(uri.query).length : 0);
  }

  static String _longestTypeName() => fhir.R4ResourceType.values
      .map((t) => t.toString())
      .reduce((a, b) => a.length >= b.length ? a : b);

  /// The extra headers a subscription asks to be sent.
  ///
  /// `channel.header` is `0..*` of "additional headers / information to send as
  /// part of the notification", written as a single string per header. Split on
  /// the FIRST colon, because a value may contain one.
  Map<String, String> _headers(fhir.Subscription subscription) {
    final headers = <String, String>{};
    for (final entry in subscription.channel.header ?? <fhir.FhirString>[]) {
      final raw = entry.valueString;
      if (raw == null) {
        continue;
      }
      final colon = raw.indexOf(':');
      if (colon <= 0) {
        continue;
      }
      headers[raw.substring(0, colon).trim()] = raw.substring(colon + 1).trim();
    }
    return headers;
  }

  /// Whether `Subscription.end`, "the time for the server to turn the
  /// subscription off", has passed.
  bool _hasEnded(fhir.Subscription subscription) {
    final end = subscription.end?.valueDateTime;
    return end != null && !end.isAfter(_clock());
  }

  fhir.Subscription _withStatus(
    fhir.Subscription subscription,
    String status,
    String? error,
  ) {
    return subscription.copyWith(
      status: fhir.SubscriptionStatusCodes(status),
      error: error?.toFhirString,
    );
  }
}

/// One change queued for the worker: the version written, or the delete of
/// [key] ([resource] null); [newest] false for a version a later write in
/// the same Bundle replaced.
typedef _Change = ({
  fhir.Resource? resource,
  String key,
  bool newest,
  String? deletedVersion,
  String? writer,
});
