/// A device sending its own log to this server: IHE Record Audit Event
/// [ITI-20], FHIR Feed (IHE ITI Supplement "Add RESTful ATNA (Query and
/// Feed)", Rev. 3.6, 2025-11-25, Trial Implementation, PDF read
/// 2026-12-06). A phone keeps a log of who opened what on it; without this
/// the log stays on the phone, and a lost phone takes it along.
///
/// The phone is the Secure Application and this server the Audit Record
/// Repository. The phone posts one AuditEvent (ITI TF-2 3.20.4.2, a FHIR
/// create) or a batch Bundle of them (3.20.4.4, "Bundle.entry.request.method
/// shall be POST"). Both arrive through the ordinary routes; what makes them
/// the feed is the rules here:
///
/// - **Only a device adds, and only to its own log.** IHE ATNA (ITI TF-1
///   9.1.1.2, Rev. 20.0) says a Secure Application "shall: Use the
///   Authenticate Node transaction for all network connections". IHE IUA
///   (Rev. 2.5, 2026-06-18, read 2026-12-06) adds the "STX: HTTPS IUA"
///   option to it: server-side TLS, and "the IUA Profile to authenticate the
///   client application to the server"; the server "shall reject connections
///   that do not carry a valid IUA token". So the device is the OAuth client
///   its token was issued to (`client_id`, RFC 9068 §2.2). Each phone is
///   registered as an app of its own, its device id as its client_id, and an
///   administrator decides which are registered (IUA 34.5: "The
///   Authorization Server will have an administratively-managed list of
///   approved client_ids"); a removed one's tokens stop working
///   (`tokenAppRemoved`). An entry is kept only when the device it names as
///   its `source.observer` is that client: a phone reports its own log and
///   nobody else's.
/// - **One app may pass on other devices' logs.** The server on the ground
///   holds its phones' logs and sends them on to the cloud server: an
///   Audit Record Forwarder. The same Supplement (PDF read 2026-12-08),
///   3.20.4.2.1, trigger 2: "An Audit Record Forwarder determines that a
///   received AuditEvent Resource should be sent to another Audit Record
///   Repository"; 3.20.4.2.4: it "shall: apply filtering rules ... forward
///   all AuditEvent Resources that match filters to their configured
///   destinations". An app an administrator registered as one
///   ([Principal.forwardsAuditTo]) may send entries naming any device but
///   this server itself, so it cannot write this server's own log.
/// - **Only adds.** Update, patch, delete and the meta operations stay
///   refused to every client ([authorizeRequest]); a copy once sent is
///   never changed.
/// - **Validated.** ITI TF-2 3.20.4.4.3: "the Audit Record Repository shall
///   validate Resources included in it" (3.20.4.2.3 the same for one
///   resource); [auditEventInvalid].
/// - **Recorded.** The server writes its own AuditEvent for each one it is
///   sent, as for any other create (audit_middleware.dart).
///
/// Failures are the sender's to handle: "it is up to the client to decide
/// what to do with failures" (3.20.4.3.3). A phone that never hears the
/// answer sends again, and the server then holds two copies.
library;

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_validation/fhir_r4_validation.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/utils/db_resource_cache.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:shelf/shelf.dart';

/// R4B Identifier.value (comment, `hl7.fhir.r4b.core#4.3.0`): "If the value
/// is a full URI, then the system SHALL be urn:ietf:rfc:3986." A device id
/// is a `urn:uuid:`.
const deviceIdSystem = 'urn:ietf:rfc:3986';

/// Why a caller that is not a device may not add an AuditEvent.
const auditFeedNoDevice =
    'Only a device signed in as a registered app may add AuditEvents, and '
    'only its own log (IHE ITI-20 FHIR Feed). Everything else in the audit '
    'trail is written by this server.';

/// Why [principal] may not add [event], or null when it may: the device the
/// event names as its source must be the app [principal] signed in through.
String? auditFeedRefusal(Principal principal, fhir.AuditEvent event) {
  final device = principal.clientId;
  if (device == null) return auditFeedNoDevice;
  final named = event.source.observer.identifier;
  final receiver = principal.forwardsAuditTo;
  if (receiver != null) {
    final value = named?.value?.valueString;
    if (named?.system?.valueString != deviceIdSystem ||
        value == null ||
        value.isEmpty) {
      return 'An AuditEvent passed on must name the device it came from: '
          'source.observer.identifier with system "$deviceIdSystem".';
    }
    // RFC 4122 §3: the hex digits of a UUID are "case insensitive on
    // input", so URN:UUID:ABC… names the same device as urn:uuid:abc….
    if (value.toLowerCase() == receiver.toLowerCase()) {
      return 'An AuditEvent passed on may not name this server '
          '("$receiver"): only this server writes its own log.';
    }
    return null;
  }
  if (named?.system?.valueString != deviceIdSystem ||
      named?.value?.valueString != device) {
    return 'An AuditEvent sent by device "$device" must name that device as '
        'its source: source.observer.identifier with system '
        '"$deviceIdSystem" and value "$device". A device sends only its own '
        "log; a server passing on its phones' logs must be registered here "
        'with audit_forwarder.';
  }
  return null;
}

/// The refusal of [event] when it is not a valid AuditEvent, or null when
/// it is: validated against the base AuditEvent definition this server
/// holds, as `$validate` does with no profile. A 400 OperationOutcome with
/// the validator's issues when it is invalid; a 422 when the definitions it
/// needs are not loaded, as the requirement is to validate and that could
/// not be done.
Future<Response?> auditEventInvalid(
  FhirAntDb? db,
  fhir.AuditEvent event,
) async {
  final ValidationResults results;
  try {
    results = await const FhirValidationEngine().validateFhirMap(
      structureToValidate: event.toJson(),
      resourceCache: db == null ? null : DbResourceCache(db),
    );
  } on Exception catch (e) {
    return outcome(
      422,
      fhir.IssueType.notSupported,
      'The AuditEvent could not be validated: $e',
    );
  }
  final notPerformed = results.results.where(
    (r) => r.diagnostics.startsWith('No StructureDefinition found for'),
  );
  if (notPerformed.isNotEmpty) {
    return outcome(
      422,
      fhir.IssueType.notSupported,
      'The AuditEvent could not be validated: '
      '${notPerformed.first.diagnostics}.',
    );
  }
  if (!results.hasErrors) return null;
  return Response(
    400,
    body: results.toOperationOutcome().toJsonString(),
    headers: {'Content-Type': 'application/fhir+json'},
  );
}
