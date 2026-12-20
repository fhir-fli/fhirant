/// When, and by whom, each version was saved where it was first saved
/// (Grey 2026-12-19): on the phone a nurse used, before it reached the
/// main server, and then the cloud. Each server keeps it on the versions it
/// stores, in two extensions on `meta`; a phone never carries them.
///
/// A version's own `meta.lastUpdated` cannot hold it: R4B
/// resource-definitions.html, Meta.lastUpdated (read 2026-12-19): "The
/// server / resource manager sets this value; what a client provides is
/// irrelevant." HL7's extension pack (hl7.fhir.uv.extensions.r4 5.4.0)
/// has none for it: `lastSourceSync` is "when the data was last accessed
/// from its original source", `firstCreated` when an id was first used on
/// a server.
///
/// Only a sync's own writes keep them ([keepLocalSaveZoneKey]); every
/// other save drops them, so no other client can set them. A version
/// without them was saved on the server that stores it, at its
/// lastUpdated.
library;

/// The common start of both extensions' urls.
const localSaveExtensionBase =
    'http://fhirfli.dev/fhirant/StructureDefinition/local-';

/// When the version was saved where it was first saved (valueInstant).
const localSavedAtUrl = '${localSaveExtensionBase}saved-at';

/// The person who saved it there (valueUri, their person id).
const localSavedByUrl = '${localSaveExtensionBase}saved-by';

/// The zone value under which a save keeps the local-save extensions it
/// carries: a sync's own writes. Every other save drops them.
const Symbol keepLocalSaveZoneKey = #fhirant.keepLocalSave;

/// Whether [extension] is one of the local-save extensions.
bool isLocalSaveExtension(Object? extension) =>
    extension is Map &&
    extension['url'] is String &&
    (extension['url'] as String).startsWith(localSaveExtensionBase);

/// Whether [json]'s meta carries a local-save extension.
bool hasLocalSave(Map<String, dynamic>? json) {
  final meta = json?['meta'];
  if (meta is! Map) return false;
  final ext = meta['extension'];
  return ext is List && ext.any(isLocalSaveExtension);
}

/// [json] without the local-save extensions (itself when it has none).
Map<String, dynamic> withoutLocalSave(Map<String, dynamic> json) {
  if (!hasLocalSave(json)) return json;
  final meta = Map<String, dynamic>.of(json['meta'] as Map<String, dynamic>);
  final kept = [
    for (final e in meta['extension'] as List)
      if (!isLocalSaveExtension(e)) e,
  ];
  if (kept.isEmpty) {
    meta.remove('extension');
  } else {
    meta['extension'] = kept;
  }
  final out = Map<String, dynamic>.of(json);
  if (meta.isEmpty) {
    out.remove('meta');
  } else {
    out['meta'] = meta;
  }
  return out;
}

/// The local-save extensions for a save at [savedAt] by [savedBy].
List<Map<String, dynamic>> localSaveExtensions(
  String savedAt, {
  String? savedBy,
}) =>
    [
      {'url': localSavedAtUrl, 'valueInstant': savedAt},
      if (savedBy != null) {'url': localSavedByUrl, 'valueUri': savedBy},
    ];

/// [json] with the local-save extensions for a save at [savedAt] by
/// [savedBy], in place of any it had.
Map<String, dynamic> withLocalSave(
  Map<String, dynamic> json,
  String savedAt, {
  String? savedBy,
}) {
  final bare = withoutLocalSave(json);
  final meta = Map<String, dynamic>.of(
    (bare['meta'] as Map<String, dynamic>?) ?? const {},
  );
  meta['extension'] = [
    ...?(meta['extension'] as List?),
    ...localSaveExtensions(savedAt, savedBy: savedBy),
  ];
  return {...bare, 'meta': meta};
}

/// When, and by whom, [json] says it was saved where it was first saved:
/// its local-save extensions; null when it has none.
({String savedAt, String? savedBy})? localSaveOf(Map<String, dynamic>? json) {
  final meta = json?['meta'];
  if (meta is! Map) return null;
  String? at;
  String? by;
  for (final e in (meta['extension'] as List?) ?? const []) {
    if (e is! Map) continue;
    if (e['url'] == localSavedAtUrl) at = e['valueInstant'] as String?;
    if (e['url'] == localSavedByUrl) by = e['valueUri'] as String?;
  }
  return at == null ? null : (savedAt: at, savedBy: by);
}
