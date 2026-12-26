import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_bulk/fhir_r4_bulk.dart' show NdjsonStream;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';

// The tag's system and code are declared with the store (fhirant_db
// spec_tag.dart), which enforces who may write it.
export 'package:fhirant_db/fhirant_db.dart' show specTagCode, specTagSystem;

/// How many resources go to the store in one transaction while loading.
///
/// Twenty, and an event-loop turn between chunks: the store runs its SQL on
/// the calling isolate and the awaits inside a chunk complete as microtasks,
/// so without the turn the UI isolate in the app is held for a whole file.
/// Measured 2026-09-08 on this desktop with the 48 MB set: chunks of 100
/// with no turn held the loop 1.4 s (files) and 5.4 s (assets) at a stretch;
/// see the note on [loadSpecLines].
const _chunkSize = 20;

/// The tag itself, as written into `meta.tag`.
final fhir.Coding specTag = fhir.Coding(
  system: specTagSystem.toFhirUri,
  code: specTagCode.toFhirCode,
);

/// Whether [resource] carries [specTag].
bool isSpecResource(fhir.Resource resource) =>
    resource.meta?.tag?.any(
      (t) =>
          t.system?.toString() == specTagSystem &&
          t.code?.toString() == specTagCode,
    ) ??
    false;

/// [resource] with [specTag] added to its `meta.tag`.
fhir.Resource _tagged(fhir.Resource resource) {
  final meta = resource.meta;
  return resource.copyWith(
    meta: (meta ?? const fhir.FhirMeta()).copyWith(
      tag: [...?meta?.tag, specTag],
    ),
  );
}

/// Whether the store holds any of the specification: a store with
/// CodeSystems in it has had at least one load. Not the loader's gate any
/// more (that is per file, [FhirAntDb.specFileLoaded]); kept for callers
/// that ask the broad question.
Future<bool> specResourcesLoaded(FhirAntDb db) async =>
    await db.getResourceCount(fhir.R4ResourceType.CodeSystem) > 0;

/// Loads all FHIR R4 spec canonical resources from NDJSON files into the
/// database.
///
/// This includes StructureDefinitions, SearchParameters, ValueSets,
/// CodeSystems, ConceptMaps, NamingSystems, OperationDefinitions,
/// CompartmentDefinitions, and CapabilityStatements.
///
/// Each file is loaded once: a file the store records as finished
/// (`FhirAntDb.specFileLoaded`) is skipped, any other is read and what is
/// missing written. The gate used to be the whole store ("any CodeSystem
/// held"), so a file added to a later release, `fhirant-operations.ndjson`
/// on 2026-09-18, never reached a store created before it, and the
/// CapabilityStatement cited four definitions such a store did not hold
/// (REVIEW-2026-10-06 finding 12, probe P10). This is the CLI's and the
/// container's path; the app loads the same set from its asset bundle
/// through [loadSpecResourcesFromAssets].
Future<void> loadSpecResources(FhirAntDb db, String specPath) async {
  final logger = FhirantLogging();

  final specDir = Directory(specPath);
  if (!specDir.existsSync()) {
    logger.logWarning('Spec directory not found at $specPath, skipping');
    return;
  }

  logger.logInfo('Loading FHIR R4 spec canonical resources from $specPath');

  var totalLoaded = 0;
  var totalErrors = 0;

  // Load all NDJSON files in the spec directory
  final ndjsonFiles = specDir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.ndjson'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  var skipped = 0;
  for (final file in ndjsonFiles) {
    final fileName = file.path.split('/').last;
    if (await db.specFileLoaded(fileName)) {
      skipped++;
      continue;
    }
    final lines = NdjsonStream.lines(file.openRead());
    final (loaded, errors) = await loadSpecLines(db, lines, fileName);
    totalLoaded += loaded;
    totalErrors += errors;
    await db.markSpecFileLoaded(fileName);
  }

  // Load individual JSON fixtures (e.g. NamingSystem example)
  final fixturesPath =
      specPath.replaceAll('/fhir_spec', '/terminology_fixtures');
  final fixturesDir = Directory(fixturesPath);
  if (fixturesDir.existsSync()) {
    final fixtureFiles = fixturesDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'));
    for (final file in fixtureFiles) {
      final marker = 'fixture:${file.path.split('/').last}';
      if (await db.specFileLoaded(marker)) {
        skipped++;
        continue;
      }
      try {
        final json =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        final resource = fhir.Resource.fromJson(json);
        await db.saveResource(resource);
        totalLoaded++;
        await db.markSpecFileLoaded(marker);
      } catch (e) {
        totalErrors++;
        logger.logWarning('Failed to load fixture ${file.path}: $e');
      }
    }
  }

  _report(totalLoaded, totalErrors, skipped: skipped);
}

/// Loads the specification from an asset bundle: [assetKeys] are the NDJSON
/// assets (`assets/fhir_spec/*.ndjson`), [loadBytes] reads one (the app
/// passes `rootBundle.load`). Skips when the store already holds the
/// specification. The mobile app never loaded the specification, so
/// `$validate` on the phone answered 422 for any bound element
/// (REVIEW-2026-09-06 finding 43).
///
/// The bytes of one asset are decoded and split in pieces of
/// [_assetPieceBytes], so the 31 MB profiles file is never turned into lines
/// in one synchronous step; lines are parsed and saved in chunks as they
/// come, nothing accumulates across files.
Future<void> loadSpecResourcesFromAssets(
  FhirAntDb db, {
  required Iterable<String> assetKeys,
  required Future<ByteData> Function(String key) loadBytes,
}) async {
  final logger = FhirantLogging();
  final keys = assetKeys.where((k) => k.endsWith('.ndjson')).toList()..sort();
  if (keys.isEmpty) {
    logger.logWarning('No spec assets in the bundle, skipping');
    return;
  }
  var totalLoaded = 0;
  var totalErrors = 0;
  var skipped = 0;
  for (final key in keys) {
    // Per file, as [loadSpecResources]: a file the store has finished is
    // not read again, a new one is loaded.
    final fileName = key.split('/').last;
    if (await db.specFileLoaded(fileName)) {
      skipped++;
      continue;
    }
    if (skipped == 0 && totalLoaded == 0) {
      logger.logInfo(
        'Loading FHIR R4 spec canonical resources from the app bundle',
      );
    }
    final data = await loadBytes(key);
    final bytes =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final lines = NdjsonStream.lines(_pieces(bytes));
    final (loaded, errors) = await loadSpecLines(db, lines, fileName);
    totalLoaded += loaded;
    totalErrors += errors;
    await db.markSpecFileLoaded(fileName);
  }
  _report(totalLoaded, totalErrors, skipped: skipped);
}

/// The size of one piece of an asset handed to the decoder at a time.
const int _assetPieceBytes = 256 * 1024;

/// [bytes] in pieces, each after an event-loop turn.
Stream<List<int>> _pieces(Uint8List bytes) async* {
  for (var i = 0; i < bytes.length; i += _assetPieceBytes) {
    final end = i + _assetPieceBytes > bytes.length
        ? bytes.length
        : i + _assetPieceBytes;
    yield Uint8List.sublistView(bytes, i, end);
    await Future<void>.delayed(Duration.zero);
  }
}

/// Parses [lines] (one resource each) and saves them in transactions of
/// [_chunkSize], never holding more than one chunk of parsed resources.
/// Returns how many were saved (a resource the store already holds is left
/// as it is and not counted) and how many lines failed to parse. The
/// previous loader parsed a whole file into a list first, which on the
/// 31 MB profiles-resources file held every StructureDefinition at once
/// (813 MB RSS measured 2026-09-08 for the whole set).
///
/// Every resource is saved tagged [specTag]. No first version writes a
/// history row since fhir_r4_db schema 14 (the current version is stored
/// once); the load used to write a second 48 MB copy of the set into
/// `resources_history` (measured 2026-09-08 on a fresh store: 4,213 history
/// rows for 4,212 resources). A later update of a specification resource
/// moves the replaced version into history as any save does.
Future<(int, int)> loadSpecLines(
  FhirAntDb db,
  Stream<String> lines,
  String fileName,
) async {
  var loaded = 0;
  var errors = 0;
  var chunk = <fhir.Resource>[];
  Future<void> save() async {
    if (chunk.isEmpty) return;
    // The load fills what is missing and overwrites nothing. It runs again
    // after an interrupted load, and in the app beside a live server: what
    // the store holds by then is either already loaded or a client's (an
    // edit, a restored backup), and saving over a client's put it into
    // history under the shipped copy, tagged as the server's again
    // (REVIEW-2026-09-17 S3b).
    final held = await db.heldKeys(chunk);
    chunk = [
      for (final r in chunk)
        if (!held.contains('${r.resourceType.toString()}/${r.id?.valueString}'))
          r,
    ];
    if (chunk.isEmpty) return;
    // asServer: the tag is the server's, and this is the one writer of it.
    await db.saveResources(chunk, asServer: true);
    loaded += chunk.length;
    chunk = <fhir.Resource>[];
    // A real event-loop turn, so timers, the UI and other requests run
    // between chunks.
    await Future<void>.delayed(Duration.zero);
  }

  final resources = NdjsonStream.resources(
    lines.where((line) => line.trim().isNotEmpty),
    onBadLine: (_, __) => errors++,
  );
  await for (final resource in resources) {
    chunk.add(_tagged(resource));
    if (chunk.length >= _chunkSize) await save();
  }
  await save();
  FhirantLogging().logInfo('Loaded $loaded resources from $fileName');
  return (loaded, errors);
}

void _report(int totalLoaded, int totalErrors, {int skipped = 0}) {
  final logger = FhirantLogging();
  if (totalErrors > 0) {
    logger.logWarning('$totalErrors resources failed to parse');
  }
  if (totalLoaded == 0 && totalErrors == 0) {
    logger.logInfo('Spec resources already loaded ($skipped files), skipping');
    return;
  }
  logger.logInfo(
    'Spec loading complete: $totalLoaded canonical resources loaded'
    '${skipped > 0 ? ', $skipped files already loaded' : ''}',
  );
}
