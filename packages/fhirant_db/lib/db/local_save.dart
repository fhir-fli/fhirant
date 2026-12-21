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
/// without a [localSavedAtUrl] was saved on the server that stores it, at
/// its lastUpdated, by the person its [localSavedByUrl] names: a server
/// stamps that on every save a signed-in person makes
/// (`FhirAntDb.savesSaverInVersion`, Grey 2026-12-20).
library;

/// The common start of both extensions' urls.
const localSaveExtensionBase =
    'http://fhirfli.dev/fhirant/StructureDefinition/local-';

/// When the version was saved where it was first saved (valueInstant).
const localSavedAtUrl = '${localSaveExtensionBase}saved-at';

/// The person who saved it there (valueUri, their person id).
const localSavedByUrl = '${localSaveExtensionBase}saved-by';

/// Marks a version kept as the level below sent it (valueBoolean true):
/// history, not the record as it stood. A server keeps every version a
/// phone or server below sends (Grey 2026-12-19: "Version B and Version C
/// are both saved as historical versions"); when the record it keeps from
/// one differs from it, the version as sent goes into the history first,
/// with this mark, and the record kept after it.
const localSentCopyUrl = '${localSaveExtensionBase}sent-copy';

/// Marks a [localSavedAtUrl] time that was more than five minutes ahead of
/// the clock of the server that stored it (valueBoolean true). The time is
/// kept as it was sent, so every server can tell the version is the same
/// save; a marked time counts as 0 when edits clash, so a clock running
/// fast wins nothing (Grey 2026-12-20; OpenEvidence 2026-12-07: accept the
/// data with a mark of its time's quality and deny that device clash
/// wins). Replaces keeping such a time as 0 (1970): the server whose clock
/// was ahead kept the real time, and the two no longer matched.
const localClockAheadUrl = '${localSaveExtensionBase}clock-ahead';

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

/// The local-save extensions for a save at [savedAt] by [savedBy];
/// [clockAhead] marks [savedAt] as ahead of the storing server's clock
/// ([localClockAheadUrl]).
List<Map<String, dynamic>> localSaveExtensions(
  String savedAt, {
  String? savedBy,
  bool sentCopy = false,
  bool clockAhead = false,
}) =>
    [
      {'url': localSavedAtUrl, 'valueInstant': savedAt},
      if (savedBy != null) {'url': localSavedByUrl, 'valueUri': savedBy},
      if (clockAhead) {'url': localClockAheadUrl, 'valueBoolean': true},
      if (sentCopy) {'url': localSentCopyUrl, 'valueBoolean': true},
    ];

/// [json] with the local-save extensions for a save at [savedAt] by
/// [savedBy], in place of any it had.
Map<String, dynamic> withLocalSave(
  Map<String, dynamic> json,
  String savedAt, {
  String? savedBy,
  bool sentCopy = false,
  bool clockAhead = false,
}) {
  final bare = withoutLocalSave(json);
  final meta = Map<String, dynamic>.of(
    (bare['meta'] as Map<String, dynamic>?) ?? const {},
  );
  meta['extension'] = [
    ...?(meta['extension'] as List?),
    ...localSaveExtensions(
      savedAt,
      savedBy: savedBy,
      sentCopy: sentCopy,
      clockAhead: clockAhead,
    ),
  ];
  return {...bare, 'meta': meta};
}

/// When, and by whom, [json] says it was saved where it was first saved,
/// and whether that time was ahead of the storing server's clock
/// ([localClockAheadUrl]): its local-save extensions; null when it has
/// none.
({String savedAt, String? savedBy, bool clockAhead})? localSaveOf(
  Map<String, dynamic>? json,
) {
  final meta = json?['meta'];
  if (meta is! Map) return null;
  String? at;
  String? by;
  var ahead = false;
  for (final e in (meta['extension'] as List?) ?? const []) {
    if (e is! Map) continue;
    if (e['url'] == localSavedAtUrl) at = e['valueInstant'] as String?;
    if (e['url'] == localSavedByUrl) by = e['valueUri'] as String?;
    if (e['url'] == localClockAheadUrl && e['valueBoolean'] == true) {
      ahead = true;
    }
  }
  return at == null ? null : (savedAt: at, savedBy: by, clockAhead: ahead);
}

/// The person [json]'s [localSavedByUrl] names, or null when it has none.
String? localSavedByOf(Map<String, dynamic>? json) {
  final meta = json?['meta'];
  if (meta is! Map) return null;
  for (final e in (meta['extension'] as List?) ?? const []) {
    if (e is Map && e['url'] == localSavedByUrl) {
      return e['valueUri'] as String?;
    }
  }
  return null;
}

/// [json] saved here by [person]: its local-save extensions replaced by a
/// [localSavedByUrl] naming them, and no [localSavedAtUrl] (its time is
/// its lastUpdated).
Map<String, dynamic> withLocalSavedBy(
  Map<String, dynamic> json,
  String person,
) {
  final bare = withoutLocalSave(json);
  final meta = Map<String, dynamic>.of(
    (bare['meta'] as Map<String, dynamic>?) ?? const {},
  );
  meta['extension'] = [
    ...?(meta['extension'] as List?),
    {'url': localSavedByUrl, 'valueUri': person},
  ];
  return {...bare, 'meta': meta};
}

/// Whether [meta] (a version's, or a tombstone's) marks a version kept as
/// the level below sent it ([localSentCopyUrl]).
bool isSentCopyMeta(Object? meta) {
  if (meta is! Map) return false;
  for (final e in (meta['extension'] as List?) ?? const []) {
    if (e is Map && e['url'] == localSentCopyUrl && e['valueBoolean'] == true) {
      return true;
    }
  }
  return false;
}

/// Whether [json] is a version kept as the level below sent it
/// ([localSentCopyUrl]).
bool isSentCopy(Map<String, dynamic>? json) => isSentCopyMeta(json?['meta']);
