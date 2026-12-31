import 'dart:async';
import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/audit_feed.dart';
import 'package:fhirant_server/src/auth/own_staff_read.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/search_reach.dart';
import 'package:fhirant_server/src/handlers/history_handler.dart'
    show resourceHistoryHandler;
import 'package:fhirant_server/src/handlers/resource_handler.dart'
    show
        ConditionalUpdateRefused,
        SearchRefused,
        resolveConditionalUpdate,
        typeSearch,
        valueSetIssue;
import 'package:fhirant_server/src/services/file_scanner.dart';
import 'package:fhirant_server/src/services/subscription_service.dart';
import 'package:fhirant_server/src/sync/sync_version.dart';
import 'package:fhirant_server/src/utils/fhir_id.dart';
import 'package:fhirant_server/src/utils/file_refusal.dart';
import 'package:fhirant_server/src/utils/http_headers.dart';
import 'package:fhirant_server/src/utils/json_patch.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:fhirant_server/src/utils/patch_narrative.dart';
import 'package:fhirant_server/src/utils/patient_scope.dart';
import 'package:fhirant_server/src/utils/search_parser.dart';
import 'package:fhirant_server/src/utils/stored_resource.dart';
import 'package:fhirant_server/src/utils/unknown_codes.dart';
import 'package:shelf/shelf.dart';

/// Handler for Transaction, Batch and History Bundles: POST /
Future<Response> bundleHandler(
  Request request,
  FhirAntDb dbInterface, {
  SubscriptionService? subscriptions,
  FileScanner? fileScanner,
}) async {
  final subs = subscriptions ?? SubscriptionService(dbInterface);
  try {
    FhirantLogging().logInfo('Processing Bundle request');
    final body = await request.readAsString();
    final batch = _readBatch(body);
    final parsed = batch?.bundle ?? fhir.Bundle.fromJsonString(body);

    if (parsed.type == fhir.BundleType.history) {
      final asTransaction = _historyAsTransaction(parsed);
      if (asTransaction.refusal != null) {
        return validationOutcome(asTransaction.refusal!);
      }
      // A sync's own writes keep the local-save extensions they carry
      // (fhirant_db local_save.dart); a request from the network cannot
      // carry the hook, so no other client keeps them.
      return await runZoned(
        () => _processTransaction(
          asTransaction.bundle!,
          dbInterface,
          request,
          subs,
          fileScanner,
          history: true,
        ),
        zoneValues: {
          if (request.context[syncWrittenHookKey] is SyncWrittenHook)
            keepLocalSaveZoneKey: true,
        },
      );
    }
    if (parsed.type != fhir.BundleType.transaction &&
        parsed.type != fhir.BundleType.batch) {
      return validationOutcome(
        'Bundle type must be "transaction", "batch" or "history"',
      );
    }

    // R4B http.html 3.1.0.11.2 (read 2026-10-18): "It is not an error if
    // the submitted bundle has no resources in it." No entries is an empty
    // response Bundle (REVIEW-2026-10-17, smaller list).
    final bundle =
        parsed.entry == null ? parsed.copyWith(entry: const []) : parsed;

    if (bundle.type == fhir.BundleType.transaction) {
      // A sync's down write, as its history Bundle above.
      return await runZoned(
        () => _processTransaction(
          bundle,
          dbInterface,
          request,
          subs,
          fileScanner,
        ),
        zoneValues: {
          if (request.context[syncWrittenHookKey] is SyncWrittenHook)
            keepLocalSaveZoneKey: true,
        },
      );
    } else {
      return await _processBatch(
        bundle,
        dbInterface,
        request,
        subs,
        fileScanner,
        unreadable: batch?.unreadable ?? const {},
      );
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError('Error processing Bundle request', e, stackTrace);
    return exceptionOutcome(
      'Failed to process Bundle',
      e is BundleEntryException ? e.message : 'Internal error',
      statusCode: 400,
    );
  }
}

Future<Response> _processTransaction(
  fhir.Bundle bundle,
  FhirAntDb dbInterface,
  Request request,
  SubscriptionService subscriptions,
  FileScanner? fileScanner, {
  bool history = false,
}) async {
  FhirantLogging().logInfo(
    'Processing Transaction Bundle with ${bundle.entry!.length} entries',
  );
  // The caller's `Prefer: handling` applies to every search entry as it
  // would to the same search sent on its own.
  final handling = FhirHttpHeaders.parsePreferHandling(request.headers);
  final baseUrl =
      '${request.requestedUri.scheme}://${request.requestedUri.host}:${request.requestedUri.port}';
  final operations = <_BundleOperation>[];
  final principal = Principal.of(request);

  for (var i = 0; i < bundle.entry!.length; i++) {
    if (bundle.entry![i].request == null) {
      return validationOutcome('Bundle entry $i missing request');
    }
  }

  // Every POST gets its id now, before anything runs, and the urn:uuid map
  // is complete from the start: a reference to a POST later in the Bundle
  // resolves (REVIEW-2026-09-06 row 16; a forward `urn:uuid` used to be
  // stored unresolved), and a client-supplied id on a POST is ignored as
  // http.html's create requires (REVIEW-2026-09-08 row 21).
  final assignedIds = _assignPostIds(bundle.entry!);
  final urnMap = _buildUrnUuidMap(bundle.entry!, assignedIds);

  // R4B http.html "Transaction Processing Rules" (read 2026-09-06): "Process
  // any DELETE interactions", "Process any POST interactions", "Process any
  // PUT or PATCH interactions", "Process any GET or HEAD interactions",
  // "Resolve any conditional references"; "The outcome of processing the
  // transaction SHALL NOT depend on the order of the resources in the
  // transaction." Entries run in that order; the response keeps the
  // Bundle's order ("entries in the response bundle SHALL be in the same
  // order as the entries in the request").
  //
  // A PractitionerRole that is created or updated runs after every other
  // create and update ([_runRank]): it is its person's own only when
  // their Practitioner was held before it (request_authorization.dart,
  // wholeHistoryIsOwnBy), so a first upload with the role ahead of the
  // staff record was refused, and one in the other order was not (review
  // 2026-12-29); so was a role by POST with its staff record by PUT
  // (review 2026-12-30).
  //
  // A history Bundle ([_historyAsTransaction]) runs oldest version first
  // instead: it is "sorted with oldest versions last" (http.html
  // §3.1.0.12), so from the end.
  final order = history
      ? List<int>.generate(bundle.entry!.length, (i) => i).reversed.toList()
      : (List<int>.generate(bundle.entry!.length, (i) => i)
        ..sort((a, b) {
          final byRank =
              _runRank(bundle.entry![a]).compareTo(_runRank(bundle.entry![b]));
          return byRank != 0 ? byRank : a.compareTo(b);
        }));
  final bundled = _bundledResources(
    bundle.entry!,
    assignedIds,
    urnMap,
    order,
  );
  final resultByIndex = List<fhir.BundleEntry?>.filled(
    bundle.entry!.length,
    null,
  );
  final operationByIndex = List<_BundleOperation?>.filled(
    bundle.entry!.length,
    null,
  );

  // A FHIR transaction Bundle is all-or-nothing, so it runs inside a database
  // transaction and a failure rolls the whole thing back.
  //
  // This used to be done by hand: apply each entry, and on failure walk back
  // through the ones already applied re-saving their previous state. That is
  // best-effort by construction — the compensating writes can themselves fail,
  // and the log said as much ("Error during rollback of operation N"), leaving
  // a half-applied Bundle that the specification says cannot happen.
  //
  // It is also far cheaper. Each saveResource commits on its own, and one
  // commit per resource measured 71.7ms against 2.2ms inside a shared
  // transaction — a 100-entry Bundle goes from seconds to well under one.
  int? failedIndex;
  Object? failure;
  // R4B http.html 3.1.0.11.2 (read whole 2026-10-17): "If any resource
  // identities (including resolved identities from conditional
  // update/delete) overlap in steps 1-3, then the transaction SHALL fail."
  // Each write's identity, as resolved, against the entry that wrote it
  // (REVIEW-2026-10-17 finding 10: two PUTs of one id ran and the last won).
  final writtenBy = <String, int>{};
  try {
    // Every entry's files, before the database transaction opens: a scan is
    // a round trip to clamd, and the store has one connection. A refusal
    // fails the whole Bundle, as any failing entry does.
    for (var i = 0; i < bundle.entry!.length; i++) {
      final sent = bundle.entry![i].resource;
      if (sent == null) continue;
      // Checked as it will be stored: a narrative's link or image to
      // another entry by its urn:uuid becomes that entry's reference first
      // (_resolveNarrativeLinks), so `<img src="urn:uuid:...">` of a Binary
      // in the Bundle is an image inside the record, not outside it.
      final resource = urnMap.isEmpty
          ? sent
          : fhir.Resource.fromJson(
              _resolveUrnReferences(sent.toJson(), urnMap),
            );
      final refused = await fileRefusal(fileScanner, resource);
      if (refused != null) {
        failedIndex = i;
        throw BundleEntryException(
          refused.status,
          'Bundle entry $i: ${refused.message}',
          code: refused.code,
        );
      }
    }
    // Records an entry's operation, refusing a second change of one
    // identity.
    void record(int i, _BundleOperation operation) {
      final identity = _writtenIdentity(operation);
      // A history Bundle repeats a resource once per version, by design.
      if (identity != null && !history) {
        final earlier = writtenBy[identity];
        if (earlier != null) {
          throw BundleEntryException(
            400,
            'Bundle entry $i: $identity is also changed by entry '
            '$earlier; a transaction may change a resource once',
          );
        }
        writtenBy[identity] = i;
      }
      operations.add(operation);
      resultByIndex[i] = operation.resultEntry;
      operationByIndex[i] = operation;
    }

    final held = _HeldCreates(dbInterface, baseUrl, urnMap, record);
    await dbInterface.transaction<void>(() async {
      // The notes this Bundle writes that are held already, read before
      // its first write.
      for (final key in bundled.keys) {
        final parts = key.split('/');
        if (parts.first != 'DocumentReference') continue;
        if (await dbInterface.getResource(
              fhir.R4ResourceType.DocumentReference,
              parts.last,
            ) !=
            null) {
          bundled.heldBefore.add(key);
        }
      }
      for (final i in order) {
        try {
          // Only a create can be held; any other entry may read, so what
          // is held is saved first.
          if (bundle.entry![i].request!.method != fhir.HTTPVerb.pOST) {
            await held.save();
          }
          final operation = await _processBundleEntry(
            bundle.entry![i],
            dbInterface,
            baseUrl,
            i,
            urnMap,
            subscriptions,
            principal,
            handling: handling,
            assignedId: assignedIds[i],
            transaction: true,
            fileScanner: fileScanner,
            held: held,
            bundled: bundled,
            context: request.context,
          );
          if (operation != null) record(i, operation);
        } catch (e) {
          // Recorded, then rethrown: the throw is what aborts the database
          // transaction, and the record is what builds the response after it
          // has been rolled back. A failed save of held creates names the
          // first of them.
          failedIndex = e is _HeldSaveFailed ? e.index : i;
          failure = e is _HeldSaveFailed ? e.cause : e;
          rethrow;
        }
      }
      try {
        await held.save();
      } on _HeldSaveFailed catch (e) {
        failedIndex = e.index;
        failure = e.cause;
        rethrow;
      }
      // A sync's own work in this commit (sync_version.dart): the field
      // times of what it wrote. Only a request made in process carries it.
      final written = request.context[syncWrittenHookKey];
      if (written is SyncWrittenHook) {
        await written([
          for (final i in order)
            if (operationByIndex[i] case final op?
                when op.method != fhir.HTTPVerb.gET &&
                    op.method != fhir.HTTPVerb.hEAD)
              (
                key: '${op.resourceType}/${op.resourceId}',
                versionId:
                    op.notifiableResource?.meta?.versionId?.valueString ??
                        op.tombstoneVersionId,
                json: op.method == fhir.HTTPVerb.dELETE
                    ? null
                    : op.notifiableResource?.toJson(),
              ),
        ]);
      }
    });
  } catch (e, stackTrace) {
    final index = failedIndex;
    final cause = failure ?? e;
    FhirantLogging().logError(
      'Transaction failed at entry $index, rolled back',
      cause,
      stackTrace,
    );
    final statusCode = cause is BundleEntryException ? cause.statusCode : 400;
    // Rolled back: no entry changed anything, and every one is recorded as
    // attempted and failed, the failing entry's status on all of them.
    // An entry's refusal names its entry already ("Bundle entry N: ..."),
    // and the issue's location names it for a program: R4B
    // operationoutcome-definitions.html (read 2026-12-19),
    // issue.expression: "A simple subset of FHIRPath ... that identifies
    // one of the elements in the resource that caused this issue to be
    // raised". A sync sending a record's versions up reads it to leave out
    // the one version the server cannot store (sync/upper_side.dart).
    return outcome(
      statusCode,
      (cause is BundleEntryException ? cause.code : null) ??
          issueTypeForStatus(statusCode),
      cause is BundleEntryException
          ? cause.message
          : 'Transaction failed at entry $index: Internal error',
      // Only a refusal of the entry: a fault while storing it (a
      // database error) says nothing against what it holds (review
      // 2026-12-19: a sync left out a good version on such a fault).
      expression: index == null || cause is! BundleEntryException
          ? null
          : ['Bundle.entry[$index]'],
      context: {
        'audit_subtype': 'transaction',
        'audit_entries': _auditEntries(
          bundle,
          operationByIndex: List.filled(bundle.entry!.length, null),
          failedStatus: List.filled(bundle.entry!.length, statusCode),
        ),
      },
    );
  }

  // Only now, after the commit. Notifying from inside the transaction would
  // tell a subscriber a resource exists and then roll it back, and a rest-hook
  // POST cannot be recalled.
  await _notify(subscriptions, operations, principal);

  final resultEntries = resultByIndex.whereType<fhir.BundleEntry>().toList();
  final resultBundle = fhir.Bundle(
    type: fhir.BundleType.transactionResponse,
    entry: resultEntries,
  );
  FhirantLogging().logInfo(
    'Transaction completed successfully with ${resultEntries.length} entries',
  );
  return Response.ok(
    resultBundle.toJsonString(),
    headers: {'Content-Type': 'application/json'},
    context: {
      'audit_subtype': 'transaction',
      'audit_entries': _auditEntries(
        bundle,
        operationByIndex: operationByIndex,
        failedStatus: List.filled(bundle.entry!.length, null),
      ),
    },
  );
}

/// A batch read entry by entry: [bundle], with each entry whose resource
/// the model cannot build kept without it, and [unreadable], why, by index.
///
/// Read whole, one such entry failed the whole batch. R4B http.html
/// 3.1.0.11.3 (read 2026-12-06): "For a batch, or a successful transaction,
/// the response the server SHALL return a Bundle with type set to
/// batch-response ... that contains one entry for each entry in the
/// request, in the same order, with the outcome of processing the entry."
/// An entry whose resource cannot be read is that entry's 400: "400 Bad
/// Request - resource could not be parsed or failed basic FHIR validation
/// rules" (same page).
typedef _Batch = ({fhir.Bundle bundle, Map<int, String> unreadable});

/// [body] read as a batch, or null when it is not one (a transaction, a
/// history, or not a Bundle), which is then read whole as before.
_Batch? _readBatch(String body) {
  final Object? json;
  try {
    json = jsonDecode(body);
  } on FormatException {
    return null;
  }
  if (json is! Map<String, dynamic> ||
      json['resourceType'] != 'Bundle' ||
      json['type'] != 'batch' ||
      json['entry'] is! List) {
    return null;
  }
  final unreadable = <int, String>{};
  final entries = <fhir.BundleEntry>[];
  final raw = json['entry'] as List;
  for (var i = 0; i < raw.length; i++) {
    final entry = raw[i];
    try {
      entries.add(fhir.BundleEntry.fromJson(entry as Map<String, dynamic>));
    } on Object catch (e) {
      unreadable[i] = 'Bundle entry $i: the resource could not be read: $e';
      fhir.BundleEntry kept;
      try {
        // Its request, so the server's record names what was attempted.
        kept = fhir.BundleEntry.fromJson(
          Map<String, dynamic>.of(entry as Map<String, dynamic>)
            ..remove('resource'),
        );
      } on Object {
        kept = const fhir.BundleEntry();
      }
      entries.add(kept);
    }
  }
  final shell = Map<String, dynamic>.of(json)..remove('entry');
  return (
    bundle: fhir.Bundle.fromJson(shell).copyWith(entry: entries),
    unreadable: unreadable,
  );
}

Future<Response> _processBatch(
  fhir.Bundle bundle,
  FhirAntDb dbInterface,
  Request request,
  SubscriptionService subscriptions,
  FileScanner? fileScanner, {
  Map<int, String> unreadable = const {},
}) async {
  FhirantLogging()
      .logInfo('Processing Batch Bundle with ${bundle.entry!.length} entries');
  final handling = FhirHttpHeaders.parsePreferHandling(request.headers);
  final baseUrl =
      '${request.requestedUri.scheme}://${request.requestedUri.host}:${request.requestedUri.port}';
  final resultEntries = <fhir.BundleEntry>[];
  final operations = <_BundleOperation>[];
  final operationByIndex = List<_BundleOperation?>.filled(
    bundle.entry!.length,
    null,
  );
  final failedStatus = List<int?>.filled(bundle.entry!.length, null);
  final principal = Principal.of(request);

  // A POST's id is assigned here too, so a client-supplied id is ignored as
  // on the REST path (REVIEW-2026-09-08 row 21). Batch entries are
  // independent, so the urn map is filled as each POST lands.
  final assignedIds = _assignPostIds(bundle.entry!);
  final urnMap = <String, String>{};

  for (var i = 0; i < bundle.entry!.length; i++) {
    final entry = bundle.entry![i];
    final unread = unreadable[i];
    if (unread != null) {
      failedStatus[i] = 400;
      resultEntries.add(
        fhir.BundleEntry(
          response: fhir.BundleResponse(
            status: '400'.toFhirString,
            outcome: fhir.OperationOutcome(
              issue: [
                fhir.OperationOutcomeIssue(
                  severity: fhir.IssueSeverity.error,
                  code: fhir.IssueType.structure,
                  diagnostics: unread.toFhirString,
                ),
              ],
            ),
          ),
        ),
      );
      continue;
    }
    if (entry.request == null) {
      failedStatus[i] = 400;
      resultEntries.add(
        fhir.BundleEntry(
          response: fhir.BundleResponse(
            status: '400'.toFhirString,
            outcome: fhir.OperationOutcome(
              issue: [
                fhir.OperationOutcomeIssue(
                  severity: fhir.IssueSeverity.error,
                  code: fhir.IssueType.processing,
                  diagnostics: 'Bundle entry $i missing request'.toFhirString,
                ),
              ],
            ),
          ),
        ),
      );
      continue;
    }

    try {
      // This entry's files, before its transaction opens; a refusal is this
      // entry's failure alone, as any batch entry's is.
      final resource = entry.resource;
      if (resource != null) {
        final refused = await fileRefusal(fileScanner, resource);
        if (refused != null) {
          throw BundleEntryException(
            refused.status,
            'Bundle entry $i: ${refused.message}',
            code: refused.code,
          );
        }
      }
      // Each batch entry is its own database transaction: its conditional
      // search and its write are one operation, so ten Bundles creating
      // with the same ifNoneExist at once make one resource (R4B http.html
      // 3.1.0.8.1; ten at once made ten, REVIEW-2026-10-17, ASVS 5.0.0
      // V15.4.2), and an entry that fails leaves nothing half written.
      // Notifications still go out after the loop.
      late final _BundleOperation operation;
      await dbInterface.transaction<void>(() async {
        // No holder is passed, so the entry is never held.
        operation = (await _processBundleEntry(
          entry,
          dbInterface,
          baseUrl,
          i,
          urnMap,
          subscriptions,
          principal,
          handling: handling,
          assignedId: assignedIds[i],
          fileScanner: fileScanner,
          context: request.context,
        ))!;
      });
      operations.add(operation);
      resultEntries.add(operation.resultEntry);
      operationByIndex[i] = operation;

      // For batch, update urn map after successful POST
      if (operation.method == fhir.HTTPVerb.pOST &&
          operation.createdResource != null) {
        final fullUrl = entry.fullUrl?.toString() ?? '';
        if (fullUrl.startsWith('urn:uuid:')) {
          final resourceType = operation.createdResource!.resourceTypeString;
          final id = operation.createdResource!.id?.toString() ?? '';
          urnMap[fullUrl] = '$resourceType/$id';
        }
      }
    } catch (e, stackTrace) {
      FhirantLogging().logError('Batch entry $i failed', e, stackTrace);
      final statusCode = e is BundleEntryException ? e.statusCode : 400;
      failedStatus[i] = statusCode;
      final diagnostic =
          e is BundleEntryException ? e.message : 'Batch entry $i failed';
      resultEntries.add(
        fhir.BundleEntry(
          response: fhir.BundleResponse(
            status: '$statusCode'.toFhirString,
            outcome: fhir.OperationOutcome(
              issue: [
                fhir.OperationOutcomeIssue(
                  severity: fhir.IssueSeverity.error,
                  code: (e is BundleEntryException ? e.code : null) ??
                      issueTypeForStatus(statusCode),
                  diagnostics: diagnostic.toFhirString,
                ),
              ],
            ),
          ),
        ),
      );
    }
  }

  // A batch entry commits on its own, so by here every successful one is
  // durable and the notifications are safe to send.
  await _notify(subscriptions, operations, principal);

  final resultBundle =
      fhir.Bundle(type: fhir.BundleType.batchResponse, entry: resultEntries);
  FhirantLogging()
      .logInfo('Batch completed with ${resultEntries.length} entries');
  return Response.ok(
    resultBundle.toJsonString(),
    headers: {'Content-Type': 'application/json'},
    context: {
      'audit_subtype': 'batch',
      'audit_entries': _auditEntries(
        bundle,
        operationByIndex: operationByIndex,
        failedStatus: failedStatus,
      ),
    },
  );
}

/// What the audit middleware records for each entry of a Bundle, in the
/// Bundle's order: the entry's method, the record it touched as
/// `[Type]/[id]` (a created resource by its new id; a search or a failed
/// POST by the request url, which names no record), its status, and for a
/// delete the subject of care resolved before the row went. One AuditEvent
/// per entry follows: a transaction touching N patients used to be one
/// `POST /` event with no entity (REVIEW-2026-09-06 finding 15). IHE BALP
/// (profiles.ihe.net/ITI/BALP/content.html, read 2026-09-09) records a
/// pattern per RESTful interaction and, for the disclosure pattern, says
/// "multiple patients would be done as multiple audit entries".
List<Map<String, Object?>> _auditEntries(
  fhir.Bundle bundle, {
  required List<_BundleOperation?> operationByIndex,
  required List<int?> failedStatus,
}) {
  final entries = <Map<String, Object?>>[];
  for (var i = 0; i < bundle.entry!.length; i++) {
    final request = bundle.entry![i].request;
    final op = operationByIndex[i];
    final method = request?.method.valueString ?? 'POST';
    var url = request?.url.valueString ?? '';
    if (op != null && op.resourceId != null) {
      // A history read stays one: the audit records it as
      // `history-instance`, not as a read.
      final history = Uri.parse(url).pathSegments.lastOrNull == '_history';
      url = '${op.resourceType}/${op.resourceId}${history ? '/_history' : ''}';
    }
    final declared = op?.resultEntry.response?.status;
    final status = failedStatus[i] ??
        int.tryParse((declared?.valueString ?? '200').split(' ').first) ??
        200;
    entries.add({
      'method': method,
      'url': url,
      'status': status,
      if (op != null && op.subjectBeforeDelete != null)
        'patient': 'Patient/${op.subjectBeforeDelete}',
    });
  }
  return entries;
}

/// A history Bundle as the transaction that replays it: R4B http.html
/// §3.1.0.11.4 (read 2026-11-19), "servers SHOULD accept a history Bundle
/// - this makes it possible to replicate data from one server to another
/// easily using a pub/sub model", "a resource may occur more than once in
/// a history list, so servers processing history bundles must have some
/// strategy to manage this", and "When processing a history bundle via a
/// transaction, any entries with the request method of POST must use the
/// Bundle.entry.resource.id (which must match the
/// Bundle.entry.response.location) for that resource so that references
/// are preserved."
///
/// The strategy: every version is applied, oldest first, all or nothing,
/// so the history here holds each one in order and the last is current.
/// An entry's resource is the version as it was saved, so it is applied as
/// an update to its own identity (`PUT [type]/[resource.id]`), whatever the
/// original request was: a POST keeps its id as quoted, and a conditional
/// or PATCH request's result is the resource itself. A DELETE entry
/// deletes the identity its request URL names. Entries keep their
/// positions, so the transaction-response answers them in the request's
/// order. An entry's `request.ifMatch` is kept and checked as in any
/// transaction (412, nothing written, when the resource is at another
/// version): a sync sends one server's versions to another this way, and
/// the first entry names the version it found there, so a save made there
/// in between is never replaced unseen.
({fhir.Bundle? bundle, String? refusal}) _historyAsTransaction(
  fhir.Bundle history,
) {
  final entries = <fhir.BundleEntry>[];
  final given = history.entry ?? const <fhir.BundleEntry>[];
  for (var i = 0; i < given.length; i++) {
    final entry = given[i];
    final request = entry.request;
    // bdl-3: "entry.request mandatory for batch/transaction/history".
    if (request == null) {
      return (bundle: null, refusal: 'Bundle entry $i missing request');
    }
    if (request.method == fhir.HTTPVerb.dELETE) {
      final parts = _pathOf(request.url.valueString ?? '');
      if (parts.length != 2 || !fhirIdGrammar.hasMatch(parts[1])) {
        return (
          bundle: null,
          refusal: 'Bundle entry $i: a DELETE in a history Bundle must name '
              '[type]/[id]',
        );
      }
      entries.add(
        fhir.BundleEntry(
          request: fhir.BundleRequest(
            method: fhir.HTTPVerb.dELETE,
            url: fhir.FhirUri('${parts[0]}/${parts[1]}'),
            ifMatch: request.ifMatch,
          ),
        ),
      );
      continue;
    }
    final resource = entry.resource;
    final id = resource?.id?.valueString;
    if (resource == null || id == null) {
      return (
        bundle: null,
        refusal: 'Bundle entry $i: a ${request.method} in a history Bundle '
            'must carry the resource with its id',
      );
    }
    final key = '${resource.resourceTypeString}/$id';
    final location = entry.response?.location?.valueString;
    if (location != null) {
      final parts = _pathOf(location);
      final named = parts.length >= 2 ? '${parts[0]}/${parts[1]}' : location;
      if (named != key) {
        return (
          bundle: null,
          refusal: 'Bundle entry $i: response.location names $named but the '
              'resource is $key',
        );
      }
    }
    entries.add(
      fhir.BundleEntry(
        fullUrl: entry.fullUrl,
        resource: resource,
        request: fhir.BundleRequest(
          method: fhir.HTTPVerb.pUT,
          url: fhir.FhirUri(key),
          ifMatch: request.ifMatch,
        ),
      ),
    );
  }
  return (
    bundle: fhir.Bundle(type: fhir.BundleType.transaction, entry: entries),
    refusal: null,
  );
}

/// The segments of [url]'s path that name the resource: from the first
/// that is a resource type, so an absolute URL on any base reads the same
/// as a relative one.
List<String> _pathOf(String url) {
  final segments = (Uri.tryParse(url)?.pathSegments ?? const <String>[])
      .where((s) => s.isNotEmpty)
      .toList();
  final start =
      segments.indexWhere((s) => fhir.R4ResourceType.fromString(s) != null);
  return start < 0 ? const [] : segments.sublist(start);
}

/// The processing rank of a method in a transaction: DELETE, then POST,
/// then PUT and PATCH, then GET and HEAD (http.html, quoted in
/// `_processTransaction`).
int _methodRank(fhir.HTTPVerb method) => switch (method) {
      fhir.HTTPVerb.dELETE => 0,
      fhir.HTTPVerb.pOST => 1,
      fhir.HTTPVerb.pUT || fhir.HTTPVerb.pATCH => 2,
      _ => 4,
    };

/// Where [entry] runs in a transaction: by its method ([_methodRank]),
/// with the create or update of a PractitionerRole after every other
/// create and update, and before the reads.
int _runRank(fhir.BundleEntry entry) {
  final rank = _methodRank(entry.request!.method);
  final writes = rank == 1 || rank == 2;
  return writes && entry.resource is fhir.PractitionerRole ? 3 : rank;
}

/// A fresh id for every POST entry that carries a resource, by entry index.
/// The id a client put on a POST body is not used: http.html create, "If an
/// id is provided, the server SHALL ignore it."
Map<int, String> _assignPostIds(List<fhir.BundleEntry> entries) {
  final ids = <int, String>{};
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    if (entry.request?.method != fhir.HTTPVerb.pOST) continue;
    final resource = entry.resource;
    if (resource == null) continue;
    ids[i] = withCreatedId(resource).id!.valueString!;
  }
  return ids;
}

/// What a transaction or history Bundle makes of each record it writes,
/// keyed `Type/id`, as the last entry in [order] to write it leaves it: a
/// POST's resource under the id [assignedIds] gave it, a PUT's under its
/// URL, a DELETE as null; urn:uuid references resolved through [urnMap].
/// A conditional create, a conditional URL or a PATCH is left out, its
/// record read from the store: a PATCH's result is not known before it
/// runs, so a note patched in the same Bundle is checked as held (the
/// same end state two requests reach). storeRefusal reads it so a record
/// checked against another sees that one as the Bundle leaves it
/// (copied-from Provenance and its note, request_authorization.dart).
BundledRecords _bundledResources(
  List<fhir.BundleEntry> entries,
  Map<int, String> assignedIds,
  Map<String, String> urnMap,
  List<int> order,
) {
  final out = <String, fhir.Resource?>{};
  fhir.Resource resolved(fhir.Resource r, String id) => fhir.Resource.fromJson(
        urnMap.isEmpty ? r.toJson() : _resolveUrnReferences(r.toJson(), urnMap),
      ).copyWith(id: id.toFhirId);
  for (final i in order) {
    final entry = entries[i];
    final resource = entry.resource;
    final url = entry.request!.url.toString();
    // As the entry is processed: empty segments dropped ([_pathOf]), so
    // `/DocumentReference/x/` is DocumentReference/x (second review,
    // 2026-12-27).
    final parts = _pathOf(url);
    final plain = !url.contains('?') && parts.length == 2;
    final key = parts.join('/');
    switch (entry.request!.method) {
      // A conditional create that matches writes nothing (http.html), so
      // its body is not what the Bundle leaves (review, 2026-12-27).
      case fhir.HTTPVerb.pOST when entry.request!.ifNoneExist == null:
        final id = assignedIds[i];
        if (id != null && resource != null) {
          out['${resource.resourceTypeString}/$id'] = resolved(resource, id);
        }
      case fhir.HTTPVerb.pUT when plain && resource != null:
        out[key] = resolved(resource, parts[1]);
      case fhir.HTTPVerb.dELETE when plain:
        out[key] = null;
      default:
        break;
    }
  }
  // [BundledRecords.heldBefore] is filled as the transaction opens.
  return BundledRecords(out, <String>{});
}

/// The map of urn:uuid → ResourceType/id for every POST entry, complete
/// before processing starts, from the ids [_assignPostIds] gave them.
Map<String, String> _buildUrnUuidMap(
  List<fhir.BundleEntry> entries,
  Map<int, String> assignedIds,
) {
  final map = <String, String>{};
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    final fullUrl = entry.fullUrl?.toString() ?? '';
    if (!fullUrl.startsWith('urn:uuid:')) continue;
    final id = assignedIds[i];
    if (id == null) continue;
    map[fullUrl] = '${entry.resource!.resourceTypeString}/$id';
  }
  return map;
}

/// Recursively resolve urn:uuid references in a JSON map.
Map<String, dynamic> _resolveUrnReferences(
  Map<String, dynamic> json,
  Map<String, String> urnMap,
) {
  final result = <String, dynamic>{};
  for (final entry in json.entries) {
    final value = entry.value;
    // Narrative.div is R4B's only xhtml element (every StructureDefinition
    // in hl7.fhir.r4b.core 4.3.0), so a `div` string is narrative.
    //
    // An element named `value` is never a link. R4B http.html, verbatim
    // from the copy read 2026-12-29 (hl7.org/fhir/R4B/http.html): "Servers
    // SHALL replace all matching links in the bundle, whether they are
    // found in the resource ids, resource references, elements of type
    // uri, url, oid, uuid, and <a href="" & <img src="" in the narrative."
    // In the 186 resources and complex types of hl7.fhir.r4b.core 4.3.0
    // every element named `value` is a decimal, dateTime, string, Quantity,
    // CodeableConcept or markdown (counted 2026-12-29). Identifier.value
    // is a string: a staff record's person id (urn:uuid:..., which is its
    // usual fullUrl too) became `Practitioner/<id>` and the record was no
    // longer its person's (review 2026-12-29).
    if (value is String) {
      result[entry.key] = switch (entry.key) {
        'div' => _resolveNarrativeLinks(value, urnMap),
        'value' => value,
        _ => _resolveValue(value, urnMap),
      };
    } else {
      result[entry.key] = _resolveValue(value, urnMap);
    }
  }
  return result;
}

/// `href` and `src` attribute values in a narrative that name a bundle
/// entry by its urn:uuid, with that entry's new reference. R4B http.html
/// 3.1.0.11.2 (hl7.org/fhir/R4B/http.html, read 2026-10-18): "Servers SHALL
/// replace all matching links in the bundle, whether they are found in ...
/// <a href="" & <img src="" in the narrative" (REVIEW-2026-10-17, smaller
/// list). Text that is not a link stays as written, and so does a urn:uuid
/// of something outside the bundle.
String _resolveNarrativeLinks(String div, Map<String, String> urnMap) =>
    div.replaceAllMapped(_narrativeLink, (m) {
      final target = urnMap[m[3]];
      return target == null ? m[0]! : '${m[1]}${m[2]}$target${m[2]}';
    });

final _narrativeLink = RegExp(
  r'''(\b(?:href|src)\s*=\s*)(["'])(urn:uuid:[^"']*)\2''',
  caseSensitive: false,
);

dynamic _resolveValue(dynamic value, Map<String, String> urnMap) {
  if (value is String) {
    if (value.startsWith('urn:uuid:') && urnMap.containsKey(value)) {
      return urnMap[value];
    }
    return value;
  } else if (value is Map<String, dynamic>) {
    return _resolveUrnReferences(value, urnMap);
  } else if (value is Map) {
    final converted = <String, dynamic>{};
    for (final e in value.entries) {
      converted[e.key.toString()] = _resolveValue(e.value, urnMap);
    }
    return converted;
  } else if (value is List) {
    return value.map((e) => _resolveValue(e, urnMap)).toList();
  }
  return value;
}

/// Refuses the entry (403) when [query]'s criteria on [resourceType] read a
/// type [principal] may not search, by chain, `_has` or `_filter` (R4B
/// security.html 6.1.0.5.1; REVIEW-2026-10-17 finding 6), or the type
/// itself: every caller is a conditional operation, authorized for its
/// write alone ([unsearchableTypesReachedBy]'s `withSearchedType`).
void _refuseUnreachable(
  Principal? principal,
  FhirAntDb dbInterface,
  String resourceType,
  Map<String, List<String>> query,
  int entryIndex,
) {
  final unreachable = unsearchableTypesReachedBy(
    principal,
    dbInterface,
    resourceType,
    query,
    withSearchedType: true,
  );
  if (unreachable.isEmpty) return;
  throw BundleEntryException(
    403,
    'Bundle entry $entryIndex: ${unsearchableTypesMessage(unreachable)}',
  );
}

/// A conditional reference: `[type]?[parameters]`, relative to the base
/// (R4B http.html 3.1.0.11.2: "The search URI is relative to the server's
/// [base] path, and always starts with a resource type").
final RegExp _conditionalReference = RegExp(r'^([A-Z][A-Za-z]+)\?(.+)$');

/// [json] with every conditional reference replaced by the one resource its
/// search finds. R4B http.html 3.1.0.11.2, "Conditional References" (read
/// whole 2026-10-17): "When processing transactions, servers SHALL: check
/// all references for search URIs; For search URIs, use the search to
/// locate matching resources; if there are no matches, or multiple
/// matches, the transaction fails, and an error is returned to the user;
/// if there is a single match, the server replaces the search URI with a
/// reference to the matching resource". They used to be stored as written
/// (REVIEW-2026-10-17 finding 3).
///
/// The search is the caller's own: refused unless [principal] may search
/// the type, and confined to its patient compartment when it has one, so a
/// reference cannot reach what a search could not.
Future<Map<String, dynamic>> _resolveConditionalReferences(
  Map<String, dynamic> json,
  FhirAntDb dbInterface,
  Principal? principal,
  int entryIndex,
) async {
  Future<dynamic> walk(dynamic value) async {
    if (value is List) {
      return [for (final item in value) await walk(item)];
    }
    if (value is! Map) return value;
    final out = <String, dynamic>{};
    for (final e in value.entries) {
      final key = e.key.toString();
      final v = e.value;
      out[key] = key == 'reference' && v is String
          ? await _resolveOneConditionalReference(
              v,
              dbInterface,
              principal,
              entryIndex,
            )
          : await walk(v);
    }
    return out;
  }

  return await walk(json) as Map<String, dynamic>;
}

/// [reference] itself unless it is a conditional reference, else
/// `[type]/[id]` of its single match.
Future<String> _resolveOneConditionalReference(
  String reference,
  FhirAntDb dbInterface,
  Principal? principal,
  int entryIndex,
) async {
  final match = _conditionalReference.firstMatch(reference);
  if (match == null) return reference;
  final typeName = match.group(1)!;
  final type = fhir.R4ResourceType.fromString(typeName);
  if (type == null) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: conditional reference $reference names no '
      'resource type',
    );
  }
  await _authorizeEntry(
    principal,
    fhir.HTTPVerb.gET,
    '/$typeName',
    entryIndex,
    dbInterface,
  );
  final query = Uri(query: match.group(2)).queryParametersAll;
  _refuseUnreachable(principal, dbInterface, typeName, query, entryIndex);
  final parsed = SearchParameterParser.parseQueryParameters(query);
  final invalid = parsed.invalidParams;
  final searchParams = parsed.searchParams;
  if (invalid != null || searchParams == null || searchParams.isEmpty) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: conditional reference $reference: '
      '${invalid?.join('; ') ?? 'no search parameters'}',
    );
  }
  final List<fhir.Resource> found;
  try {
    found = await dbInterface.search(
      resourceType: type,
      searchParameters: searchParams,
      count: 2,
      compartment: principal?.compartmentFor(typeName, 's'),
    );
  } on UnsupportedSearchModifier catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: fhir.IssueType.notSupported,
    );
  } on InvalidSearchValue catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: fhir.IssueType.invalid,
    );
  } on AmbiguousReference catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: fhir.IssueType.invalid,
    );
  } on ValueSetRefusal catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: valueSetIssue(e),
    );
  }
  if (found.length != 1) {
    throw BundleEntryException(
      412,
      'Bundle entry $entryIndex: conditional reference $reference matched '
      '${found.isEmpty ? 'no' : 'more than one'} resource',
      code: fhir.IssueType.multipleMatches,
    );
  }
  return '$typeName/${found.single.id!.valueString}';
}

/// Refuses the entry when [principal] may not make the same request alone.
///
/// An entry `PUT Patient/p2` is the request `PUT /Patient/p2`: the same
/// scope check ([authorizeRequest]) and, for a token with a patient
/// compartment, the same confinement of what it reads, writes and deletes.
/// Nothing inside a Bundle used to be authorized, so a read-only patient
/// token rewrote another patient through a transaction, and with the root
/// path public no token was needed at all (REVIEW-2026-09-08 rows 1, 2).
/// A person's read of their own staff record goes through as it does
/// alone ([authorizeRequestOf]).
Future<void> _authorizeEntry(
  Principal? principal,
  fhir.HTTPVerb method,
  String path,
  int entryIndex,
  FhirAntDb db,
) async {
  if (principal == null) return;
  final refused =
      await authorizeRequestOf(principal, method.toString(), path, db);
  if (refused != null) {
    throw BundleEntryException(
      refused.statusCode,
      'Bundle entry $entryIndex: not authorized for $method $path',
    );
  }
}

/// The compartment [principal] confines [permission] on [resourceType]
/// to, as a Patient id, or null.
String? _entryPatient(
  Principal? principal,
  String resourceType,
  String permission,
) =>
    principal?.compartmentFor(resourceType, permission)?.id;

/// The entry's answer to a lookup that found no reachable resource: the
/// same decision as a REST route's ([lookupStoredFor]), in the entry's
/// shape. A read outside the caller's compartment is the entry's ordinary
/// 404, byte for byte (REVIEW-2026-09-17 A13; the reason and its source are
/// on [patientScopeNotFoundResponse]); a write outside it is 403.
BundleEntryException _entryRefusal(StoredLookup lookup, int entryIndex) =>
    switch (lookup) {
      StoredFound() => throw StateError('found: nothing to refuse'),
      StoredInvalidType(:final resourceType) => BundleEntryException(
          400,
          'Bundle entry $entryIndex: Invalid resource type: $resourceType',
        ),
      StoredAbsent() => BundleEntryException(
          404,
          'Bundle entry $entryIndex: Resource not found',
        ),
      StoredNotOwned(:final resourceType, :final id) => BundleEntryException(
          403,
          'Bundle entry $entryIndex: $resourceType/$id is not your own '
          'live-update Subscription',
        ),
      StoredOutsideCompartment(
        :final resourceType,
        :final id,
        :final patientId,
        :final permission
      ) =>
        permission == 'r'
            ? BundleEntryException(
                404,
                'Bundle entry $entryIndex: Resource not found',
              )
            : BundleEntryException(
                403,
                'Bundle entry $entryIndex: $resourceType/$id is not in the '
                'patient compartment for Patient/$patientId',
              ),
    };

/// Throws the entry's 403 unless the resource about to be written is in
/// the compartment.
Future<void> _requireBodyInCompartment(
  String? patientId,
  fhir.Resource resource,
  int entryIndex,
  FhirAntDb dbInterface,
) async {
  if (patientId == null) return;
  if (await isNewResourceInPatientCompartment(
    resource,
    patientId,
    dbInterface,
  )) {
    return;
  }
  throw BundleEntryException(
    403,
    'Bundle entry $entryIndex: the resource is not in the patient '
    'compartment for Patient/$patientId',
  );
}

/// [_processEntry], with how a sync's own write of a note is asked about
/// ([NoteJudge]) set around it: read only beside the sync's written hook,
/// which a request from the network cannot carry.
Future<_BundleOperation?> _processBundleEntry(
  fhir.BundleEntry entry,
  FhirAntDb dbInterface,
  String baseUrl,
  int entryIndex,
  Map<String, String> urnMap,
  SubscriptionService subscriptions,
  Principal? principal, {
  required String handling,
  String? assignedId,
  bool transaction = false,
  FileScanner? fileScanner,
  _HeldCreates? held,
  Map<String, Object> context = const {},
  BundledRecords bundled = BundledRecords.none,
}) {
  Future<_BundleOperation?> run() => _processEntry(
        entry,
        dbInterface,
        baseUrl,
        entryIndex,
        urnMap,
        subscriptions,
        principal,
        handling: handling,
        assignedId: assignedId,
        transaction: transaction,
        fileScanner: fileScanner,
        held: held,
        context: context,
        bundled: bundled,
      );
  final judge = switch (context[syncNoteJudgeKey]) {
    final Map<int, NoteJudge> judges
        when context[syncWrittenHookKey] is SyncWrittenHook =>
      judges[entryIndex],
    _ => null,
  };
  return judge == null
      ? run()
      : runZoned(run, zoneValues: {noteJudgeZoneKey: judge});
}

Future<_BundleOperation?> _processEntry(
  fhir.BundleEntry entry,
  FhirAntDb dbInterface,
  String baseUrl,
  int entryIndex,
  Map<String, String> urnMap,
  SubscriptionService subscriptions,
  Principal? principal, {
  required String handling,
  String? assignedId,
  bool transaction = false,
  FileScanner? fileScanner,
  _HeldCreates? held,
  Map<String, Object> context = const {},
  BundledRecords bundled = BundledRecords.none,
}) async {
  final req = entry.request!;
  final method = req.method;
  var url = req.url.toString();

  // Resolve urn:uuid in the request URL
  if (url.startsWith('urn:uuid:') && urnMap.containsKey(url)) {
    url = urnMap[url]!;
  } else {
    // Check if any part of the URL is a urn:uuid
    for (final urn in urnMap.keys) {
      if (url.contains(urn)) {
        url = url.replaceAll(urn, urnMap[urn]!);
      }
    }
  }

  // The entry URL is a relative FHIR URL: `[type]`, `[type]/[id]`, or
  // either with a query (`Patient?family=One`, a search; `Patient?identifier=x`
  // on a DELETE, a conditional delete). It used to be split on `/` alone, so
  // a search URL became the "resource type" `Patient?family=One` and was
  // refused as invalid (REVIEW-2026-09-08 row 24).
  final entryUri = Uri.parse(url);
  final urlParts = entryUri.path.split('/').where((p) => p.isNotEmpty).toList();
  final query = entryUri.queryParametersAll;
  if (urlParts.isEmpty) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: Invalid URL format',
    );
  }

  // What this server processes inside a Bundle: `[type]` and `[type]/[id]`,
  // either with a query, and a resource's history, `GET [type]/[id]/_history`.
  // A third segment (`Patient/a/_history`, `Patient/a/$everything`) or a
  // second one that is not an id (`Patient/$validate`, `Patient/_history`)
  // used to be processed as the first two segments, so
  // `GET Patient/a/_history` in a batch answered the Patient
  // (REVIEW-2026-09-17 Q7); anything else is refused as unsupported.
  // An id is R4B datatypes.html `id`, verbatim: "Regex:
  // [A-Za-z0-9\-\.]{1,64}".
  //
  // A resource's history is answered as the REST route answers it
  // ([resourceHistoryHandler]): R4B http.html §3.1.0.11 (local copy of
  // hl7.org/fhir/R4B/http.html, read 2026-12-09, verbatim), "In the case of
  // a batch each entry is treated as if an individual interaction or
  // operation". A sync reads a page of records' histories from its peer in
  // one request this way, not one request each (sync_endpoint.dart
  // [SyncClient.histories]).
  final instanceHistory = method == fhir.HTTPVerb.gET &&
      urlParts.length == 3 &&
      isFhirId(urlParts[1]) &&
      urlParts[2] == '_history';
  if (!instanceHistory &&
      (urlParts.length > 2 ||
          (urlParts.length == 2 && !isFhirId(urlParts[1])))) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: "$url" is not an interaction this server '
      'processes inside a Bundle. It processes [type] and [type]/[id], '
      'either with a query, and GET [type]/[id]/_history; type and system '
      'history, operations and compartment searches are not supported as '
      'entries.',
    );
  }

  final resourceType = urlParts[0];
  // A conditional PUT (no id, a query) settles on an id below.
  var resourceId = urlParts.length > 1 ? urlParts[1] : null;
  final resourceTypeEnum = fhir.R4ResourceType.fromString(resourceType);
  if (resourceTypeEnum == null) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: Invalid resource type: $resourceType',
    );
  }
  // A delete this server holds, written again by a sync after a version
  // that lost to it (syncRestatedDeleteKey): held to what the caller may
  // write.
  final restatedDelete = method == fhir.HTTPVerb.dELETE &&
      resourceId != null &&
      context[syncWrittenHookKey] is SyncWrittenHook &&
      context[syncRestatedDeleteKey] is Set<int> &&
      (context[syncRestatedDeleteKey]! as Set<int>).contains(entryIndex);
  await _authorizeEntry(
    principal,
    restatedDelete ? fhir.HTTPVerb.pUT : method,
    entryUri.path,
    entryIndex,
    dbInterface,
  );

  fhir.Resource? resultResource;
  fhir.Resource? previousResource;
  fhir.Resource? createdResource;
  fhir.Resource? deletedResource;
  var conditionallyDeleted = const <String>[];
  String? subjectBeforeDelete;
  String? tombstoneVersionId;
  String status;
  String? location;

  switch (method) {
    case fhir.HTTPVerb.gET:
      if (instanceHistory) {
        // The REST route itself, as the caller: its compartment check,
        // paging and parameters are the same.
        final reply = await resourceHistoryHandler(
          Request('GET', Uri.parse('$baseUrl/$url'), context: context),
          resourceType,
          resourceId!,
          dbInterface,
        );
        if (reply.statusCode != 200) {
          throw await _refusalOf(reply, entryIndex);
        }
        resultResource = fhir.Bundle.fromJson(
          jsonDecode(await reply.readAsString()) as Map<String, dynamic>,
        );
        status = '200';
        break;
      }
      if (resourceId == null) {
        // A type-level GET is a search, answered as a searchset Bundle
        // inside the entry (http.html batch/transaction: "The response for
        // a search is a Bundle").
        resultResource = await _entrySearch(
          dbInterface,
          resourceTypeEnum,
          url,
          baseUrl,
          handling,
          principal,
          principal?.compartmentFor(resourceType, 's'),
          entryIndex,
        );
        status = '200';
        break;
      }
      final lookup = await lookupStoredFor(
        principal,
        dbInterface,
        resourceType,
        resourceId,
        permission: 'r',
      );
      if (lookup is! StoredFound) throw _entryRefusal(lookup, entryIndex);
      resultResource = lookup.resource;
      status = '200';

    case fhir.HTTPVerb.pOST:
      if (entry.resource == null) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: POST requires resource',
        );
      }
      if (entry.resource!.resourceTypeString != resourceType) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: Resource type mismatch',
        );
      }

      final createPatient = _entryPatient(principal, resourceType, 'c');

      // Conditional create: ifNoneExist
      final ifNoneExist = req.ifNoneExist?.valueString;
      // A create that reads nothing on its way to the store is held and
      // saved with the others in one call ([_HeldCreates]). Every read a
      // create can make has one of these causes: the ifNoneExist search,
      // the patient-compartment check, a conditional reference's search,
      // a Subscription's activation, the staff-record checks (a
      // Practitioner's or PractitionerRole's store check reads the
      // Practitioners kept: request_authorization.dart, storeRefusal). A
      // SearchParameter is not held either: its save changes how every
      // later save is indexed. Anything else first saves what is held, so
      // its reads see every earlier write.
      final holdable = held != null &&
          (ifNoneExist == null || ifNoneExist.isEmpty) &&
          createPatient == null &&
          entry.resource is! fhir.Subscription &&
          entry.resource is! fhir.SearchParameter &&
          entry.resource is! fhir.Practitioner &&
          entry.resource is! fhir.PractitionerRole &&
          !_hasConditionalReference(entry.resource!.toJson());
      if (!holdable) await held?.save();
      if (ifNoneExist != null && ifNoneExist.isNotEmpty) {
        // queryParametersAll, not splitQueryString: a repeated parameter is
        // an AND (R4 3.1.1.4.17) and splitQueryString keeps only the last.
        final searchMap = Uri(query: ifNoneExist).queryParametersAll;
        _refuseUnreachable(
          principal,
          dbInterface,
          resourceType,
          searchMap,
          entryIndex,
        );
        final List<fhir.Resource> existing;
        try {
          // Two rows settle it, as on the REST path (REVIEW-2026-09-17 Q9).
          existing = await dbInterface.search(
            resourceType: resourceTypeEnum,
            searchParameters: searchMap,
            count: 2,
            compartment: createPatient == null
                ? null
                : patientCompartment(createPatient),
          );
        } on ValueSetRefusal catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ifNoneExist: ${e.message}',
            code: valueSetIssue(e),
          );
        } on UnsupportedSearchModifier catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ifNoneExist: ${e.message}',
            code: fhir.IssueType.notSupported,
          );
        } on InvalidSearchValue catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ifNoneExist: ${e.message}',
            code: fhir.IssueType.invalid,
          );
        } on AmbiguousReference catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ifNoneExist: ${e.message}',
            code: fhir.IssueType.invalid,
          );
        }
        if (existing.length == 1) {
          // Return existing resource
          resultResource = existing.first;
          status = '200';
          break;
        } else if (existing.length > 1) {
          throw BundleEntryException(
            412,
            'Bundle entry $entryIndex: ifNoneExist matched multiple resources',
            code: fhir.IssueType.multipleMatches,
          );
        }
        // 0 matches → proceed with create
      }

      // Resolve urn:uuid references in the resource
      var resourceJson = entry.resource!.toJson();
      if (urnMap.isNotEmpty) {
        resourceJson = _resolveUrnReferences(resourceJson, urnMap);
      }
      if (transaction) {
        resourceJson = await _resolveConditionalReferences(
          resourceJson,
          dbInterface,
          principal,
          entryIndex,
        );
      }
      // The id assigned before processing began; never the client's.
      final withId = fhir.Resource.fromJson(resourceJson);
      final resourceToSave = await _activated(
        assignedId == null
            ? withCreatedId(withId)
            : withId.copyWith(id: assignedId.toFhirId),
        subscriptions,
        principal,
        entryIndex,
        dbInterface,
        creating: true,
        bundled: bundled,
      );
      await _requireBodyInCompartment(
        createPatient,
        resourceToSave,
        entryIndex,
        dbInterface,
      );

      if (holdable) {
        await held.hold(
          index: entryIndex,
          resource: resourceToSave,
          resourceType: resourceType,
          resourceTypeEnum: resourceTypeEnum,
          fullUrl: entry.fullUrl?.toString() ?? '',
        );
        return null;
      }

      final fhir.Resource saved;
      try {
        saved = await dbInterface.saveResource(resourceToSave);
      } on InvalidSearchParameter catch (e) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: ${e.message}',
        );
      }
      resultResource = saved;
      createdResource = resultResource;
      status = '201';
      // http.html create: "Location: [base]/[type]/[id]/_history/[vid]".
      location = '$baseUrl/$resourceType/${resultResource.id}/_history/'
          '${resultResource.meta?.versionId?.valueString ?? '1'}';

      // Update urn map for subsequent entries
      final fullUrl = entry.fullUrl?.toString() ?? '';
      if (fullUrl.startsWith('urn:uuid:') && !urnMap.containsKey(fullUrl)) {
        urnMap[fullUrl] = '$resourceType/${resultResource.id}';
      }

    case fhir.HTTPVerb.pUT:
      var bodyResource = entry.resource;
      if (bodyResource == null) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: PUT requires resource',
        );
      }
      if (bodyResource.resourceTypeString != resourceType) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: Resource type mismatch',
        );
      }
      final updatePatient = _entryPatient(principal, resourceType, 'u');
      var putId = resourceId;
      if (putId == null) {
        // A type-level PUT with a query is the conditional update
        // (REVIEW-2026-09-17 C2), resolved as `PUT /[type]?…` is; the
        // write that follows is the entry's ordinary PUT of the resolved
        // id, or a create under a new one.
        if (query.isEmpty) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: PUT requires a resource id, or search '
            'criteria for a conditional update',
          );
        }
        try {
          putId = await resolveConditionalUpdate(
            dbInterface,
            resourceTypeEnum,
            query,
            bodyResource.id?.valueString,
            compartment: principal?.compartmentFor(resourceType, 'u'),
            principal: principal,
          );
        } on ConditionalUpdateRefused catch (e) {
          throw BundleEntryException(
            e.status,
            'Bundle entry $entryIndex: ${e.message}',
          );
        } on UnsupportedSearchModifier catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ${e.message}',
            code: fhir.IssueType.notSupported,
          );
        } on InvalidSearchValue catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ${e.message}',
            code: fhir.IssueType.invalid,
          );
        } on AmbiguousReference catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ${e.message}',
            code: fhir.IssueType.invalid,
          );
        } on ValueSetRefusal catch (e) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: ${e.message}',
            code: valueSetIssue(e),
          );
        }
        if (putId == null) {
          bodyResource = withCreatedId(bodyResource);
          putId = bodyResource.id!.valueString!;
        } else if (bodyResource.id?.valueString != putId) {
          bodyResource = fhir.Resource.fromJson({
            ...bodyResource.toJson(),
            'id': putId,
          });
        }
      }
      final resourceIdFromBody = bodyResource.id?.toString() ?? '';
      if (resourceIdFromBody != putId) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: Resource ID mismatch',
        );
      }
      resourceId = putId;

      // An absent id is a create; a stored resource outside the caller's
      // compartment is the entry's 403.
      final lookup = await lookupStoredFor(
        principal,
        dbInterface,
        resourceType,
        putId,
        permission: 'u',
      );
      if (lookup is StoredOutsideCompartment) {
        throw _entryRefusal(lookup, entryIndex);
      }
      if (lookup is StoredFound && _syncExpectsAbsent(context, entryIndex)) {
        throw _heldMeanwhile(entryIndex, resourceType, putId);
      }

      // Conditional update: ifMatch, checked INSIDE the store's write
      // (`saveResource(ifMatchVersion:)`, the same compare-and-swap as
      // `PUT /[type]/[id]`). It used to compare the raw header string to
      // `W/"n"` outside the write, and a mismatch on a resource that did
      // not exist yet silently created it (REVIEW-2026-09-08 row 22).
      final ifMatchVersion =
          FhirHttpHeaders.parseETag(req.ifMatch?.valueString);
      previousResource = lookup is StoredFound ? lookup.resource : null;

      // Resolve urn:uuid references in the resource
      var putJson = bodyResource.toJson();
      if (urnMap.isNotEmpty) {
        putJson = _resolveUrnReferences(putJson, urnMap);
      }
      if (transaction) {
        putJson = await _resolveConditionalReferences(
          putJson,
          dbInterface,
          principal,
          entryIndex,
        );
      }
      final putResource = await _activated(
        fhir.Resource.fromJson(putJson),
        subscriptions,
        principal,
        entryIndex,
        dbInterface,
        bundled: bundled,
      );
      await _requireBodyInCompartment(
        updatePatient,
        putResource,
        entryIndex,
        dbInterface,
      );

      final fhir.Resource updated;
      try {
        updated = await dbInterface.saveResource(
          putResource,
          ifMatchVersion: ifMatchVersion,
        );
      } on VersionConflict {
        throw BundleEntryException(
          412,
          'Bundle entry $entryIndex: version mismatch (ifMatch precondition '
          'failed)',
          code: fhir.IssueType.conflict,
        );
      } on InvalidSearchParameter catch (e) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: ${e.message}',
        );
      }
      resultResource = updated;
      status = previousResource == null ? '201' : '200';

    case fhir.HTTPVerb.pATCH:
      if (resourceId == null) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: PATCH requires resource ID',
        );
      }
      if (entry.resource == null) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: PATCH requires patch document',
        );
      }

      final lookup = await lookupStoredFor(
        principal,
        dbInterface,
        resourceType,
        resourceId,
        permission: 'u',
      );
      if (lookup is! StoredFound) throw _entryRefusal(lookup, entryIndex);
      final currentResource = lookup.resource;
      previousResource = currentResource;
      final patchPatient = _entryPatient(principal, resourceType, 'u');

      // Parse patch document from the entry resource
      List<dynamic> patchOperations;
      final patchResource = entry.resource!;
      if (patchResource.resourceTypeString == 'Binary') {
        // Binary: base64-decode the data field to get JSON Patch array
        final patchJson = patchResource.toJson();
        final data = patchJson['data'] as String?;
        if (data == null) {
          throw BundleEntryException(
            400,
            'Bundle entry $entryIndex: Binary patch missing data field',
          );
        }
        final decoded = utf8.decode(base64Decode(data));
        patchOperations = jsonDecode(decoded) as List<dynamic>;
      } else if (patchResource.resourceTypeString == 'Parameters') {
        // FHIRPath Patch is not implemented (REVIEW-2026-09-06 finding 23);
        // the same refusal as PATCH on a resource.
        throw BundleEntryException(
          415,
          'Bundle entry $entryIndex: FHIRPath Patch (a Parameters body) is '
          'not supported; send a JSON Patch document as a Binary',
        );
      } else {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: PATCH document must be a Binary '
          'carrying a JSON Patch document',
        );
      }

      final currentJson = currentResource.toJson();
      final Map<String, dynamic> patchedJson;
      try {
        patchedJson = narrativeAfterPatch(
          currentJson,
          applyJsonPatch(currentJson, patchOperations),
          patchOperations,
        );
      } on NarrativeWouldMislead catch (e) {
        throw BundleEntryException(
          422,
          'Bundle entry $entryIndex: $e',
          code: fhir.IssueType.businessRule,
        );
      }
      final patchedResource = fhir.Resource.fromJson(patchedJson);

      // Validate type and ID unchanged
      if (patchedResource.resourceTypeString != resourceType) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: PATCH cannot change resource type',
        );
      }
      final patchedId = patchedResource.id?.toString() ?? '';
      if (patchedId != resourceId) {
        throw BundleEntryException(
          400,
          'Bundle entry $entryIndex: PATCH cannot change resource ID',
        );
      }

      await _requireBodyInCompartment(
        patchPatient,
        patchedResource,
        entryIndex,
        dbInterface,
      );

      // The patched resource, not the patch (a JSON Patch carries a file as
      // a base64 string inside JSON). It exists only here, inside the
      // database transaction, so this one scan holds the connection.
      final fileRefused = await fileRefusal(fileScanner, patchedResource);
      if (fileRefused != null) {
        throw BundleEntryException(
          fileRefused.status,
          'Bundle entry $entryIndex: ${fileRefused.message}',
        );
      }

      // A patch can change criteria or channel, so the server has to decide
      // again whether it can honour the subscription.
      final patchedToSave = await _activated(
        patchedResource,
        subscriptions,
        principal,
        entryIndex,
        dbInterface,
        bundled: bundled,
      );
      final fhir.Resource patchSaved;
      try {
        patchSaved = await dbInterface.saveResource(
          patchedToSave,
          ifMatchVersion: FhirHttpHeaders.parseETag(req.ifMatch?.valueString),
        );
      } on VersionConflict {
        throw BundleEntryException(
          412,
          'Bundle entry $entryIndex: version mismatch (ifMatch precondition '
          'failed)',
          code: fhir.IssueType.conflict,
        );
      }
      resultResource = patchSaved;
      status = '200';

    case fhir.HTTPVerb.dELETE:
      if (resourceId != null &&
          _syncExpectsAbsent(context, entryIndex) &&
          await dbInterface.getResource(resourceTypeEnum, resourceId) != null) {
        throw _heldMeanwhile(entryIndex, resourceType, resourceId);
      }
      // A sync between our servers keeps a delete of a record deleted
      // here already as a second tombstone (syncTombstoneOverDeleteKey).
      if (resourceId != null &&
          context[syncWrittenHookKey] is SyncWrittenHook &&
          context[syncTombstoneOverDeleteKey] is Set<int> &&
          (context[syncTombstoneOverDeleteKey]! as Set<int>)
              .contains(entryIndex)) {
        // A second delete is a delete too: of the note that stood before
        // the sync's versions (request_authorization.dart NoteJudge).
        final overRefused = await deleteRefusal(
          principal,
          resourceType,
          resourceId,
          dbInterface,
        );
        if (overRefused != null) {
          throw await _refusalOf(forbidden(overRefused), entryIndex);
        }
        final over = await dbInterface.addTombstoneOverDelete(
          resourceTypeEnum,
          resourceId,
          tombstoneMeta: switch (context[syncTombstoneMetaKey]) {
            final Map<int, Map<String, dynamic>> metas => metas[entryIndex],
            _ => null,
          },
        );
        if (over != null) {
          subjectBeforeDelete = await _subjectOfDeleted(
            dbInterface,
            resourceTypeEnum,
            resourceId,
          );
          tombstoneVersionId = over;
          resultResource = null;
          status = '204';
          break;
        }
        // Made again since the sync read it deleted: the sync reads again.
        throw BundleEntryException(
          412,
          'Bundle entry $entryIndex: $resourceType/$resourceId is no longer '
          'deleted',
          code: fhir.IssueType.conflict,
        );
      }
      if (resourceId == null) {
        // A type-level DELETE with a query is the conditional delete,
        // bounded as `DELETE /[type]?…` is.
        conditionallyDeleted = await _entryConditionalDelete(
          dbInterface,
          resourceTypeEnum,
          query,
          principal?.compartmentFor(resourceType, 'd'),
          entryIndex,
          principal,
        );
        resultResource = null;
        status = conditionallyDeleted.isEmpty ? '200' : '204';
        break;
      }

      final lookup = await lookupStoredFor(
        principal,
        dbInterface,
        resourceType,
        resourceId,
        permission: 'd',
      );
      if (lookup is! StoredFound) throw _entryRefusal(lookup, entryIndex);
      final deleteRefused =
          await deleteRefusal(principal, resourceType, resourceId, dbInterface);
      if (deleteRefused != null) {
        throw await _refusalOf(forbidden(deleteRefused), entryIndex);
      }
      deletedResource = lookup.resource;
      // The audit trail names the subject of care; after the delete the
      // index rows that answer that are gone, so it is read now.
      subjectBeforeDelete = await dbInterface.subjectOfCare(
        resourceType,
        resourceId,
      );

      // Bundle.entry.request.ifMatch, R4B StructureDefinition-Bundle.json
      // (hl7.fhir.r4b.core 4.3.0, read 2026-12-08): "Only perform the
      // operation if the Etag value matches". Checked inside the delete,
      // as the REST DELETE's If-Match is (resource_handler.dart); a DELETE
      // entry dropped it before 2026-12-08.
      final bool deleteSuccess;
      try {
        deleteSuccess = await dbInterface.deleteResource(
          resourceTypeEnum,
          resourceId,
          ifMatchVersion: FhirHttpHeaders.parseETag(req.ifMatch?.valueString),
          tombstoneMeta: switch (context[syncTombstoneMetaKey]) {
            final Map<int, Map<String, dynamic>> metas => metas[entryIndex],
            _ => null,
          },
        );
      } on VersionConflict {
        throw BundleEntryException(
          412,
          'Bundle entry $entryIndex: version mismatch (ifMatch precondition '
          'failed)',
          code: fhir.IssueType.conflict,
        );
      }
      if (!deleteSuccess) {
        throw BundleEntryException(
          500,
          'Bundle entry $entryIndex: Failed to delete resource',
        );
      }
      // A sync names each version it wrote (sync_version.dart
      // WrittenVersion): the tombstone's, read now, before a later entry
      // of the same Bundle writes over it (review 2026-12-20: read after
      // the Bundle, it named the record's newest version).
      if (context[syncWrittenHookKey] is SyncWrittenHook) {
        tombstoneVersionId = await dbInterface.latestVersionId(
          resourceType,
          resourceId,
        );
      }

      resultResource = null;
      status = '204';

    default:
      throw BundleEntryException(
        400,
        'Bundle entry $entryIndex: Unsupported HTTP method: $method',
      );
  }

  return _operationOf(
    method: method,
    resourceType: resourceType,
    resourceTypeEnum: resourceTypeEnum,
    resourceId: resourceId,
    resultResource: resultResource,
    status: status,
    location: location,
    baseUrl: baseUrl,
    previousResource: previousResource,
    createdResource: createdResource,
    deletedResource: deletedResource,
    conditionallyDeleted: conditionallyDeleted,
    subjectBeforeDelete: subjectBeforeDelete,
    tombstoneVersionId: tombstoneVersionId,
  );
}

/// The entry's response and what the transaction records about it, from
/// what the entry did. One builder for an entry processed alone and for a
/// create saved with others ([_HeldCreates]).
_BundleOperation _operationOf({
  required fhir.HTTPVerb method,
  required String resourceType,
  required fhir.R4ResourceType resourceTypeEnum,
  required String? resourceId,
  required fhir.Resource? resultResource,
  required String status,
  required String? location,
  required String baseUrl,
  fhir.Resource? previousResource,
  fhir.Resource? createdResource,
  fhir.Resource? deletedResource,
  List<String> conditionallyDeleted = const [],
  String? subjectBeforeDelete,
  String? tombstoneVersionId,
}) {
  // Build response with etag/lastModified for mutating operations
  fhir.FhirString? etag;
  fhir.FhirInstant? lastModified;
  if (resultResource != null && method != fhir.HTTPVerb.gET) {
    etag = FhirHttpHeaders.etag(resultResource).toFhirString;
    lastModified = resultResource.meta?.lastUpdated;
  }

  final resultEntry = fhir.BundleEntry(
    response: fhir.BundleResponse(
      status: status.toFhirString,
      location: location != null ? fhir.FhirUri(location) : null,
      etag: etag,
      lastModified: lastModified,
    ),
    resource: resultResource,
    fullUrl: resultResource != null
        ? fhir.FhirUri('$baseUrl/$resourceType/${resultResource.id}')
        : null,
  );

  return _BundleOperation(
    method: method,
    resourceType: resourceTypeEnum,
    resourceId: resourceId ?? resultResource?.id?.toString(),
    resultEntry: resultEntry,
    previousResource: previousResource,
    createdResource: createdResource,
    deletedResource: deletedResource,
    conditionallyDeleted: conditionallyDeleted,
    // R4B subscription.html (hl7.org/fhir/R4B/subscription.html, read
    // 2026-12-09, verbatim): "the server checks every resource that is
    // created or updated". A read changes nothing, so a GET entry notifies
    // nobody; it did, and a sync's batch of history reads ran a
    // Subscription search per record.
    notifiableResource: switch (method) {
      fhir.HTTPVerb.dELETE || fhir.HTTPVerb.gET || fhir.HTTPVerb.hEAD => null,
      _ => resultResource,
    },
    subjectBeforeDelete: subjectBeforeDelete,
    tombstoneVersionId: tombstoneVersionId,
  );
}

/// A type-level GET inside a Bundle: the same search the REST path runs
/// ([typeSearch]), answered as a searchset Bundle inside the entry. The
/// entry's URL under the base is what its links are built from; the
/// caller's `Prefer: handling` and principal apply to it as to a REST
/// search, inside [compartment] when the caller's search of the type is
/// confined.
///
/// This used to be a second search of its own that knew `searchParams`,
/// `_count`, `_offset` and `_sort` and nothing else: `_has`, `_include`,
/// `_revinclude`, `_summary`, `_elements`, `_filter` and `_total` were
/// dropped, so `Patient?_has:Observation:patient:code=x` inside a batch
/// answered every patient (fhirant REVIEW-2026-09-17 Q6).
Future<fhir.Bundle> _entrySearch(
  FhirAntDb dbInterface,
  fhir.R4ResourceType type,
  String entryUrl,
  String baseUrl,
  String handling,
  Principal? principal,
  CompartmentScope? compartment,
  int entryIndex,
) async {
  final requestedUri = Uri.parse('$baseUrl/$entryUrl');
  try {
    return await typeSearch(
      dbInterface,
      type,
      requestedUri.queryParametersAll,
      requestedUri: requestedUri,
      handling: handling,
      principal: principal,
      compartment: compartment,
    );
  } on SearchRefused catch (e) {
    throw BundleEntryException(
      e.statusCode,
      'Bundle entry $entryIndex: ${e.message}',
      code: e.code,
    );
  } on UnsupportedSearchModifier catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: fhir.IssueType.notSupported,
    );
  } on InvalidSearchValue catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: fhir.IssueType.invalid,
    );
  } on AmbiguousReference catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: fhir.IssueType.invalid,
    );
  } on ValueSetRefusal catch (e) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${e.message}',
      code: valueSetIssue(e),
    );
  }
}

/// A type-level DELETE inside a Bundle: the conditional delete, bounded at
/// [kMaxConditionalDeletes] matches as `DELETE /[type]?…` is (more is a
/// 412), inside [compartment] when the caller's delete of the type is
/// confined. Returns the ids deleted.
Future<List<String>> _entryConditionalDelete(
  FhirAntDb dbInterface,
  fhir.R4ResourceType type,
  Map<String, List<String>> query,
  CompartmentScope? compartment,
  int entryIndex,
  Principal? principal,
) async {
  _refuseUnreachable(principal, dbInterface, '$type', query, entryIndex);
  final parsed = SearchParameterParser.parseQueryParameters(query);
  final searchParams = parsed.searchParams;
  if (searchParams == null || searchParams.isEmpty) {
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: a DELETE without an id needs search '
      'criteria (conditional delete)',
    );
  }
  final matches = await dbInterface.search(
    resourceType: type,
    searchParameters: searchParams,
    count: kMaxConditionalDeletes + 1,
    compartment: compartment,
  );
  if (matches.length > kMaxConditionalDeletes) {
    throw BundleEntryException(
      412,
      'Bundle entry $entryIndex: conditional delete matches more than '
      '$kMaxConditionalDeletes resources; narrow the criteria',
      code: fhir.IssueType.tooCostly,
    );
  }
  for (final r in matches) {
    final refused = await deleteRefusal(
      principal,
      '$type',
      r.id!.valueString!,
      dbInterface,
    );
    if (refused != null) {
      throw await _refusalOf(forbidden(refused), entryIndex);
    }
  }
  final deleted = <String>[];
  for (final r in matches) {
    if (await dbInterface.deleteResource(type, r.id!.valueString!)) {
      deleted.add(r.id!.valueString!);
    }
  }
  return deleted;
}

/// Lets the server decide a `Subscription`'s status before it is stored.
///
/// R4 subscription.html gives the server that call: a client creates one as
/// `requested`, and the server moves it to `active` or `error`. Without this a
/// Bundle was a way to store a subscription the server had never validated,
/// which the single-resource endpoints do not allow. Any other resource passes
/// through untouched.
///
/// The same rules as the REST handlers' `storeRefusal`: a rest-hook
/// Subscription is system authority's to create or change, and an
/// AuditEvent is a device's own log entry, validated (auth/audit_feed.dart).
Future<fhir.Resource> _activated(
  fhir.Resource resource,
  SubscriptionService subscriptions,
  Principal? principal,
  int entryIndex,
  FhirAntDb dbInterface, {
  bool creating = false,
  BundledRecords bundled = BundledRecords.none,
}) async {
  final refused = await storeRefusal(
    principal,
    resource,
    db: dbInterface,
    creating: creating,
    bundled: bundled,
  );
  if (refused != null) {
    throw await _refusalOf(refused, entryIndex);
  }
  // A device's log entry (auth/audit_feed.dart): IHE ITI-20 "shall
  // validate Resources included in it".
  if (resource is fhir.AuditEvent) {
    final invalid = await auditEventInvalid(dbInterface, resource);
    if (invalid != null) {
      throw await _refusalOf(invalid, entryIndex);
    }
  }
  // REVIEW-2026-10-17 finding 8 (utils/unknown_codes.dart).
  final unknown = unknownRequiredCodes(resource);
  if (unknown.isNotEmpty) {
    // The REST routes' code for the same refusal (resource_handler.dart).
    throw BundleEntryException(
      400,
      'Bundle entry $entryIndex: ${unknownCodesMessage(unknown)}',
      code: fhir.IssueType.codeInvalid,
    );
  }
  return resource is fhir.Subscription
      ? await subscriptions.activate(resource, principal: principal)
      : resource;
}

/// Sends notifications for the writes a Bundle made, once they are durable.
///
/// Every version written goes to the R4 criteria Subscriptions, as each
/// always did. A live Subscription ([LiveUpdates]) hears of a record once
/// per Bundle, its last change in it: a sync's history Bundle writes every
/// version of a record (upper_side.dart), and a phone takes the newest
/// (review of 2026-12-21: three versions would have been three events).
/// A delete that removed a record goes to live Subscriptions alone.
Future<void> _notify(
  SubscriptionService subscriptions,
  List<_BundleOperation> operations,
  Principal? principal,
) async {
  final last = <String, int>{};
  for (final (i, operation) in operations.indexed) {
    final key = _writtenIdentity(operation);
    if (key != null) last[key] = i;
  }
  for (final (i, operation) in operations.indexed) {
    final key = _writtenIdentity(operation);
    final newest = key != null && last[key] == i;
    final resource = operation.notifiableResource;
    if (resource != null) {
      await subscriptions.onResourceChanged(
        resource,
        newest: newest,
        writtenBy: principal,
      );
    } else if (operation.method == fhir.HTTPVerb.dELETE &&
        operation.deletedResource != null) {
      if (newest) {
        await subscriptions.onResourceDeleted(
          operation.resourceType.toString(),
          operation.resourceId!,
          writtenBy: principal,
        );
      } else if (operation.resourceType.toString() == 'Subscription') {
        // Made again later in the Bundle: forgotten here, in order, so the
        // new write records its own owner.
        await subscriptions.subscriptionDeleted(operation.resourceId!);
      }
    }
    for (final id in operation.conditionallyDeleted) {
      await subscriptions.onResourceDeleted(
        operation.resourceType.toString(),
        id,
        writtenBy: principal,
      );
    }
  }
}

/// `[type]/[id]` of the resource [operation] changed, or null when it
/// changed none: a GET or HEAD, a conditional create that found its match
/// (answered 200, nothing written), or a conditional delete with no id.
/// Whether [json] holds a conditional reference (`Type?criteria`) anywhere,
/// which [_resolveConditionalReferences] would answer with a search.
bool _hasConditionalReference(Object? json) {
  if (json is List) return json.any(_hasConditionalReference);
  if (json is! Map) return false;
  for (final e in json.entries) {
    final v = e.value;
    if (e.key == 'reference' && v is String) {
      if (_conditionalReference.hasMatch(v)) return true;
    } else if (_hasConditionalReference(v)) {
      return true;
    }
  }
  return false;
}

/// Creates in a transaction that are saved together, with one
/// `saveResourceList` call, instead of one `saveResource` each.
///
/// Measured 2026-10-28 (`tool/review_2026-10-17/bundle_statements_probe.tsv`):
/// a 2,000-entry transaction made about 10,000 trips to the store, five per
/// entry, and took 1.3 s with SQLite on the serving isolate and 2.2-2.3 s on
/// a background one; 2,000 saves one at a time took 1.5-1.9 s on the
/// background store and one list save 0.56-1.23 s (`round_trip_probe.tsv`).
///
/// A held create has been checked and prepared as any create is, and made
/// no read on the way. [save] runs before any entry that may read and at the
/// end, so every read in the transaction sees every write before it, as
/// when each create was saved at once. The ids were assigned before the
/// transaction began, so a held create's reference targets are known.
class _HeldCreates {
  _HeldCreates(this.db, this.baseUrl, this.urnMap, this.record);

  final FhirAntDb db;
  final String baseUrl;
  final Map<String, String> urnMap;
  final void Function(int index, _BundleOperation operation) record;
  final List<
      ({
        int index,
        fhir.Resource resource,
        String resourceType,
        fhir.R4ResourceType resourceTypeEnum,
        String fullUrl,
      })> _held = [];

  /// The most creates held before they are saved. Held without a limit,
  /// a 2,000-entry Bundle's index rows were worked out in one stretch on
  /// the serving isolate and other requests waited 221-228 ms; saving
  /// every 50, 100 or 250 they waited 67-82 ms, as before held creates
  /// (`tool/review_2026-10-17/held_limit_sweep.tsv`). 100 is from that
  /// range, not a specification number.
  static const limit = 100;

  Future<void> hold({
    required int index,
    required fhir.Resource resource,
    required String resourceType,
    required fhir.R4ResourceType resourceTypeEnum,
    required String fullUrl,
  }) async {
    _held.add(
      (
        index: index,
        resource: resource,
        resourceType: resourceType,
        resourceTypeEnum: resourceTypeEnum,
        fullUrl: fullUrl,
      ),
    );
    if (_held.length >= limit) await save();
  }

  /// Saves what is held and records each entry's operation, in the order
  /// held. A store failure is thrown as [_HeldSaveFailed], naming the first
  /// held entry.
  Future<void> save() async {
    if (_held.isEmpty) return;
    final batch = List.of(_held);
    _held.clear();
    final List<fhir.Resource> saved;
    try {
      saved = await db.saveResourceList([for (final h in batch) h.resource]);
    } catch (e) {
      throw _HeldSaveFailed(batch.first.index, e);
    }
    for (var k = 0; k < batch.length; k++) {
      final h = batch[k];
      final resource = saved[k];
      if (h.fullUrl.startsWith('urn:uuid:') && !urnMap.containsKey(h.fullUrl)) {
        urnMap[h.fullUrl] = '${h.resourceType}/${resource.id}';
      }
      record(
        h.index,
        _operationOf(
          method: fhir.HTTPVerb.pOST,
          resourceType: h.resourceType,
          resourceTypeEnum: h.resourceTypeEnum,
          resourceId: null,
          resultResource: resource,
          status: '201',
          // The Location the create path above builds.
          location: '$baseUrl/${h.resourceType}/${resource.id}/_history/'
              '${resource.meta?.versionId?.valueString ?? '1'}',
          baseUrl: baseUrl,
          createdResource: resource,
        ),
      );
    }
  }
}

/// A held create's save failed; [index] is the first held entry.
class _HeldSaveFailed implements Exception {
  _HeldSaveFailed(this.index, this.cause);
  final int index;
  final Object cause;
  @override
  String toString() => 'held creates from entry $index: $cause';
}

String? _writtenIdentity(_BundleOperation operation) {
  final id = operation.resourceId;
  if (id == null) return null;
  switch (operation.method) {
    case fhir.HTTPVerb.gET:
    case fhir.HTTPVerb.hEAD:
      return null;
    case fhir.HTTPVerb.pOST:
      if (operation.createdResource == null) return null;
    default:
      break;
  }
  return '${operation.resourceType}/$id';
}

class _BundleOperation {
  _BundleOperation({
    required this.method,
    required this.resourceType,
    required this.resourceId,
    required this.resultEntry,
    this.previousResource,
    this.createdResource,
    this.deletedResource,
    this.conditionallyDeleted = const [],
    this.notifiableResource,
    this.subjectBeforeDelete,
    this.tombstoneVersionId,
  });
  final fhir.HTTPVerb method;
  final fhir.R4ResourceType resourceType;
  final String? resourceId;
  final fhir.BundleEntry resultEntry;
  final fhir.Resource? previousResource;
  final fhir.Resource? createdResource;
  final fhir.Resource? deletedResource;

  /// For a conditional delete (a DELETE with a query and no id), the ids
  /// it deleted.
  final List<String> conditionallyDeleted;

  /// The resource as saved, for a create or an update, and null for a delete.
  ///
  /// R4 subscription.html: "there is no notification when a resource is
  /// deleted", so a delete deliberately leaves this null and nothing is sent.
  final fhir.Resource? notifiableResource;

  /// For a delete, the Patient id the deleted resource belonged to, read
  /// before the delete so the audit record can still name the subject.
  final String? subjectBeforeDelete;

  /// For a delete a sync made, its tombstone's version id
  /// ([SyncWrittenHook]); null otherwise.
  final String? tombstoneVersionId;
}

/// Exception for bundle entry processing that carries an HTTP status code.
class BundleEntryException implements Exception {
  BundleEntryException(this.statusCode, this.message, {this.code});
  final int statusCode;
  final String message;

  /// The OperationOutcome issue code, the one the REST route answers for
  /// the same refusal; null where only [statusCode] is known
  /// ([issueTypeForStatus]). R4B operationoutcome-definitions.html (read
  /// 2026-12-19), issue.code: "The system that creates an OperationOutcome
  /// SHALL choose the most applicable code from the IssueType value set".
  final fhir.IssueType? code;

  @override
  String toString() => message;
}

/// Entry [entryIndex]'s refusal from the REST answer [response]: its
/// status, the OperationOutcome's diagnostics and its first issue's code,
/// the same words and code the REST route would have given.
Future<BundleEntryException> _refusalOf(
  Response response,
  int entryIndex,
) async {
  final body = await response.readAsString();
  var diagnostics = body;
  fhir.IssueType? code;
  try {
    final issues = (jsonDecode(body) as Map<String, dynamic>)['issue'];
    if (issues is List) {
      final each = issues.whereType<Map<String, dynamic>>().toList();
      final said =
          each.map((i) => i['diagnostics']).whereType<String>().toList();
      if (said.isNotEmpty) diagnostics = said.join('; ');
      if (each.isNotEmpty && each.first['code'] is String) {
        code = issueTypeOfCode(each.first['code'] as String);
      }
    }
  } on FormatException {
    // Not JSON: the body as it is.
  }
  return BundleEntryException(
    response.statusCode,
    'Bundle entry $entryIndex: $diagnostics',
    code: code,
  );
}

/// The patient a record deleted here was about, for the access log of a
/// second tombstone (`FhirAntDb.addTombstoneOverDelete`): its index rows,
/// which `subjectOfCare` reads, went with the first delete, so its last
/// version before the delete is indexed again ([subjectOfCareOf]).
Future<String?> _subjectOfDeleted(
  FhirAntDb db,
  fhir.R4ResourceType type,
  String id,
) async {
  if (type == fhir.R4ResourceType.Patient) return id;
  for (final e in await db.getHistory(type, id)) {
    if (e.deleted) continue;
    final resource = e.resource;
    return resource == null ? null : subjectOfCareOf(resource);
  }
  return null;
}

/// Whether a sync read the record of entry [entryIndex] as not held
/// ([syncExpectAbsentKey]).
bool _syncExpectsAbsent(Map<String, Object?> context, int entryIndex) =>
    context[syncWrittenHookKey] is SyncWrittenHook &&
    context[syncExpectAbsentKey] is Set<int> &&
    (context[syncExpectAbsentKey]! as Set<int>).contains(entryIndex);

/// The refusal of an entry whose record a sync read as not held, and is
/// held now: the sync reads again.
BundleEntryException _heldMeanwhile(int entryIndex, String type, String id) =>
    BundleEntryException(
      412,
      'Bundle entry $entryIndex: $type/$id is held now, and was not when '
      'the sync read it',
      code: fhir.IssueType.conflict,
    );
