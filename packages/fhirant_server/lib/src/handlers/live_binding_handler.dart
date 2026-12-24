import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/live/live_updates.dart';
import 'package:fhirant_server/src/utils/search_page.dart';
import 'package:fhirant_server/src/utils/stored_resource.dart';
import 'package:fhirant_server/src/utils/token_hasher.dart';
import 'package:shelf/shelf.dart';

/// `[base]/Subscription/[id]/$get-ws-binding-token`: a token to bind a
/// websocket to the live Subscription [id] (Subscriptions R5 Backport STU
/// 1.1.0, OperationDefinition backport-subscription-get-ws-binding-token:
/// out `token`, `expiration`, `subscription`, `websocket-url`; it affects
/// no state, so GET and POST both answer).
///
/// The caller must read the Subscription, as any read does, and be its
/// owner on the phone it was made on ([LiveUpdates.issue]). A device
/// signed in as itself holds no scope on Subscription
/// (request_authorization.dart, mayWatchAsDevice): it is asked only to be
/// the owner, and a Subscription it does not own, or that is not stored,
/// is refused alike, so it learns nothing of others'. The instance
/// form only: the type form, which "may either return a token for all
/// Subscriptions available to the caller ... or fail the request", fails
/// here (the route is not registered), so a token always names one
/// Subscription.
Future<Response> liveBindingTokenHandler(
  Request request,
  String id,
  FhirAntDb db,
  LiveUpdates live,
) async {
  final principal = Principal.of(request);
  final authUser = request.context['auth_user'];
  final header = request.headers['authorization'];
  if (principal == null ||
      authUser is! Map<String, dynamic> ||
      header == null ||
      !header.startsWith('Bearer ')) {
    return forbidden('A binding token is given to a signed-in person only.');
  }
  final fhir.Subscription subscription;
  if (principal.userId < 0 && !principal.may('Subscription', 'r')) {
    // Whether it is this device's comes first, so a Subscription of
    // another's, active or not, is refused as one not stored is.
    final stored = await db.getResource(fhir.R4ResourceType.Subscription, id);
    final owner = stored is fhir.Subscription
        ? LiveUpdates.ownerJson(await db.liveOwnerOf(id))
        : null;
    if (stored is! fhir.Subscription ||
        owner == null ||
        owner['device'] != principal.clientId) {
      return forbidden('Only the device that made this Subscription may bind '
          'to it.');
    }
    subscription = stored;
  } else {
    final lookup = await lookupStoredFor(
      principal,
      db,
      'Subscription',
      id,
      permission: 'r',
    );
    if (lookup is! StoredFound) return lookupRefusal(lookup);
    subscription = lookup.resource as fhir.Subscription;
  }
  if (!LiveUpdates.isLive(subscription) ||
      subscription.status.valueString != 'active') {
    return outcomeResponse(
      422,
      'business-rule',
      'Subscription/$id is not an active Subscription on '
          '${LiveUpdates.topics.join(' or ')}.',
    );
  }
  final requested = request.requestedUri;
  final origin = baseUrlOf(requested);
  final issued = await live.issue(
    subscriptionId: id,
    principal: principal,
    payload: authUser,
    tokenHash: TokenHasher.hash(header.substring('Bearer '.length)),
    base: '$origin/',
    websocketUrl: '${requested.scheme == 'https' ? 'wss' : 'ws'}'
        '${origin.substring(requested.scheme.length)}/ws',
  );
  final parameters = issued.parameters;
  if (parameters == null) return forbidden(issued.refused!);
  return Response.ok(
    jsonEncode(parameters),
    headers: {'Content-Type': 'application/fhir+json'},
  );
}

/// `[base]/Subscription/[id]/$status` for a Subscription on the live topic.
/// OperationDefinition-backport-subscription-status.json, parameter
/// `return` (package hl7.fhir.uv.subscriptions-backport.r4#1.1.0, read
/// 2026-12-21, verbatim): "The operation returns a bundle containing one or
/// more subscription status resources, one per Subscription being queried.
/// The Bundle type is \"searchset\"." Each notification's status entry
/// names this request; the same package's
/// CapabilityStatement-backport-subscription-server lists it as SHALL, and
/// errors.html (read 2026-12-21, verbatim) says a server "SHALL ...
/// Continue to respond to $status requests". Whoever may read the
/// Subscription may ask. The instance form only, as for the binding token.
Future<Response> liveStatusHandler(
  Request request,
  String id,
  FhirAntDb db,
) async {
  final lookup = await lookupStoredFor(
    Principal.of(request),
    db,
    'Subscription',
    id,
    permission: 'r',
  );
  if (lookup is! StoredFound) return lookupRefusal(lookup);
  final subscription = lookup.resource as fhir.Subscription;
  if (!LiveUpdates.isLive(subscription)) {
    return outcomeResponse(
      422,
      'business-rule',
      'Subscription/$id is not on a topic; \$status answers for topic '
          'Subscriptions only.',
    );
  }
  final base = '${baseUrlOf(request.requestedUri)}/';
  return Response.ok(
    jsonEncode({
      'resourceType': 'Bundle',
      'type': 'searchset',
      'total': 1,
      'entry': [
        {
          'resource': {
            'resourceType': 'SubscriptionStatus',
            'status': subscription.status.valueString,
            'type': 'query-status',
            'eventsSinceSubscriptionStart': '${await db.liveEventsOf(id)}',
            'subscription': {'reference': '${base}Subscription/$id'},
            'topic': LiveUpdates.topicOf(subscription),
            if (subscription.error?.valueString != null)
              'error': [
                {'text': subscription.error!.valueString},
              ],
          },
          'search': {'mode': 'match'},
        },
      ],
    }),
    headers: {'Content-Type': 'application/fhir+json'},
  );
}
