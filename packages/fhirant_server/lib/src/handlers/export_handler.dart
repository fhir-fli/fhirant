import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_bulk/fhir_r4_bulk.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/search_reach.dart';
import 'package:fhirant_server/src/utils/export_file_crypto.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:fhirant_server/src/utils/search_page.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart' show specTag;
import 'package:fhirant_server/src/utils/stored_resource.dart';
import 'package:shelf/shelf.dart';
import 'package:uuid/uuid.dart';

/// Export job ids are UUIDs (see [exportKickoffHandler]). Anything else in a
/// `jobId` path segment is rejected so it can never traverse the export dir.
final _jobIdPattern = RegExp(
  '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
  r'[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);

bool _isValidJobId(String jobId) => _jobIdPattern.hasMatch(jobId);

/// The export jobs a server is running, so that stopping it can end them
/// first.
///
/// A job runs after its kick-off is answered, and nothing held it: a server
/// stopped mid-export closed the store under the job, which then failed on
/// its next read and left its directory half-written, and a test's tearDown
/// deleted the export directory while a job was still creating a file in it
/// ("Directory not empty, errno = 39", 1 run in 40 under load,
/// `tool/review_2026-10-17/errno39/repeat_authz.tsv`).
class ExportJobs {
  final Set<Future<void>> _running = {};
  bool _stopping = false;

  /// Whether [stop] has been called. A job checks this where it checks for
  /// its own cancellation, between resource types.
  bool get stopping => _stopping;

  /// How many jobs are running.
  int get running => _running.length;

  /// Holds [job], which must not throw, until it completes.
  void hold(Future<void> job) {
    _running.add(job);
    unawaited(job.whenComplete(() => _running.remove(job)));
  }

  /// Asks every running job to end at its next check and waits for them.
  /// A job ended this way is failed, so its status request answers why
  /// (Bulk Data export.html: an error status carries an OperationOutcome);
  /// the type being written when this is called is finished first.
  Future<void> stop() async {
    _stopping = true;
    await Future.wait(_running.toList());
  }
}

/// The reason a job ended by [ExportJobs.stop] is failed with.
const exportStoppedMessage =
    'The server stopped before the export finished; kick it off again';

/// Whether the job ends here: the server is stopping ([ExportJobs.stop]),
/// so the job is failed, or its client cancelled it. Either way its
/// directory is removed.
Future<bool> _jobEnds(
  FhirAntDb dbInterface,
  String jobId,
  String exportDir,
  ExportJobs? jobs,
) async {
  if (jobs?.stopping ?? false) {
    await _failJob(dbInterface, jobId, exportStoppedMessage);
    await _removeJobDir(exportDir, jobId);
    return true;
  }
  final current = await dbInterface.getExportJob(jobId);
  if (current == null || current.status == 'cancelled') {
    await _removeJobDir(exportDir, jobId);
    return true;
  }
  return false;
}

/// The file items stored on a job (`outputJson`/`errorJson`), as the
/// manifest's items.
List<BulkExportFile> _files(String? json) => json == null
    ? const []
    : [
        for (final item in jsonDecode(json) as List<dynamic>)
          BulkExportFile.fromJson(item as Map<String, dynamic>),
      ];

/// The OperationOutcome a failed job answers its status request with: the
/// issues of every OperationOutcome stored on the job (`_failJob`,
/// `FhirAntDb.failStaleExportJobs`), or one saying only that it failed.
Map<String, dynamic> _failureOutcome(String? errorJson) {
  final issues = <dynamic>[
    if (errorJson != null)
      for (final outcome in jsonDecode(errorJson) as List<dynamic>)
        ...?(outcome as Map<String, dynamic>)['issue'] as List<dynamic>?,
  ];
  return {
    'resourceType': 'OperationOutcome',
    'issue': issues.isNotEmpty
        ? issues
        : [
            {
              'severity': 'error',
              'code': 'exception',
              'diagnostics': 'The export failed',
            },
          ],
  };
}

/// Writes [lines] to [filePath] as they arrive, as an NDJSON stream
/// encrypted under [key] (`ExportFileCrypto`: the files stay on disk until
/// they expire, and used to stay in the clear, REVIEW-2026-09-17 A8), and
/// returns how many lines were written. The NDJSON is produced by
/// `NdjsonStream.write` into a pipe the cipher reads, so the file, not the
/// heap, holds the output.
Future<int> _writeNdjsonFile(
  String filePath,
  Stream<String> lines,
  Uint8List key,
  fhir.R4ResourceType resourceType,
) async {
  final file = File(filePath);
  await file.parent.create(recursive: true);
  final plain = StreamController<List<int>>();
  final sink = _CountingSink(plain);
  final out = file.openWrite();
  // One file per type in a job, so the type's index tells the job's files
  // apart under the job's one key.
  final encrypting = ExportFileCrypto.encrypt(
    plain.stream,
    out,
    key,
    fileNumber: resourceType.index,
  );
  try {
    final count = await NdjsonStream.write(lines, sink);
    await plain.close();
    await encrypting;
    return count;
  } finally {
    await plain.close();
    await out.close();
  }
}

/// A `StringSink` that feeds a byte stream, for `NdjsonStream.write`.
class _CountingSink implements StringSink {
  _CountingSink(this._out);
  final StreamController<List<int>> _out;

  @override
  void write(Object? object) => _out.add(utf8.encode('$object'));

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => write(String.fromCharCode(charCode));

  @override
  void writeln([Object? object = '']) => write('$object\n');
}

/// Handler for `GET /$export` (system-level), `GET /Patient/$export` (patient-level),
/// and `GET /Group/<id>/$export` (group-level).
///
/// Validates the Prefer header, parses query parameters, creates an export job,
/// and spawns a background future to process the export.
Future<Response> exportKickoffHandler(
  Request request,
  FhirAntDb dbInterface,
  String exportDir, {
  String exportLevel = 'system',
  String? patientId,
  String? groupId,
  ExportJobs? jobs,
}) async {
  try {
    // 1. Validate Prefer: respond-async header
    final prefer = request.headers['prefer'] ?? '';
    if (!prefer.contains('respond-async')) {
      return outcome(
        400,
        fhir.IssueType.processing,
        'Bulk data export requires the Prefer: respond-async header.',
      );
    }

    // 2. The kick-off parameters (fhir_r4_bulk's BulkExportKickoff): a
    // repeated `_type` and a comma-delimited one are the same list, which
    // export.html requires and `queryParameters['_type']` (the last value
    // only) did not give; `_since` and `_typeFilter` are checked as parsed.
    final BulkExportKickoff kickoff;
    try {
      kickoff = BulkExportKickoff.fromQuery(request.url.queryParametersAll);
    } on FormatException catch (e) {
      return outcome(400, fhir.IssueType.processing, e.message);
    }
    if (!kickoff.outputFormatSupported) {
      return outcome(
        400,
        fhir.IssueType.processing,
        'Unsupported _outputFormat: ${kickoff.outputFormat}. '
        'Supported formats: ${bulkOutputFormats.join(', ')}',
      );
    }
    // Bulk Data 2.0.0 export.html "Query Parameters" (read 2026-09-08): "A
    // server that is unable to support _elements SHOULD return an error and
    // FHIR OperationOutcome resource so the client can re-submit a request
    // omitting the _elements parameter. When a Prefer: handling=lenient
    // header is included in the request, the server MAY process the request
    // instead of returning an error." The same sentence stands for `patient`
    // and `includeAssociatedData`. These used to be parsed and ignored, so
    // `?patient=Patient/p1` ran a full export (REVIEW-2026-09-08 row 29).
    final unsupported = <String>[
      if (kickoff.elements.isNotEmpty) '_elements',
      if (kickoff.patients.isNotEmpty) 'patient',
      if (kickoff.includeAssociatedData.isNotEmpty) 'includeAssociatedData',
    ];
    final prefersLenient =
        (request.headers['prefer'] ?? '').contains('handling=lenient');
    if (unsupported.isNotEmpty && !prefersLenient) {
      return outcome(
        400,
        fhir.IssueType.processing,
        'This server does not support ${unsupported.join(', ')}; omit the '
        'parameter, or send Prefer: handling=lenient to have it ignored.',
      );
    }
    for (final filter in kickoff.typeFilters) {
      if (!filter.resourceTypeKnown(const R4BulkModel())) {
        return outcome(
          400,
          fhir.IssueType.processing,
          'Invalid resource type in _typeFilter: ${filter.resourceType}',
        );
      }
      // A _typeFilter is a search; its chains read other types (R4B
      // security.html 6.1.0.5.1; REVIEW-2026-10-17 finding 6).
      final unreachable = unsearchableTypesReachedBy(
        Principal.of(request),
        dbInterface,
        filter.resourceType,
        Uri(query: filter.query).queryParametersAll,
      );
      if (unreachable.isNotEmpty) {
        return outcome(
          403,
          fhir.IssueType.forbidden,
          unsearchableTypesMessage(unreachable),
        );
      }
    }
    // The access log is written for nobody who may not read it
    // ([Principal.mayReadAuditLog]), whatever `_type` says: a `*` scope does
    // not cover it. Bulk Data STU2 export.html (hl7.org/fhir/uv/bulkdata/
    // STU2, read 2026-12-19): "The FHIR server SHALL limit the data
    // returned to only those FHIR resources for which the client is
    // authorized", and with `_type` omitted "the server SHALL return all
    // supported resources within the scope of the client authorization".
    // Kept with the job (ExportJob.withoutTypes): the worker reads the
    // store's types when it runs, after this check. A system-scoped app's
    // export used to write the log to disk.
    final principal = Principal.of(request);
    final compartmentTypes = <String>{
      'Patient',
      ...compartmentDefinitions['Patient']!.keys,
    };
    final withoutTypes = <String>{
      if (principal != null && !principal.may('AuditEvent', 'r')) 'AuditEvent',
    };
    // A system export's named types must be readable: they went unchecked,
    // so a system-scoped app had the log by naming it (review of
    // 2026-12-19). Patient and Group exports are checked in step 3.
    if (principal != null && exportLevel == 'system') {
      final unreadable = principal.unauthorizedTypes(kickoff.types, 'r');
      if (unreadable.isNotEmpty) {
        return forbidden(
          'Insufficient scope to export ${unreadable.join(', ')}.',
        );
      }
    }
    final typeParam = kickoff.types.isEmpty ? null : kickoff.types.join(',');
    final since = kickoff.since;
    final typeFilterParams = [
      for (final filter in kickoff.typeFilters) filter.toString(),
    ];

    // 3. The caller must be able to read every type the job will write.
    // The middleware checked the FIRST path segment only, so `user/Group.r`
    // alone started `Group/[id]/$export` and the worker wrote every
    // Patient-compartment type to disk (REVIEW-2026-09-08 row 12); the
    // system-level export is admin/system-scoped in the middleware. The
    // export is not confined to a compartment, so a type the caller may
    // read only inside a patient compartment counts as one it may not read.
    // A type named in `_type` that it may not read is refused. With `_type`
    // omitted, those types are left out (ExportJob.withoutTypes), as Bulk
    // Data STU2 export.html requires (read 2026-12-27, verbatim): "If this
    // parameter is omitted, the server SHALL return all supported resources
    // within the scope of the client authorization". (It used to refuse:
    // a registration clerk could not export the patients they may read;
    // roles audit 2026-12-27.)
    if (principal != null && exportLevel != 'system') {
      bool exportable(String t) =>
          principal.may(t, 'r') && principal.compartmentFor(t, 'r') == null;
      if (kickoff.types.isEmpty) {
        final wanted = compartmentTypes.difference(withoutTypes);
        withoutTypes.addAll(wanted.where((t) => !exportable(t)));
        if (wanted.every((t) => !exportable(t))) {
          return forbidden(
            'This token may export none of the types in the patient '
            'compartment: a patient-scoped token cannot run a bulk export, '
            'which is not confined to the patient compartment.',
          );
        }
      } else {
        final wanted = compartmentTypes.intersection(kickoff.types.toSet());
        final unreadable = principal.unauthorizedTypes(wanted, 'r');
        if (unreadable.isNotEmpty) {
          return forbidden(
            'Insufficient scope to export ${unreadable.join(', ')}.',
          );
        }
        if (wanted.any((t) => principal.compartmentFor(t, 'r') != null)) {
          return forbidden(
            'A patient-scoped token cannot run a bulk export: the export is '
            'not confined to the patient compartment.',
          );
        }
      }
    }

    // 5. Validate group-level: ensure the Group resource exists
    if (exportLevel == 'group' && groupId != null) {
      final lookup = await lookupStored(request, dbInterface, 'Group', groupId);
      if (lookup is! StoredFound) return lookupRefusal(lookup);
    }

    // 6. Create the export job
    final jobId = const Uuid().v4();
    final transactionTime = DateTime.now().toUtc();
    final requestUrl = request.requestedUri.toString();

    await dbInterface.createExportJob(
      jobId: jobId,
      status: 'pending',
      requestUrl: requestUrl,
      transactionTime: transactionTime,
      resourceTypes: typeParam,
      since: since,
      exportLevel: exportLevel,
      patientId: patientId,
      groupId: groupId,
      typeFilters:
          typeFilterParams.isNotEmpty ? jsonEncode(typeFilterParams) : null,
      // The owner: the status, file and cancel routes are answered to this
      // account and to system authority, and to nobody else.
      requestedBy: principal?.ownerKey,
      // The key its files on disk are written under, held here inside the
      // encrypted store and nowhere else.
      fileKey: base64Encode(ExportFileCrypto.newKey()),
      withoutTypes: withoutTypes.isEmpty ? null : withoutTypes.join(','),
    );

    // 7. Spawn background processing, held by [jobs] so a stop can end it
    final job = _processExport(dbInterface, jobId, exportDir, request, jobs)
        .catchError((Object e, StackTrace st) {
      FhirantLogging().logError('Export job $jobId failed', e, st);
    });
    if (jobs != null) {
      jobs.hold(job);
    } else {
      unawaited(job);
    }

    // 8. Return 202 Accepted with Content-Location
    final baseUrl = baseUrlOf(request.requestedUri);
    final statusUrl = '$baseUrl/\$export-poll-status/$jobId';

    FhirantLogging().logInfo(
      'Bulk export job $jobId kicked off ($exportLevel level)',
    );

    return Response(
      202,
      headers: {
        'Content-Location': statusUrl,
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'message': 'Export job accepted',
        'jobId': jobId,
      }),
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Error in export kick-off', e, stackTrace);
    return outcome(500, fhir.IssueType.processing, 'Internal error');
  }
}

/// A 403 unless the caller is the account that kicked [job] off or holds
/// system authority (admin role or a `system/` scope), or null. The three
/// job routes used to be admin-only, so a clinician who started
/// `Patient/$export` could never collect it (REVIEW-2026-09-08 row 12).
Response? _refuseUnlessOwner(Request request, ExportJob job) {
  final principal = Principal.of(request);
  if (principal == null || principal.isSystem) return null;
  if (job.requestedBy == principal.ownerKey) return null;
  return forbidden('This export job belongs to another account.');
}

/// Handler for `GET /$export-poll-status/<jobId>`.
///
/// Returns 202 while in-progress, 200 with manifest when complete,
/// 500 with error details on failure, or 404 if not found.
Future<Response> exportStatusHandler(
  Request request,
  FhirAntDb dbInterface,
  String jobId, {
  Duration retention = kExportRetention,
}) async {
  try {
    final job = await dbInterface.getExportJob(jobId);
    if (job == null) {
      return outcome(
        404,
        fhir.IssueType.notFound,
        'Export job not found: $jobId',
      );
    }
    final refused = _refuseUnlessOwner(request, job);
    if (refused != null) return refused;

    switch (job.status) {
      case 'pending':
      case 'in_progress':
        return Response(
          202,
          headers: {
            'X-Progress': job.status == 'pending' ? 'Queued' : 'Exporting...',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({'status': job.status}),
        );

      case 'completed':
        final manifest = BulkExportManifest(
          transactionTime: job.transactionTime,
          request: job.requestUrl,
          requiresAccessToken: true,
          output: _files(job.outputJson),
          error: _files(job.errorJson),
        ).toJson();
        // Bulk Data v2.0.0 export.html "Response - Complete Status", read
        // 2026-09-08: "The server SHOULD return an Expires header indicating
        // when the files listed will no longer be available for access."
        // The files go when the sweep runs after `completedAt + retention`;
        // this used to name the completion time itself, a date already past.
        final expires = job.completedAt?.add(retention);
        return Response.ok(
          jsonEncode(manifest),
          headers: {
            'Content-Type': 'application/json',
            if (expires != null) 'Expires': HttpDate.format(expires.toUtc()),
          },
        );

      case 'error':
        // Bulk Data v2.0.0 export.html, section "Bulk Data Status Request",
        // read whole 2026-09-08, verbatim: "In the case that errors prevent
        // the export from completing, the server SHOULD respond with a FHIR
        // OperationOutcome resource in JSON format." and, under "Response -
        // Error Status", verbatim: "Content-Type header of
        // application/fhir+json when body is a FHIR OperationOutcome
        // resource". This used to answer with a manifest whose `error`
        // array held the OperationOutcomes inline, which is neither the
        // error body nor the manifest's file-item shape.
        return Response(
          500,
          body: jsonEncode(_failureOutcome(job.errorJson)),
          headers: {'Content-Type': 'application/fhir+json'},
        );

      case 'cancelled':
        return outcome(
          404,
          fhir.IssueType.notFound,
          'Export job was cancelled: $jobId',
        );

      default:
        return outcome(
          500,
          fhir.IssueType.processing,
          'Unknown job status: ${job.status}',
        );
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError('Error in export status poll', e, stackTrace);
    return outcome(500, fhir.IssueType.processing, 'Internal error');
  }
}

/// The name of a file an export job writes: `<type>.ndjson`.
final _exportFileName = RegExp(r'^[A-Za-z]+\.ndjson$');

/// Handler for `GET /$export-file/<jobId>/<fileName>`.
///
/// Serves an NDJSON file from disk.
Future<Response> exportFileHandler(
  Request request,
  FhirAntDb dbInterface,
  String exportDir,
  String jobId,
  String fileName,
) async {
  try {
    // Validate both path segments to prevent traversal out of the export dir.
    if (!_isValidJobId(jobId)) {
      return outcome(400, fhir.IssueType.processing, 'Invalid job id');
    }
    // The only names a job writes are `<type>.ndjson`; anything else is
    // refused, so the name echoed in Content-Disposition below needs no
    // escaping (ASVS 5.0.0 V5.4.1-2).
    if (!_exportFileName.hasMatch(fileName)) {
      return outcome(400, fhir.IssueType.processing, 'Invalid file name');
    }
    final job = await dbInterface.getExportJob(jobId);
    if (job == null) {
      return outcome(
        404,
        fhir.IssueType.notFound,
        'Export job not found: $jobId',
      );
    }
    final refused = _refuseUnlessOwner(request, job);
    if (refused != null) return refused;

    final filePath = '$exportDir/$jobId/$fileName';
    final file = File(filePath);
    if (!file.existsSync()) {
      return outcome(
        404,
        fhir.IssueType.notFound,
        'Export file not found: $fileName',
      );
    }
    final fileKey = job.fileKey;

    // Streamed from disk and decrypted frame by frame (the file used to be
    // read into one String per download, REVIEW-2026-09-06 finding 34).
    // The plaintext's length comes from the frame headers, and the first
    // frame is checked before the response starts, so a file that is not
    // the job's is a refusal, not a 200 that stops short; a later frame
    // that fails ends the body early, which the client sees as a transfer
    // short of its Content-Length.
    final key = base64Decode(fileKey);
    final int length;
    final List<int>? first;
    final iterator = StreamIterator(
      ExportFileCrypto.decrypt(file.openRead(), key),
    );
    try {
      final raf = await file.open();
      try {
        length = await ExportFileCrypto.plaintextLength(raf);
      } finally {
        await raf.close();
      }
      first = await iterator.moveNext() ? iterator.current : null;
    } on ExportFileCorrupt catch (e) {
      FhirantLogging().logError('Export file $jobId/$fileName: $e');
      return outcome(
        500,
        fhir.IssueType.processing,
        'The export file on disk is not the file the job wrote: $e',
      );
    }
    Stream<List<int>> rest() async* {
      if (first != null) yield first;
      while (await iterator.moveNext()) {
        yield iterator.current;
      }
    }

    return Response.ok(
      rest(),
      headers: {
        'Content-Type': 'application/fhir+ndjson',
        'Content-Length': '$length',
        // ASVS 5.0.0 V5.4.1 (read 2026-10-21): "specifies a filename in the
        // Content-Disposition header field in the response"; RFC 6266 4.1
        // form, the name a quoted-string of letters and `.ndjson`.
        'Content-Disposition': 'attachment; filename="$fileName"',
      },
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Error serving export file', e, stackTrace);
    return outcome(500, fhir.IssueType.processing, 'Internal error');
  }
}

/// Handler for `DELETE /$export-poll-status/<jobId>`.
///
/// Cancels an in-progress job, deletes files, and removes the job row.
Future<Response> exportDeleteHandler(
  Request request,
  FhirAntDb dbInterface,
  String exportDir,
  String jobId,
) async {
  try {
    // Defence in depth: this handler deletes a directory built from jobId.
    // The DB lookup below already gates on a real job, but reject a malformed
    // id outright so the path can never traverse the export dir.
    if (!_isValidJobId(jobId)) {
      return outcome(400, fhir.IssueType.processing, 'Invalid job id');
    }
    final job = await dbInterface.getExportJob(jobId);
    if (job == null) {
      return outcome(
        404,
        fhir.IssueType.notFound,
        'Export job not found: $jobId',
      );
    }
    final refused = _refuseUnlessOwner(request, job);
    if (refused != null) return refused;

    // Mark as cancelled. A job that is still running keeps its row: the
    // worker sees `cancelled` at its next check, stops, and removes its own
    // directory, and the hourly sweep removes the row after the retention
    // period. Deleting the row and the directory here while the worker was
    // writing left files nobody owned until the sweep (REVIEW-2026-09-08
    // row 39). A finished job is removed at once.
    final running = job.status == 'pending' || job.status == 'in_progress';
    await dbInterface.updateExportJob(
      jobId,
      status: 'cancelled',
      completedAt: DateTime.now().toUtc(),
    );
    final jobDir = Directory('$exportDir/$jobId');
    if (!running) {
      if (jobDir.existsSync()) {
        await jobDir.delete(recursive: true);
      }
      await dbInterface.deleteExportJob(jobId);
    }

    FhirantLogging().logInfo('Export job $jobId cancelled and cleaned up');

    return Response(202, body: '');
  } catch (e, stackTrace) {
    FhirantLogging().logError('Error deleting export job', e, stackTrace);
    return outcome(500, fhir.IssueType.processing, 'Internal error');
  }
}

/// Removes a job's output directory, if it exists; the worker's own
/// clean-up when it finds the job cancelled.
Future<void> _removeJobDir(String exportDir, String jobId) async {
  final dir = Directory('$exportDir/$jobId');
  if (dir.existsSync()) await dir.delete(recursive: true);
}

/// Background worker that processes an export job.
///
/// Iterates over resource types, queries the DB, and writes NDJSON files.
Future<void> _processExport(
  FhirAntDb dbInterface,
  String jobId,
  String exportDir,
  Request request,
  ExportJobs? jobs,
) async {
  try {
    // Update to in_progress
    await dbInterface.updateExportJob(jobId, status: 'in_progress');

    if (await _jobEnds(dbInterface, jobId, exportDir, jobs)) return;
    final job = (await dbInterface.getExportJob(jobId))!;
    // The key this job's files are written under, minted with the job.
    final fileKey = base64Decode(job.fileKey);

    final baseUrl = baseUrlOf(request.requestedUri);
    final since = job.since;

    // Parse typeFilters from job
    List<String>? typeFilters;
    if (job.typeFilters != null) {
      typeFilters = (jsonDecode(job.typeFilters!) as List).cast<String>();
    }

    // Determine resource types to export
    List<fhir.R4ResourceType> typesToExport;
    if (job.resourceTypes != null && job.resourceTypes!.isNotEmpty) {
      typesToExport = job.resourceTypes!
          .split(',')
          .map((s) => s.trim())
          .map(fhir.R4ResourceType.fromString)
          .whereType<fhir.R4ResourceType>()
          .toList();
    } else {
      typesToExport = await dbInterface.getResourceTypes();
    }

    // The types the requester may not read, whatever `_type` said
    // (ExportJob.withoutTypes): never written.
    final without = {
      for (final t in (job.withoutTypes ?? '').split(','))
        if (t.trim().isNotEmpty) t.trim(),
    };

    final outputManifest = <Map<String, dynamic>>[];

    // Patient-level: the members of the Patient compartments, by type.
    // Bulk Data export.html, patient-level: "Obtain a detailed set of FHIR
    // resources of diverse resource types pertaining to all patients". A
    // resource of a compartment type with no patient (an Observation with
    // no subject) is not about a patient; every resource of the type used
    // to be written (REVIEW-2026-09-08 row 40).
    final patientLevel = job.exportLevel == 'patient';
    if (patientLevel) {
      // Patient-level export: restrict to Patient compartment resource types
      // (the published CompartmentDefinition, generated into fhir_r4_db, plus
      // the Patient itself).
      final compartmentTypes = {
        'Patient',
        ...compartmentDefinitions['Patient']!.keys,
      };
      if (job.resourceTypes != null && job.resourceTypes!.isNotEmpty) {
        typesToExport = typesToExport
            .where((t) => compartmentTypes.contains(t.toString()))
            .toList();
      } else {
        typesToExport = compartmentTypes
            .map(fhir.R4ResourceType.fromString)
            .whereType<fhir.R4ResourceType>()
            .toList();
        // Only export types that actually exist in the DB
        final existingTypes = await dbInterface.getResourceTypes();
        final existingSet = existingTypes.toSet();
        typesToExport = typesToExport.where(existingSet.contains).toList();
      }
    }

    if (job.exportLevel == 'group') {
      // Group-level export: export Patient compartment resources for
      // group members

      // Fetch the Group resource
      final groupResource = job.groupId != null
          ? await dbInterface.getResource(
              fhir.R4ResourceType.FhirGroup,
              job.groupId!,
            )
          : null;
      if (groupResource == null) {
        await _failJob(dbInterface, jobId, 'Group not found: ${job.groupId}');
        return;
      }

      // Extract patient member references from Group.member[*].entity
      final group = groupResource as fhir.FhirGroup;
      final patientIds = group.member
              ?.map((m) => m.entity.reference?.valueString)
              .whereType<String>()
              .where((ref) => ref.startsWith('Patient/'))
              .map((ref) => ref.substring('Patient/'.length))
              .toList() ??
          [];

      if (patientIds.isEmpty) {
        // No patient members — complete with empty output
        await dbInterface.updateExportJob(
          jobId,
          status: 'completed',
          outputJson: jsonEncode(outputManifest),
          completedAt: DateTime.now().toUtc(),
        );
        FhirantLogging().logInfo(
          'Export job $jobId completed: 0 file(s) '
          '(group has no patient members)',
        );
        return;
      }

      // Determine resource types to export (Patient compartment ∩ _type filter)
      final compartmentTypes = {
        'Patient',
        ...compartmentDefinitions['Patient']!.keys,
      };
      final typeFilter = <String>[];
      final named = job.resourceTypes != null && job.resourceTypes!.isNotEmpty;
      if (named) {
        typeFilter
          ..addAll(job.resourceTypes!.split(',').map((s) => s.trim()))
          // Only keep types that are in the Patient compartment
          ..retainWhere(compartmentTypes.contains);
      }
      // Types were named and none is a Patient-compartment type: nothing
      // to write. An empty filter below means every type, so this went on
      // to export them all (review of 2026-12-19: `_type=Medication`
      // exported the group's Patients and the access log).
      if (named && typeFilter.isEmpty) {
        await dbInterface.updateExportJob(
          jobId,
          status: 'completed',
          outputJson: jsonEncode(outputManifest),
          completedAt: DateTime.now().toUtc(),
        );
        FhirantLogging().logInfo(
          'Export job $jobId completed: 0 file(s) '
          '(no named type is in the Patient compartment)',
        );
        return;
      }

      // Aggregate resource IDs across all patient members
      final allResourceIds = <String, Set<String>>{};
      for (final patientId in patientIds) {
        if (await _jobEnds(dbInterface, jobId, exportDir, jobs)) return;

        final compartmentIds = await dbInterface.compartmentMembers(
          CompartmentScope('Patient', patientId),
          types: typeFilter.isNotEmpty ? typeFilter : null,
          since: since,
        );

        for (final entry in compartmentIds.entries) {
          allResourceIds.putIfAbsent(entry.key, () => {}).addAll(entry.value);
        }
      }

      // Always include Patient resources for the group members
      final shouldIncludePatient =
          typeFilter.isEmpty || typeFilter.contains('Patient');
      if (shouldIncludePatient) {
        allResourceIds
            .putIfAbsent('Patient', () => {})
            .addAll(patientIds.toSet());
      }

      // The Provenance of what is exported ([_provenanceAbout]).
      if (typeFilter.isEmpty || typeFilter.contains('Provenance')) {
        final members = {
          for (final e in allResourceIds.entries)
            for (final id in e.value) '${e.key}/$id',
          for (final id in patientIds) 'Patient/$id',
        };
        final about = await _provenanceAbout(
          dbInterface,
          (type, id) async => members.contains('$type/$id'),
        );
        if (about.isNotEmpty) {
          allResourceIds.putIfAbsent('Provenance', () => {}).addAll(about);
        }
      }

      // Fetch and write NDJSON files per resource type
      for (final entry in allResourceIds.entries) {
        if (await _jobEnds(dbInterface, jobId, exportDir, jobs)) return;

        final typeName = entry.key;
        if (without.contains(typeName)) continue;
        final ids = entry.value;
        if (ids.isEmpty) continue;

        final resourceType = fhir.R4ResourceType.fromString(typeName);
        if (resourceType == null) continue;

        // Check for matching _typeFilter entries
        final matchingFilters =
            typeFilters?.where((f) => f.startsWith('$typeName?')).toList() ??
                [];

        // If typeFilters exist for this type, intersect compartment IDs
        // with search results
        Set<String>? filterIds;
        if (matchingFilters.isNotEmpty) {
          filterIds = {};
          for (final filter in matchingFilters) {
            final queryString = filter.substring(filter.indexOf('?') + 1);
            // queryParametersAll: a repeated parameter is an AND (R4
            // 3.1.1.4.17) and splitQueryString keeps only the last value.
            final searchMap = Uri(query: queryString).queryParametersAll;
            // Ids only: the resources themselves are streamed below, and
            // hydrating every match here read the whole filtered set twice
            // (REVIEW-2026-09-17 Q9).
            filterIds.addAll(
              await dbInterface.searchIds(
                resourceType: resourceType,
                searchParameters: searchMap,
              ),
            );
          }
        }

        // The compartment's ids (those the filter kept), streamed from the
        // store in chunks; `_since` applies in SQL, which also covers the
        // Patient resources added above without a `since` on their lookup.
        final wanted =
            filterIds == null ? ids : ids.where(filterIds.contains).toSet();
        final path = '$exportDir/$jobId/$typeName.ndjson';
        final count = await _writeNdjsonFile(
          path,
          _absoluteAttachmentUrls(
            dbInterface.exportJson(resourceType, since: since, ids: wanted),
            baseUrl,
          ),
          fileKey,
          resourceType,
        );
        if (count == 0) {
          await File(path).delete();
          continue;
        }
        outputManifest.add({
          'type': typeName,
          'url': '$baseUrl/\$export-file/$jobId/$typeName.ndjson',
          'count': count,
        });
      }

      // Mark job as completed
      await dbInterface.updateExportJob(
        jobId,
        status: 'completed',
        outputJson: jsonEncode(outputManifest),
        completedAt: DateTime.now().toUtc(),
      );

      FhirantLogging().logInfo(
        'Export job $jobId completed: ${outputManifest.length} file(s)',
      );
      return;
    }

    // With no `_type`, the export is the deployment's data: the
    // specification load's tagged conformance resources are left out.
    // Naming a type includes them, which is how the terminology comes out.
    // Bulk Data v2.0.0 export.html, read 2026-09-08, on the system-level
    // export: it "supports use cases like backing up a server, or exporting
    // terminology data by restricting the resources returned using the
    // _type parameter".
    final withoutTag = job.resourceTypes == null || job.resourceTypes!.isEmpty
        ? specTag
        : null;

    // Export resources (works for both system and patient level)
    for (final resourceType in typesToExport) {
      if (without.contains(resourceType.toString())) continue;
      if (await _jobEnds(dbInterface, jobId, exportDir, jobs)) return;

      final typeName = resourceType.toString();

      // Check for matching _typeFilter entries
      final matchingFilters =
          typeFilters?.where((f) => f.startsWith('$typeName?')).toList() ?? [];

      // The stored JSON is streamed to the file a page at a time
      // (FhirAntDb.exportJson); a _typeFilter picks the ids first, each
      // filter one search, united (OR), and `_since` is applied in SQL.
      // Patient-level, member type: the ids in some Patient's compartment.
      // Every Patient is in its own compartment, so the Patient type itself
      // is not narrowed.
      Set<String>? memberIds;
      if (patientLevel && typeName != 'Patient') {
        memberIds = await dbInterface.compartmentTypeMembers(
          'Patient',
          typeName,
          since: since,
        );
        if (typeName == 'Provenance') {
          // The Provenance of what is exported ([_provenanceAbout]): a
          // target that is a Patient, or a member of a Patient compartment.
          memberIds = {
            ...memberIds,
            ...await _provenanceAbout(dbInterface, _patientTie(dbInterface)),
          };
        }
        if (memberIds.isEmpty) continue;
      }

      Stream<String> lines;
      if (matchingFilters.isNotEmpty) {
        final ids = <String>{};
        for (final filter in matchingFilters) {
          final queryString = filter.substring(filter.indexOf('?') + 1);
          final searchMap = Uri(query: queryString).queryParametersAll;
          // Ids only (REVIEW-2026-09-17 Q9); the rows are streamed below.
          ids.addAll(
            await dbInterface.searchIds(
              resourceType: resourceType,
              searchParameters: searchMap,
            ),
          );
        }
        lines = dbInterface.exportJson(
          resourceType,
          since: since,
          ids: memberIds == null ? ids : ids.where(memberIds.contains),
          withoutTag: withoutTag,
        );
      } else {
        lines = dbInterface.exportJson(
          resourceType,
          since: since,
          ids: memberIds,
          withoutTag: withoutTag,
        );
      }

      // A Binary tied to a patient goes out only as the DocumentReference
      // that names it ([_patientBinaries]).
      if (typeName == 'Binary') {
        final tied = await _patientBinaries(dbInterface, baseUrl);
        if (tied.all.isNotEmpty) {
          lines = lines.where(
            (line) => !tied.all.contains(
              (jsonDecode(line) as Map<String, dynamic>)['id'],
            ),
          );
          final unnamed = tied.all.difference(tied.named).toList()..sort();
          FhirantLogging().logInfo(
            'Export job $jobId left out ${tied.all.length} Binary resource(s) '
            'tied to a patient'
            '${unnamed.isEmpty ? '' : '; named by no Attachment, so in no '
                'file of the export: ${unnamed.join(', ')}'}',
          );
        }
      }

      final path = '$exportDir/$jobId/$typeName.ndjson';
      final count = await _writeNdjsonFile(
        path,
        _absoluteAttachmentUrls(lines, baseUrl),
        fileKey,
        resourceType,
      );
      if (count == 0) {
        // Bulk Data v2.0.0 export.html, read 2026-09-08: "If no data are
        // found for a resource, the server SHOULD NOT return an output item
        // for that resource in the response."
        await File(path).delete();
        continue;
      }
      outputManifest.add({
        'type': typeName,
        'url': '$baseUrl/\$export-file/$jobId/$typeName.ndjson',
        'count': count,
      });
    }

    // Mark job as completed
    await dbInterface.updateExportJob(
      jobId,
      status: 'completed',
      outputJson: jsonEncode(outputManifest),
      completedAt: DateTime.now().toUtc(),
    );

    FhirantLogging().logInfo(
      'Export job $jobId completed: ${outputManifest.length} file(s)',
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Export job $jobId failed', e, stackTrace);
    try {
      await _failJob(dbInterface, jobId, 'Export failed');
    } catch (inner, innerStack) {
      // If marking the failure ALSO fails — the database closed under it, the
      // row deleted — the job would otherwise stay `in_progress` for ever and
      // every poll would answer 202 until the client gave up. Nothing more can
      // be written at this point, so say so where it can be read.
      FhirantLogging().logError(
        'Export job $jobId could not be marked failed; it will stay '
        'in_progress until it is cleaned up',
        inner,
        innerStack,
      );
    }
  }
}

/// The ids of the stored Provenance resources with a target that
/// [isExported] (`[type]`, `[id]`) accepts.
///
/// Bulk Data Access STU2 export.html (read 2026-10-17, verbatim): "the server
/// SHALL include all available Provenance resources whose Provenance.target
/// is a resource in the Patient compartment in a patient level export
/// request". A Provenance is in the Patient compartment only through
/// `patient` (a target that is the Patient itself), so the Provenance of a
/// patient's Observation was left out of Patient and Group exports
/// (REVIEW-2026-10-17 finding 13). Every Provenance is read once here;
/// references are taken as `[type]/[id]`, a version suffix dropped, and
/// anything else (an absolute URL, a contained `#id`) is not a stored
/// resource of this server and matches nothing.
Future<Set<String>> _provenanceAbout(
  FhirAntDb dbInterface,
  Future<bool> Function(String type, String id) isExported,
) async {
  final found = <String>{};
  await for (final line
      in dbInterface.exportJson(fhir.R4ResourceType.Provenance)) {
    final json = jsonDecode(line) as Map<String, dynamic>;
    for (final target in (json['target'] as List?) ?? const []) {
      final reference = (target as Map)['reference'];
      if (reference is! String) continue;
      final local = _localTypeAndId(reference);
      if (local == null) continue;
      if (await isExported(local.$1, local.$2)) {
        found.add(json['id'] as String);
        break;
      }
    }
  }
  return found;
}

/// Whether `[type]/[id]` is a Patient, or a member of a Patient
/// compartment; each type's members are read once.
Future<bool> Function(String type, String id) _patientTie(
  FhirAntDb dbInterface,
) {
  final membersOf = <String, Set<String>>{};
  return (type, id) async {
    if (type == 'Patient') {
      return await dbInterface.getResource(fhir.R4ResourceType.Patient, id) !=
          null;
    }
    final members = membersOf[type] ??=
        await dbInterface.compartmentTypeMembers('Patient', type);
    return members.contains(id);
  };
}

/// The type and id a reference to a resource of this server names:
/// `[type]/[id]`, or the same under [baseUrl], a version suffix dropped.
/// Anything else (another server's URL, a contained `#id`) is null.
(String, String)? _localTypeAndId(String reference, [String? baseUrl]) {
  final path = baseUrl != null && reference.startsWith('$baseUrl/')
      ? reference.substring(baseUrl.length + 1)
      : reference;
  final parts = path.split('/');
  if (parts.length != 2 && !(parts.length == 4 && parts[2] == '_history')) {
    return null;
  }
  return (parts[0], parts[1]);
}

/// Calls [visit] with the JSON of every Attachment in [json], which is the
/// JSON of [node]. The typed tree says which objects are Attachments, so an
/// Attachment in an extension or a contained resource is found too; the
/// JSON is what [visit] may change.
void _forEachAttachment(
  fhir.FhirBase node,
  Map<String, dynamic> json,
  void Function(Map<String, dynamic> attachment) visit,
) {
  if (node is fhir.Attachment) visit(json);
  for (final MapEntry(:key, :value) in json.entries) {
    if (key == 'resourceType' || key.startsWith('_')) continue;
    final items = value is List ? value : [value];
    if (items.isEmpty || items.first is! Map<String, dynamic>) continue;
    final children = node.getChildrenByName(key);
    if (children.length != items.length) {
      throw StateError(
        '${node.fhirType}.$key: ${items.length} in the JSON, '
        '${children.length} in the parsed resource',
      );
    }
    for (var i = 0; i < items.length; i++) {
      _forEachAttachment(children[i], items[i] as Map<String, dynamic>, visit);
    }
  }
}

/// A `url` member whose value starts with no scheme: the lines that may
/// hold a relative Attachment.url. Every other line is passed through as
/// stored.
final _schemelessUrl = RegExp(r'"url"\s*:\s*"(?![A-Za-z][A-Za-z0-9+.\-]*:)');

/// [lines] with every relative Attachment.url made absolute against the
/// server's [baseUrl].
///
/// Bulk Data Access STU2 export.html, Attachments (read 2026-10-18,
/// verbatim): "When populated, the url element SHALL be an absolute url that
/// can be de-referenced to the attachment's content." A stored `Binary/x`
/// went out as written (REVIEW-2026-10-17, smaller list). A `#id` names a
/// contained resource, which no URL reaches, and is left as written.
Stream<String> _absoluteAttachmentUrls(Stream<String> lines, String baseUrl) {
  final base = Uri.parse('$baseUrl/');
  return lines.map((line) {
    if (!_schemelessUrl.hasMatch(line)) return line;
    final json = jsonDecode(line) as Map<String, dynamic>;
    var changed = false;
    _forEachAttachment(fhir.Resource.fromJson(json), json, (attachment) {
      final url = attachment['url'];
      if (url is! String || url.startsWith('#')) return;
      final uri = Uri.tryParse(url);
      if (uri == null || uri.hasScheme) return;
      attachment['url'] = base.resolveUri(uri).toString();
      changed = true;
    });
    return changed ? jsonEncode(json) : line;
  });
}

/// The ids of the stored Binary resources tied to a patient ([all]), and
/// those of them an Attachment.url in a patient's resource names ([named]).
///
/// Bulk Data Access STU2 export.html (read 2026-10-18, verbatim): "Binary
/// Resources whose content is associated with an individual patient SHALL
/// be serialized as DocumentReference Resources with the content.attachment
/// element populated as described in the Attachments section below. Binary
/// Resources not associated with an individual patient MAY be included in a
/// System Level export." R4B binary.html (read 2026-10-18) gives the two
/// ties: a Binary "is generally used as the target in the Attachment data
/// type to reference content via the .url element, such as in the
/// DocumentReference and Media resources"; and its securityContext tells
/// the server "that the Binary resource should be treated as if it was the
/// other resource". So a Binary is tied to a patient when an Attachment in
/// a Patient, or in a member of a Patient compartment, names it, or when its
/// securityContext is one of those. The resource that names it is exported
/// as stored, its url made absolute ([_absoluteAttachmentUrls]); no record
/// is made up. The ties are read from the whole store, not from what the
/// job exports, so `_type=Binary` leaves out the same ones.
Future<({Set<String> all, Set<String> named})> _patientBinaries(
  FhirAntDb dbInterface,
  String baseUrl,
) async {
  final tie = _patientTie(dbInterface);
  final byContext = <String>{};
  await for (final line in dbInterface.exportJson(fhir.R4ResourceType.Binary)) {
    final json = jsonDecode(line) as Map<String, dynamic>;
    final reference = (json['securityContext'] as Map?)?['reference'];
    if (reference is! String) continue;
    final local = _localTypeAndId(reference, baseUrl);
    if (local != null && await tie(local.$1, local.$2)) {
      byContext.add(json['id'] as String);
    }
  }
  final named = <String>{};
  final base = Uri.parse('$baseUrl/');
  for (final type in {'Patient', ...compartmentDefinitions['Patient']!.keys}) {
    final resourceType = fhir.R4ResourceType.fromString(type);
    if (resourceType == null) continue;
    final ids = type == 'Patient'
        ? null
        : await dbInterface.compartmentTypeMembers('Patient', type);
    if (ids != null && ids.isEmpty) continue;
    await for (final line in dbInterface.exportJson(resourceType, ids: ids)) {
      if (!line.contains('Binary/')) continue;
      final json = jsonDecode(line) as Map<String, dynamic>;
      _forEachAttachment(fhir.Resource.fromJson(json), json, (attachment) {
        final url = attachment['url'];
        if (url is! String) return;
        final uri = Uri.tryParse(url);
        if (uri == null) return;
        final local = _localTypeAndId(base.resolveUri(uri).toString(), baseUrl);
        if (local != null && local.$1 == 'Binary') named.add(local.$2);
      });
    }
  }
  return (all: {...byContext, ...named}, named: named);
}

/// How long a finished export's files stay after it completes, when the
/// server is not told otherwise. A day is a choice, not a measurement: long
/// enough to download after an overnight run, short enough that a phone is
/// not carrying last month's exports.
const kExportRetention = Duration(hours: 24);

/// Deletes the files and the row of every finished job older than
/// [retention], and any directory under [exportDir] that no job owns (left by
/// a crash mid-export). Returns how many jobs were removed.
///
/// Bulk Data v2.0.0 export.html, read 2026-09-08: "removal of the file from
/// the server is left up to the server implementer" and "A server SHOULD NOT
/// delete files from a Bulk Data response that a client is actively in the
/// process of downloading regardless of the pre-specified expiration time."
/// A download in progress holds the file open, and unlinking an open file on
/// Linux and Android leaves its data readable until it is closed, so a
/// stream already started completes.
Future<int> sweepExpiredExports(
  FhirAntDb dbInterface,
  String exportDir, {
  Duration retention = kExportRetention,
  DateTime? now,
}) async {
  final cutoff = (now ?? DateTime.now()).subtract(retention);
  final expired = await dbInterface.finishedExportJobsBefore(cutoff);
  for (final job in expired) {
    final dir = Directory('$exportDir/${job.jobId}');
    if (dir.existsSync()) await dir.delete(recursive: true);
    await dbInterface.deleteExportJob(job.jobId);
  }
  final root = Directory(exportDir);
  if (root.existsSync()) {
    final owned = await dbInterface.exportJobIds();
    await for (final entry in root.list()) {
      final name = entry.uri.pathSegments
          .lastWhere((s) => s.isNotEmpty, orElse: () => '');
      if (entry is Directory && _isValidJobId(name) && !owned.contains(name)) {
        await entry.delete(recursive: true);
      }
    }
  }
  if (expired.isNotEmpty) {
    FhirantLogging().logInfo(
      'Export sweep removed ${expired.length} job(s) older than $retention',
    );
  }
  return expired.length;
}

/// Marks a job as failed with an error message.
Future<void> _failJob(
  FhirAntDb dbInterface,
  String jobId,
  String message,
) async {
  await dbInterface.updateExportJob(
    jobId,
    status: 'error',
    errorJson: jsonEncode([
      {
        'resourceType': 'OperationOutcome',
        'issue': [
          {
            'severity': 'error',
            'code': 'exception',
            'diagnostics': message,
          },
        ],
      },
    ]),
    completedAt: DateTime.now().toUtc(),
  );
}
