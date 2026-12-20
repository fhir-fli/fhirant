/// The parameters of fhirant's own sync operations, `$sync-up` and
/// `$sync-down` (OperationDefinitions in
/// assets/fhir_spec/fhirant-sync-operations.ndjson), read and written the
/// same way by the lower side, which sends them, and the level above, which
/// answers them.
///
/// No field times travel: each level works them out from the versions it
/// holds (record_times.dart; Grey 2026-12-19).
library;

import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/utils/fhir_id.dart';

/// The most keys one `$sync-down` asks for, and one `$sync-up` sends: the
/// size of a history page (`SyncClient.pageSize`).
const syncWireMaxKeys = 500;

/// [ms] (milliseconds since 1970) as an `instant`.
String instantOf(int ms) =>
    DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true).toIso8601String();

/// An `instant` as milliseconds since 1970, or null when it is not one.
int? msOf(Object? instant) {
  if (instant is! String) return null;
  return DateTime.tryParse(instant)?.millisecondsSinceEpoch;
}

/// Whether [key] is `Type/id` with an R4 type and an id in the `id`
/// grammar: it becomes a request path on the side that reads it.
bool isResourceKey(Object? key) {
  if (key is! String) return false;
  final slash = key.indexOf('/');
  if (slash < 1) return false;
  return R4ResourceType.fromString(key.substring(0, slash)) != null &&
      fhirIdGrammar.hasMatch(key.substring(slash + 1));
}

/// One version sent up: its record's key and the version.
typedef KeyedUp = ({String key, UpVersion version});

Iterable<Map<String, dynamic>> _parts(Object? p) =>
    ((p is Map ? p['part'] : null) as List? ?? const [])
        .whereType<Map<String, dynamic>>();

Iterable<Map<String, dynamic>> _params(Map<String, dynamic> parameters) =>
    (parameters['parameter'] as List? ?? const [])
        .whereType<Map<String, dynamic>>();

/// `$sync-up`'s input: [versions], oldest first within each record.
Map<String, dynamic> upRequest(List<KeyedUp> versions) => {
      'resourceType': 'Parameters',
      'parameter': [
        for (final v in versions)
          {
            'name': 'version',
            'part': [
              {'name': 'key', 'valueString': v.key},
              if (v.version.json != null)
                {'name': 'resource', 'resource': v.version.json},
              if (v.version.deletedAt != null)
                {
                  'name': 'deletedAt',
                  'valueInstant': instantOf(v.version.deletedAt!),
                },
              if (v.version.base != null)
                {'name': 'base', 'valueString': v.version.base},
              if (v.version.sentCopy)
                {'name': 'sentCopy', 'valueBoolean': true},
              if (v.version.deletedBy != null)
                {'name': 'deletedBy', 'valueUri': v.version.deletedBy},
              if (v.version.deletedSavedAt != null)
                {
                  'name': 'deletedSavedAt',
                  'valueInstant': v.version.deletedSavedAt,
                },
              if (v.version.deletedClockAhead)
                {'name': 'deletedClockAhead', 'valueBoolean': true},
            ],
          },
      ],
    };

/// `$sync-up`'s input read, or why it cannot be.
({List<KeyedUp> versions, String? problem}) readUpRequest(
  Map<String, dynamic> parameters,
) {
  final out = <KeyedUp>[];
  for (final p in _params(parameters)) {
    if (p['name'] != 'version') {
      return (versions: out, problem: 'unknown parameter ${p['name']}');
    }
    String? key;
    Map<String, dynamic>? json;
    int? deletedAt;
    String? base;
    var sentCopy = false;
    String? deletedBy;
    String? deletedSavedAt;
    var deletedClockAhead = false;
    for (final part in _parts(p)) {
      switch (part['name']) {
        case 'key':
          key = part['valueString'] as String?;
        case 'resource':
          json = part['resource'] as Map<String, dynamic>?;
        case 'deletedAt':
          deletedAt = msOf(part['valueInstant']);
          if (deletedAt == null) {
            return (versions: out, problem: 'deletedAt must be an instant');
          }
        case 'base':
          base = part['valueString'] as String?;
          if (base == null || !fhirIdGrammar.hasMatch(base)) {
            return (versions: out, problem: 'base must be a version id');
          }
        case 'sentCopy':
          if (part['valueBoolean'] is! bool) {
            return (versions: out, problem: 'sentCopy must be a boolean');
          }
          sentCopy = part['valueBoolean'] as bool;
        case 'deletedBy':
          deletedBy = part['valueUri'] as String?;
          if (deletedBy == null) {
            return (versions: out, problem: 'deletedBy must be a uri');
          }
        case 'deletedSavedAt':
          deletedSavedAt = part['valueInstant'] as String?;
          if (deletedSavedAt == null || msOf(deletedSavedAt) == null) {
            return (
              versions: out,
              problem: 'deletedSavedAt must be an instant',
            );
          }
        case 'deletedClockAhead':
          if (part['valueBoolean'] is! bool) {
            return (
              versions: out,
              problem: 'deletedClockAhead must be a boolean',
            );
          }
          deletedClockAhead = part['valueBoolean'] as bool;
        default:
          return (
            versions: out,
            problem: 'unknown part ${part['name']} of a version',
          );
      }
    }
    if (!isResourceKey(key)) {
      return (versions: out, problem: 'key "$key" is not a type and id');
    }
    if (json == null && deletedAt == null) {
      return (
        versions: out,
        problem: '$key: a version carries a resource or a deletedAt',
      );
    }
    if (json != null &&
        ('${json['resourceType']}/${json['id']}' != key ||
            deletedAt != null ||
            deletedBy != null ||
            deletedSavedAt != null ||
            deletedClockAhead ||
            sentCopy)) {
      return (
        versions: out,
        problem: '$key: the resource is not $key, or carries a deletedAt, '
            'deletedBy, deletedSavedAt or deletedClockAhead too',
      );
    }
    if (deletedClockAhead && deletedSavedAt == null) {
      return (
        versions: out,
        problem: '$key: deletedClockAhead marks a deletedSavedAt',
      );
    }
    out.add(
      (
        key: key!,
        version: UpVersion(
          json: json,
          changed: const {},
          deletedAt: deletedAt,
          base: base,
          sentCopy: sentCopy,
          deletedBy: deletedBy,
          deletedSavedAt: deletedSavedAt,
          deletedClockAhead: deletedClockAhead,
        ),
      ),
    );
  }
  return (versions: out, problem: null);
}

/// What the level above did with one record's versions.
typedef UpResult = ({
  String key,
  int status,
  String? versionId,
  String? sentAs,
  int wrote,
  bool deleted,
  List<Clash> clashes,
  String? detail,
});

/// One clash as a `clash` part: its field, which side was kept, each
/// side's value as JSON (left out when that side has none), when each was
/// saved (milliseconds since 1970, as text: R4B has no integer64) and who
/// saved it, where known.
/// A clash's value on the wire: its JSON, as an attachment's data. A
/// value can be larger than a string may be (R4B profiles-types.json,
/// string: "FHIR strings SHALL NOT exceed 1MB in size"; a photo); an
/// attachment's data is base64Binary, which states no limit.
Map<String, dynamic> _valuePart(String name, Object value) => {
      'name': name,
      'valueAttachment': {
        'contentType': 'application/json',
        'data': base64Encode(utf8.encode(jsonEncode(value))),
      },
    };

Map<String, dynamic> _clashPart(Clash c) => {
      'name': 'clash',
      'part': [
        {'name': 'field', 'valueString': c.field},
        {'name': 'keptFromBelow', 'valueBoolean': c.keptFromBelow},
        if (c.below case final Object v) _valuePart('below', v),
        if (c.above case final Object v) _valuePart('above', v),
        if (c.belowAt != null)
          {'name': 'belowAt', 'valueString': '${c.belowAt}'},
        if (c.aboveAt != null)
          {'name': 'aboveAt', 'valueString': '${c.aboveAt}'},
        if (c.belowBy != null) {'name': 'belowBy', 'valueString': c.belowBy},
        if (c.aboveBy != null) {'name': 'aboveBy', 'valueString': c.aboveBy},
      ],
    };

/// A `clash` part read; null when it names no field.
Clash? _readClash(Map<String, dynamic> p) {
  String? field;
  var keptFromBelow = false;
  Object? below;
  Object? above;
  int? belowAt;
  int? aboveAt;
  String? belowBy;
  String? aboveBy;
  Object? json(Object? attachment) {
    final data = attachment is Map ? attachment['data'] : null;
    if (data is! String) return null;
    try {
      return jsonDecode(utf8.decode(base64Decode(data)));
    } on FormatException {
      return null;
    }
  }

  int? at(Object? v) => v is String ? int.tryParse(v) : null;
  for (final part in _parts(p)) {
    switch (part['name']) {
      case 'field':
        field = part['valueString'] as String?;
      case 'keptFromBelow':
        keptFromBelow = part['valueBoolean'] == true;
      case 'below':
        below = json(part['valueAttachment']);
      case 'above':
        above = json(part['valueAttachment']);
      case 'belowAt':
        belowAt = at(part['valueString']);
      case 'aboveAt':
        aboveAt = at(part['valueString']);
      case 'belowBy':
        belowBy = part['valueString'] as String?;
      case 'aboveBy':
        aboveBy = part['valueString'] as String?;
    }
  }
  if (field == null) return null;
  return Clash(
    field,
    keptFromBelow: keptFromBelow,
    below: below,
    above: above,
    belowAt: belowAt,
    aboveAt: aboveAt,
    belowBy: belowBy,
    aboveBy: aboveBy,
  );
}

/// `$sync-up`'s output.
Map<String, dynamic> upResponse(List<UpResult> results) => {
      'resourceType': 'Parameters',
      'parameter': [
        for (final r in results)
          {
            'name': 'result',
            'part': [
              {'name': 'key', 'valueString': r.key},
              {'name': 'status', 'valueInteger': r.status},
              if (r.versionId != null)
                {'name': 'versionId', 'valueString': r.versionId},
              if (r.sentAs != null) {'name': 'sentAs', 'valueString': r.sentAs},
              {'name': 'wrote', 'valueInteger': r.wrote},
              if (r.deleted) {'name': 'deleted', 'valueBoolean': true},
              for (final c in r.clashes) _clashPart(c),
              if (r.detail != null) {'name': 'detail', 'valueString': r.detail},
            ],
          },
      ],
    };

/// `$sync-up`'s output read; a result that is not one is left out.
List<UpResult> readUpResponse(Map<String, dynamic> parameters) => [
      for (final p in _params(parameters))
        if (p['name'] == 'result')
          () {
            String? key;
            var status = 0;
            String? versionId;
            String? sentAs;
            var wrote = 0;
            var deleted = false;
            final clashes = <Clash>[];
            String? detail;
            for (final part in _parts(p)) {
              switch (part['name']) {
                case 'key':
                  key = part['valueString'] as String?;
                case 'status':
                  status = part['valueInteger'] as int? ?? 0;
                case 'versionId':
                  versionId = part['valueString'] as String?;
                case 'sentAs':
                  sentAs = part['valueString'] as String?;
                case 'wrote':
                  wrote = part['valueInteger'] as int? ?? 0;
                case 'deleted':
                  deleted = part['valueBoolean'] == true;
                case 'clash':
                  if (_readClash(part) case final c?) clashes.add(c);
                case 'detail':
                  detail = part['valueString'] as String?;
              }
            }
            return (
              key: key ?? '',
              status: status,
              versionId: versionId,
              sentAs: sentAs,
              wrote: wrote,
              deleted: deleted,
              clashes: clashes,
              detail: detail,
            );
          }(),
    ];

/// One version of a record in `$sync-down`'s `history`, as the level above
/// holds it: [versionId] there, [json] (null: a delete), and for a delete
/// who deleted it where it was first deleted and when ([deletedBy],
/// [deletedSavedAt], that time marked ahead of the clock of the server that
/// stored it, [deletedClockAhead]), and whether its tombstone is the level
/// above's copy
/// of a delete as sent to it ([sentCopy]). Any other version carries its
/// local-save extensions in its own meta (fhirant_db local_save.dart).
typedef DownVersion = ({
  String versionId,
  Map<String, dynamic>? json,
  String? deletedBy,
  String? deletedSavedAt,
  bool deletedClockAhead,
  bool sentCopy,
});

/// One record as `$sync-down` gives it: its current version id and record
/// (null when deleted); [status] is 200 for a record held (deleted
/// included), and the level above's refusal otherwise (404: it never had
/// it).
///
/// [deletedBy], [deletedSavedAt], [deletedClockAhead]: for a deleted
/// record going down to a server, who deleted it where it was first
/// deleted, and when, and whether that time is marked ahead of a server's
/// clock (fhirant_db local_save.dart).
///
/// [history]: to a server that asked for it, every version above after the
/// one it named (oldest first; the newest is the current version), so it
/// holds every version as the level above does (Grey 2026-12-19). Null to
/// a phone, which takes only the newest.
typedef DownRecord = ({
  String key,
  int status,
  String? versionId,
  Map<String, dynamic>? json,
  String? deletedBy,
  String? deletedSavedAt,
  bool deletedClockAhead,
  List<DownVersion>? history,
});

/// `$sync-down`'s input: [keys], each record's newest version; or, from a
/// server, the keys of [history] with every version after the one each
/// names (null: every version).
Map<String, dynamic> downRequest(
  List<String> keys, {
  Map<String, String?> history = const {},
}) =>
    {
      'resourceType': 'Parameters',
      'parameter': [
        for (final k in keys) {'name': 'key', 'valueString': k},
        for (final MapEntry(key: k, value: since) in history.entries)
          {
            'name': 'history',
            'part': [
              {'name': 'key', 'valueString': k},
              if (since != null) {'name': 'since', 'valueString': since},
            ],
          },
      ],
    };

/// `$sync-down`'s input read, or why it cannot be: every key asked for, and
/// of those asked with their history, the version each names.
({List<String> keys, Map<String, String?> history, String? problem})
    readDownRequest(Map<String, dynamic> parameters) {
  final keys = <String>[];
  final history = <String, String?>{};
  ({List<String> keys, Map<String, String?> history, String? problem}) bad(
    String problem,
  ) =>
      (keys: keys, history: history, problem: problem);
  for (final p in _params(parameters)) {
    switch (p['name']) {
      case 'key':
        final key = p['valueString'];
        if (!isResourceKey(key)) return bad('a key is Type/id');
        keys.add(key as String);
      case 'history':
        Object? key;
        String? since;
        for (final part in _parts(p)) {
          switch (part['name']) {
            case 'key':
              key = part['valueString'];
            case 'since':
              final v = part['valueString'];
              if (v is! String || !fhirIdGrammar.hasMatch(v)) {
                return bad('since is a version id');
              }
              since = v;
            default:
              return bad('unknown part ${part['name']} of history');
          }
        }
        if (!isResourceKey(key)) return bad('a key is Type/id');
        keys.add(key! as String);
        history[key as String] = since;
      default:
        return bad('each parameter is a key or a history');
    }
  }
  if (keys.length > syncWireMaxKeys) {
    return bad('at most $syncWireMaxKeys keys');
  }
  if (keys.toSet().length != keys.length) return bad('a key asked twice');
  return (keys: keys, history: history, problem: null);
}

List<Map<String, dynamic>> _deleteParts(
  String? deletedBy,
  String? deletedSavedAt,
  bool deletedClockAhead,
) =>
    [
      if (deletedBy != null) {'name': 'deletedBy', 'valueUri': deletedBy},
      if (deletedSavedAt != null)
        {'name': 'deletedSavedAt', 'valueInstant': deletedSavedAt},
      if (deletedSavedAt != null && deletedClockAhead)
        {'name': 'deletedClockAhead', 'valueBoolean': true},
    ];

/// `$sync-down`'s output.
Map<String, dynamic> downResponse(List<DownRecord> records) => {
      'resourceType': 'Parameters',
      'parameter': [
        for (final r in records)
          {
            'name': 'record',
            'part': [
              {'name': 'key', 'valueString': r.key},
              {'name': 'status', 'valueInteger': r.status},
              if (r.versionId != null)
                {'name': 'versionId', 'valueString': r.versionId},
              if (r.json != null) {'name': 'resource', 'resource': r.json},
              if (r.json == null)
                ..._deleteParts(
                  r.deletedBy,
                  r.deletedSavedAt,
                  r.deletedClockAhead,
                ),
              for (final v in r.history ?? const <DownVersion>[])
                {
                  'name': 'version',
                  'part': [
                    {'name': 'versionId', 'valueString': v.versionId},
                    if (v.json != null)
                      {'name': 'resource', 'resource': v.json}
                    else ...[
                      ..._deleteParts(
                        v.deletedBy,
                        v.deletedSavedAt,
                        v.deletedClockAhead,
                      ),
                      if (v.sentCopy)
                        {'name': 'sentCopy', 'valueBoolean': true},
                    ],
                  ],
                },
            ],
          },
      ],
    };

/// `$sync-down`'s output read. A record whose key is not a type and id, or
/// whose resource, or one of its versions, is not that record, is a
/// [FormatException]: the key becomes a request path here. [withHistory]:
/// the keys asked with their history, whose records carry a list, empty
/// when nothing is newer.
List<DownRecord> readDownResponse(
  Map<String, dynamic> parameters, {
  Set<String> withHistory = const {},
}) {
  final out = <DownRecord>[];
  for (final p in _params(parameters)) {
    if (p['name'] != 'record') continue;
    String? key;
    var status = 0;
    String? versionId;
    Map<String, dynamic>? json;
    String? deletedBy;
    String? deletedSavedAt;
    var deletedClockAhead = false;
    final history = <DownVersion>[];
    for (final part in _parts(p)) {
      switch (part['name']) {
        case 'key':
          key = part['valueString'] as String?;
        case 'status':
          status = part['valueInteger'] as int? ?? 0;
        case 'versionId':
          versionId = part['valueString'] as String?;
        case 'resource':
          json = part['resource'] as Map<String, dynamic>?;
        case 'deletedBy':
          deletedBy = part['valueUri'] as String?;
        case 'deletedSavedAt':
          final at = part['valueInstant'];
          deletedSavedAt = at is String && msOf(at) != null ? at : null;
        case 'deletedClockAhead':
          deletedClockAhead = part['valueBoolean'] == true;
        case 'version':
          history.add(_downVersion(part));
      }
    }
    if (!isResourceKey(key)) {
      throw FormatException('a record names "$key", not a type and id');
    }
    for (final r in [json, for (final v in history) v.json]) {
      if (r != null && '${r['resourceType']}/${r['id']}' != key) {
        throw FormatException('the record given for $key is not $key');
      }
    }
    out.add(
      (
        key: key!,
        status: status,
        versionId: versionId,
        json: json,
        deletedBy: json == null ? deletedBy : null,
        deletedSavedAt: json == null ? deletedSavedAt : null,
        deletedClockAhead:
            json == null && deletedSavedAt != null && deletedClockAhead,
        history: withHistory.contains(key) ? history : null,
      ),
    );
  }
  return out;
}

DownVersion _downVersion(Map<String, dynamic> p) {
  String? versionId;
  Map<String, dynamic>? json;
  String? deletedBy;
  String? deletedSavedAt;
  var deletedClockAhead = false;
  var sentCopy = false;
  for (final part in _parts(p)) {
    switch (part['name']) {
      case 'versionId':
        versionId = part['valueString'] as String?;
      case 'resource':
        json = part['resource'] as Map<String, dynamic>?;
      case 'deletedBy':
        deletedBy = part['valueUri'] as String?;
      case 'deletedSavedAt':
        final at = part['valueInstant'];
        deletedSavedAt = at is String && msOf(at) != null ? at : null;
      case 'deletedClockAhead':
        deletedClockAhead = part['valueBoolean'] == true;
      case 'sentCopy':
        sentCopy = part['valueBoolean'] == true;
    }
  }
  if (versionId == null || !fhirIdGrammar.hasMatch(versionId)) {
    throw FormatException('a version names "$versionId", not a version id');
  }
  return (
    versionId: versionId,
    json: json,
    deletedBy: json == null ? deletedBy : null,
    deletedSavedAt: json == null ? deletedSavedAt : null,
    deletedClockAhead:
        json == null && deletedSavedAt != null && deletedClockAhead,
    sentCopy: json == null && sentCopy,
  );
}
