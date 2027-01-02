import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/handlers/account_handler.dart'
    show appSubject, callerAccount;
import 'package:fhirant_server/src/middlewares/audit_middleware.dart'
    show AuditSubject, auditDescriptionKey, auditRecordsKey, auditSubjectsKey;
import 'package:fhirant_server/src/services/backup_service.dart';
import 'package:fhirant_server/src/services/file_scanner.dart';
import 'package:fhirant_server/src/utils/backup_crypto.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:shelf/shelf.dart';

/// Handler for POST /$backup — exports all FHIR resources as a collection
/// Bundle, encrypted under a passphrase the caller supplies.
///
/// The passphrase is required. A backup is the copy of the record that leaves
/// the device — onto a second phone, or an SD card — and it cannot inherit the
/// database's own encryption, whose key is sealed in platform secure storage
/// and therefore cannot travel with it. An unencrypted export would undo the
/// at-rest protection at exactly the moment the record is most exposed.
///
/// Supply it in the request body as a Parameters resource:
/// `{"resourceType":"Parameters","parameter":[{"name":"passphrase",
/// "valueString":"…"}]}`. In the body rather than the query string on purpose
/// — request URIs are written to the server log.
///
/// The response is the whole database as one SQLite file encrypted under the
/// passphrase (`application/vnd.sqlite3`, streamed), the shape that scales
/// (REVIEW-2026-09-06 finding 33). A `format` parameter of `bundle` asks
/// for the older Bundle-in-JSON envelope instead, which is built in memory
/// and is for small stores and interop.
///
/// [temp] is where the copy is written, the system temporary folder unless
/// a test gives its own.
Future<Response> backupHandler(
  Request request,
  FhirAntDb dbInterface, {
  Directory? temp,
}) async {
  try {
    final (:params, :refusal) = await _readParameters(request);
    if (refusal != null) return refusal;
    final passphrase = params['passphrase'];
    if (passphrase == null || passphrase.isEmpty) {
      return outcome(
        400,
        fhir.IssueType.required_,
        'A passphrase is required. Send a Parameters resource with a '
        'passphrase parameter; the backup is encrypted with it, and it is '
        'the only thing that can decrypt it.',
      );
    }
    if (params['format'] == 'bundle') {
      return Response.ok(
        await BackupService.create(dbInterface, passphrase),
        headers: {'content-type': 'application/json'},
      );
    }
    final dir = await (temp ?? Directory.systemTemp).createTemp(
      'fhirant-backup-',
    );
    _inUse.add(dir.path);
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
    final File file;
    try {
      file = await BackupService.createFile(
        dbInterface,
        passphrase,
        '${dir.path}/fhirant-backup-$stamp.sqlite',
      );
    } catch (_) {
      // A copy cut short (disk full, a SQLite error) is deleted here, not
      // left for the hourly sweep (review of PR #175).
      _inUse.remove(dir.path);
      await dir.delete(recursive: true).catchError((_) => dir);
      rethrow;
    }
    return Response.ok(
      backupBody(file, dir),
      headers: {
        'content-type': 'application/vnd.sqlite3',
        'content-length': '${file.lengthSync()}',
        'content-disposition':
            'attachment; filename="fhirant-backup-$stamp.sqlite"',
      },
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Backup failed', e, stackTrace);
    final outcome = fhir.OperationOutcome(
      issue: [
        fhir.OperationOutcomeIssue(
          severity: fhir.IssueSeverity.error,
          code: fhir.IssueType.exception,
          diagnostics: 'Backup failed'.toFhirString,
        ),
      ],
    );
    return Response.internalServerError(
      body: jsonEncode(outcome.toJson()),
      headers: {'content-type': 'application/fhir+json'},
    );
  }
}

/// The backup file [file] streamed from disk; [dir], its temporary
/// directory, is deleted when the stream ends, and also when the client
/// stops reading (a cancelled subscription runs the `finally`).
///
/// It used to be deleted only when the stream was read to its end, so a
/// download the client broke off, or a response nobody read, left a full
/// encrypted copy of the store in the system temporary folder. The
/// every-route tests left 888 of them, 17 GB, and filled this machine's
/// disk (2026-12-13).
///
/// A body nobody ever listens to keeps its directory, in use, for the
/// life of the process: the sweep ([deleteStaleBackupDirs]) skips it. A
/// server never does this: shelf_io listens to every response body and
/// cancels it when the client hangs up, before or during the download
/// (probed by the review of PR #175). An in-process caller must read or
/// cancel the body.
Stream<List<int>> backupBody(File file, Directory dir) async* {
  try {
    yield* file.openRead();
  } finally {
    _inUse.remove(dir.path);
    try {
      await dir.delete(recursive: true);
    } on FileSystemException catch (e) {
      FhirantLogging().logWarning('Backup file not deleted: $e');
    }
  }
}

/// The `$backup` and `$restore` directories this process is still using.
/// The sweep never deletes one of them, whatever its age: a download can
/// outlast [staleBackupAge], and a clock set forward (a phone that booted
/// with the wrong date) ages a fresh folder at once (review of PR #175).
final Set<String> _inUse = {};

/// How old a `$backup` or `$restore` temporary directory must be before
/// the hourly sweep deletes it. Longer than any download or restore is
/// expected to take; a choice, not a measurement.
const staleBackupAge = Duration(hours: 24);

/// Deletes the `fhirant-backup-` and `fhirant-restore-` directories in
/// [temp] (the system temporary folder) older than [olderThan]; returns
/// how many. Each holds an encrypted copy of a store (HIPAA risk R10).
int deleteStaleBackupDirs(
  Directory temp, {
  Duration olderThan = staleBackupAge,
  DateTime? now,
}) {
  final cutoff = (now ?? DateTime.now()).subtract(olderThan);
  var removed = 0;
  if (!temp.existsSync()) return 0;
  for (final entry in temp.listSync()) {
    if (entry is! Directory) continue;
    final name = entry.uri.pathSegments.where((p) => p.isNotEmpty).last;
    if (!name.startsWith('fhirant-backup-') &&
        !name.startsWith('fhirant-restore-')) {
      continue;
    }
    if (_inUse.contains(entry.path)) continue;
    if (entry.statSync().modified.isAfter(cutoff)) continue;
    try {
      entry.deleteSync(recursive: true);
      removed++;
    } on FileSystemException {
      // Tried again at the next sweep.
    }
  }
  return removed;
}

/// Handler for POST /$restore — restores a backup.
///
/// The body is the file: an encrypted SQLite backup from `$backup` or an
/// encrypted Bundle envelope, told apart by their first bytes. A file that
/// is not encrypted (a plain FHIR Bundle, or an unkeyed SQLite database) is
/// refused, 400 (HIPAA risk R10). It is streamed to a temporary file
/// first, so a multi-gigabyte backup never sits in memory.
///
/// With [authenticationEnabled] false the restore brings in the FHIR record
/// and none of the server's own tables: the caller proved nothing, and the
/// backup's accounts used to be merged, so anyone on the network could plant
/// the administrator Secure mode later trusted (REVIEW-2026-10-17, phone
/// run; `no_accounts_while_auth_off_test.dart`).
///
/// With [fileScanner], the backup's files are scanned before anything is
/// written ([BackupService.restoreFile]): a resource refused is left out
/// and listed as an error, and a scanner that cannot answer is 503
/// `transient` with nothing written, as on every other route that stores a
/// client's file (`fileRefusal`).
Future<Response> restoreHandler(
  Request request,
  FhirAntDb dbInterface, {
  bool authenticationEnabled = true,
  FileScanner? fileScanner,
  Directory? temp,
}) async {
  Directory? dir;
  try {
    dir = await (temp ?? Directory.systemTemp).createTemp('fhirant-restore-');
    _inUse.add(dir.path);
    final upload = File('${dir.path}/upload');
    // Not `request.read().pipe(sink)`: behind dart:io the body is a
    // `Stream<Uint8List>` at run time, `pipe` checks its consumer against
    // that element type, and an `IOSink` is a `StreamConsumer<List<int>>`:
    // a TypeError, a 500 on every restore over a socket (measured
    // 2026-09-17, tool/review_2026-09-17/fix_r1/08_cli_end_to_end.log).
    final sink = upload.openWrite();
    try {
      await sink.addStream(request.read());
    } finally {
      await sink.close();
    }
    if (upload.lengthSync() == 0) {
      return Response(
        400,
        body: jsonEncode(
          fhir.OperationOutcome(
            issue: [
              fhir.OperationOutcomeIssue(
                severity: fhir.IssueSeverity.error,
                code: fhir.IssueType.invalid,
                diagnostics: 'Request body is empty'.toFhirString,
              ),
            ],
          ).toJson(),
        ),
        headers: {'content-type': 'application/fhir+json'},
      );
    }

    // The app performs this same operation in process, so the work lives in
    // BackupService and this handler is the HTTP shape around it.
    final BackupRestoreResult result;
    try {
      result = await BackupService.restoreFile(
        dbInterface,
        upload.path,
        passphrase: _passphraseHeader(request),
        withServerState: authenticationEnabled,
        restoredBy: await _restorer(request, dbInterface),
        scanner: fileScanner,
      );
    } on BackupScanUnavailable catch (e) {
      return outcome(
        503,
        fhir.IssueType.transient,
        '${e.message}. Nothing was restored.',
      );
    } on BackupOtherSchema catch (e) {
      return outcome(400, fhir.IssueType.notSupported, e.toString());
    } on BackupNotEncrypted catch (e) {
      // R4B CodeSystem issue-type: `business-rule`, "The content/operation
      // failed to pass some business rule and so could not proceed." Not
      // `security` ("An authentication/authorization/permissions issue"),
      // which a client reads as a sign-in fault (review of PR #175).
      return outcome(400, fhir.IssueType.businessRule, e.message);
    } on BackupPassphraseRequired {
      return outcome(
        400,
        fhir.IssueType.required_,
        'This backup is encrypted. Supply the passphrase it was created '
        'with in the X-Backup-Passphrase header.',
      );
    } on BackupDecryptionException catch (e) {
      return outcome(400, fhir.IssueType.security, e.message);
    } on FormatException catch (e) {
      return outcome(400, fhir.IssueType.invalid, e.message);
    }

    // The summary issue comes first, so a caller reading only the first issue
    // still learns whether the restore took everything.
    final issues = <fhir.OperationOutcomeIssue>[
      fhir.OperationOutcomeIssue(
        severity: result.failed > 0
            ? fhir.IssueSeverity.warning
            : fhir.IssueSeverity.information,
        code: fhir.IssueType.informational,
        diagnostics:
            'Restore complete: ${result.saved} saved, ${result.failed} errors, '
                    '${result.saved + result.failed} total entries'
                .toFhirString,
      ),
      for (final message in result.failures)
        fhir.OperationOutcomeIssue(
          severity: fhir.IssueSeverity.error,
          code: fhir.IssueType.exception,
          diagnostics: message.toFhirString,
        ),
    ];

    return Response.ok(
      jsonEncode(fhir.OperationOutcome(issue: issues).toJson()),
      headers: {'content-type': 'application/fhir+json'},
      context: await _restoredForLog(dbInterface, result),
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError('Restore failed', e, stackTrace);
    final outcome = fhir.OperationOutcome(
      issue: [
        fhir.OperationOutcomeIssue(
          severity: fhir.IssueSeverity.error,
          code: fhir.IssueType.exception,
          diagnostics: 'Restore failed'.toFhirString,
        ),
      ],
    );
    return Response.internalServerError(
      body: jsonEncode(outcome.toJson()),
      headers: {'content-type': 'application/fhir+json'},
    );
  } finally {
    if (dir != null) _inUse.remove(dir.path);
    await dir?.delete(recursive: true);
  }
}

/// What [result] added, for the access log: each note, account and phone
/// approval by name (HIPAA review 2026-12-31: a made-up signed note
/// restored left no entry that named it).
Future<Map<String, Object>> _restoredForLog(
  FhirAntDb db,
  BackupRestoreResult result,
) async {
  final accounts = result.access?.accounts ?? const <User>[];
  final phones = result.access?.phones ?? const <PersonPhone>[];
  final subjects = <String, AuditSubject>{
    for (final a in accounts) 'account ${a.id}': AuditSubject.account(a),
  };
  for (final p in phones) {
    final account = await db.getUserByPersonId(p.personId);
    if (account == null) {
      subjects[p.personId] = AuditSubject.person(p.personId, p.name);
    } else {
      subjects['account ${account.id}'] = AuditSubject.account(account);
    }
    subjects['app ${p.clientId}'] = await appSubject(db, p.clientId);
  }
  final said = [
    '${result.notes.length} notes',
    for (final a in accounts)
      'account ${a.username} (${a.role}${a.active ? '' : ', switched off'})',
    for (final p in phones)
      'phone ${p.clientId} for ${p.username ?? p.name} (${p.status.name})',
  ];
  return {
    auditDescriptionKey: 'Restore added ${said.join('; ')}',
    auditSubjectsKey: subjects.values.toList(),
    auditRecordsKey: result.notes,
  };
}

/// The string parameters of the request's Parameters body (or, empty,
/// none): a passphrase and its like.
Future<({Map<String, String> params, Response? refusal})> _readParameters(
  Request request,
) async {
  final (:params, :refusal) = await readOperationParameters(request);
  return (
    params: {
      for (final e in params.entries)
        if (e.value is String) e.key: e.value as String,
    },
    refusal: refusal,
  );
}

/// Reads the restore passphrase from the `X-Backup-Passphrase` header.
///
/// A header rather than the body, because the body is the backup file itself;
/// and not the query string, because request URIs are written to the log.
String? _passphraseHeader(Request request) =>
    request.headers['x-backup-passphrase'];

/// Who runs a restore ([Restorer]): the account [request] is made as, or
/// no account (a device or app signed in as itself with a system scope).
/// Whether they are an administrator who counts the store reads itself.
Future<Restorer> _restorer(Request request, FhirAntDb db) async {
  final account = await callerAccount(request, db);
  return account == null
      ? const Restorer(
          accountKey: Restorer.nobody,
          name: 'a restore by no account here',
        )
      : Restorer(accountKey: account.accountKey, name: account.username);
}
