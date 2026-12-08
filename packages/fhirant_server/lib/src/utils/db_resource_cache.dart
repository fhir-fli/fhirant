import 'package:fhir_node/fhir_node.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_path/fhir_r4_path.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/utils/canonical.dart';

/// The canonical types the mapping engine asks this cache for. The engine
/// calls `fetchResource<StructureDefinition>` when resolving a type,
/// `fetchResource<ValueSet>` for a translate target and
/// `fetchResource<ConceptMap>` for `translate`; StructureMap is here because a
/// map may `import` another.
const _canonicalTypes = <fhir.R4ResourceType>[
  fhir.R4ResourceType.StructureDefinition,
  fhir.R4ResourceType.ValueSet,
  fhir.R4ResourceType.CodeSystem,
  fhir.R4ResourceType.ConceptMap,
  fhir.R4ResourceType.StructureMap,
];

/// A [ResourceCache] backed by this server's own database.
///
/// It replaces a version whose `getStructureDefinition`, `getCodeSystem`,
/// `getResourceMap`, `getResourceNames`, `getStructureDefinitions` and `client`
/// all threw `UnimplementedError`, which made any map needing type resolution
/// fail.
///
/// A FHIR server resolves a canonical from what it holds, so a
/// StructureDefinition, ValueSet, CodeSystem, ConceptMap or StructureMap POSTed
/// to this server is what `\$transform` resolves against. **Nothing here goes
/// to the network**: `client` stays null, because fhirant runs on a device that
/// may not have one, and a transform whose result depended on connectivity
/// would not be reproducible.
///
/// Resources the engine resolves mid-transform are memoised in `_seen` and take
/// precedence, matching `CanonicalResourceCache`.
///
/// fhir_path 0.15.0's [ResourceCache] speaks `FhirNode`, untyped: the
/// binding's nodes ARE its typed resources, so [canonical] is the typed
/// lookup this server's own callers use and the overrides answer it.
class DbResourceCache extends ResourceCache {
  /// Creates a cache over [db].
  DbResourceCache(this.db);

  /// The server database canonicals are read from.
  final FhirAntDb db;

  final Map<String, fhir.CanonicalResource> _seen = {};

  @override
  Future<void> saveCanonicalResource(FhirNode resource) async {
    if (resource is! fhir.CanonicalResource) return;
    final url = resource.url?.valueString;
    if (url != null && url.isNotEmpty) {
      _seen[url] = resource;
    }
  }

  @override
  Future<FhirNode?> getCanonicalResource(String url, [String? version]) =>
      canonical<fhir.CanonicalResource>(url, version);

  /// The canonical of type [T] at [url] (and [version]), or null.
  Future<T?> canonical<T extends fhir.CanonicalResource>(
    String url, [
    String? version,
  ]) async {
    // A canonical may carry its version after a pipe, and callers pass it
    // that way rather than in the `version` argument: the validation engine
    // asks for `http://hl7.org/fhir/ValueSet/administrative-gender|4.3.0`.
    // Searching for that whole string as the url matches nothing, so every
    // versioned binding failed to resolve.
    final (url: canonical, version: pipeVersion) = splitCanonical(url);
    final wantVersion = version ?? pipeVersion;

    final seen = _seen[canonical];
    final versionMatches =
        wantVersion == null || seen?.version?.valueString == wantVersion;
    if (seen is T && versionMatches) {
      return seen;
    }
    for (final type in _canonicalTypes) {
      final hits = await findByCanonical(
        db,
        type,
        wantVersion == null ? canonical : '$canonical|$wantVersion',
      );
      for (final hit in hits) {
        if (hit is T) {
          await saveCanonicalResource(hit);
          return hit;
        }
      }
    }
    return null;
  }

  @override
  Future<FhirNode?> getStructureDefinition(String url) =>
      canonical<fhir.StructureDefinition>(url);

  /// Every StructureDefinition: the ones resolved during this run, then the
  /// store's, decoded once per store and kept ([_DecodedDefinitions]).
  @override
  Future<List<FhirNode>> getStructureDefinitions() async {
    final stored = await _DecodedDefinitions.of(db);
    return <fhir.StructureDefinition>{
      ..._seen.values.whereType<fhir.StructureDefinition>(),
      ...stored,
    }.toList();
  }

  @override
  Future<FhirNode?> getCodeSystem(String url, [String? version]) =>
      canonical<fhir.CodeSystem>(url, version);

  /// The `name` of every canonical this cache knows about.
  ///
  /// `WorkerContext.getResourceNames` unions this with the core resource type
  /// names from the generated hierarchy table, so returning only what is
  /// loaded is correct and matches `CanonicalResourceCache`.
  @override
  Future<List<String>> getResourceNames() async {
    final names = <String>{};
    for (final resource in [
      ..._seen.values,
      for (final type in _canonicalTypes) ...await db.getResourcesByType(type),
    ]) {
      final name = resource
          .getChildrenByName('name')
          .whereType<fhir.FhirString>()
          .map((e) => e.valueString)
          .whereType<String>()
          .firstOrNull;
      if (name != null && name.isNotEmpty) {
        names.add(name);
      }
    }
    return names.toList();
  }
}

/// The store's StructureDefinitions, decoded, one list per store and kept
/// while [FhirAntDb.structureDefinitionGeneration] says none was written.
///
/// FHIRPath asks for every StructureDefinition whenever it resolves a type
/// (fhir_path `getChildTypesByName`, `addTypeAndDescendents`), and the
/// validator runs it for every invariant: 80 asks for one AuditEvent. Read
/// and decoded from the store each time, the whole shipped specification
/// (918 definitions, 40 MB) took 14 s an ask and 18.7 minutes a record
/// (tool/audit_feed_speed_2026-12-08). The HL7 Java validator builds the list
/// once and keeps it (org.hl7.fhir.core ContextUtilities `allStructures`,
/// read 2026-12-08). Kept decoded it holds about 90-100 MB (same tool,
/// result-sd-memory.txt). The count moves on every write of a
/// StructureDefinition through any connection to the store file, a restore
/// and a purge included (fhirant_db schema 38), so a changed definition is
/// read again at the next ask.
class _DecodedDefinitions {
  _DecodedDefinitions(this.generation, this.list);

  final int generation;
  final Future<List<fhir.StructureDefinition>> list;

  static final _byStore = Expando<_DecodedDefinitions>();

  /// How many times the store's definitions have been read and decoded,
  /// for tests.
  static int reads = 0;

  static Future<List<fhir.StructureDefinition>> of(FhirAntDb db) async {
    final generation = await db.structureDefinitionGeneration();
    final held = _byStore[db];
    if (held != null && held.generation == generation) return held.list;
    final list = _read(db);
    _byStore[db] = _DecodedDefinitions(generation, list);
    try {
      return await list;
    } catch (_) {
      // A failed read is not kept: the next ask reads again.
      if (identical(_byStore[db]?.list, list)) _byStore[db] = null;
      rethrow;
    }
  }

  static Future<List<fhir.StructureDefinition>> _read(FhirAntDb db) async {
    reads++;
    final stored = await db.getResourcesByType(
      fhir.R4ResourceType.StructureDefinition,
    );
    return List.unmodifiable(stored.whereType<fhir.StructureDefinition>());
  }
}

/// How many times [DbResourceCache] has read and decoded a store's
/// StructureDefinitions in this process (tests).
int get structureDefinitionReads => _DecodedDefinitions.reads;
