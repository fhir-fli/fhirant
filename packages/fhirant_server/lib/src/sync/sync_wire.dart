/// The parameters of fhirant's own sync operations, `$sync-up` and
/// `$sync-down` (OperationDefinitions in
/// assets/fhir_spec/fhirant-sync-operations.ndjson), read and written the
/// same way by the lower side, which sends them, and the level above, which
/// answers them.
///
/// The field times travel here, as operation parameters, and not inside the
/// records (Grey 2026-12-15): a record keeps only what a clinician saved.
library;

import 'package:fhir_r4/fhir_r4.dart' show R4ResourceType;
import 'package:fhirant_server/src/sync/decide.dart';
import 'package:fhirant_server/src/sync/record_times.dart';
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
              if (v.version.createdAt != null)
                {
                  'name': 'createdAt',
                  'valueInstant': instantOf(v.version.createdAt!),
                },
              for (final name in v.version.changed.keys.toList()..sort())
                {
                  'name': 'field',
                  'part': [
                    {'name': 'name', 'valueString': name},
                    {
                      'name': 'savedAt',
                      'valueInstant': instantOf(v.version.changed[name]!),
                    },
                    if (v.version.replaced[name] != null)
                      {
                        'name': 'replaced',
                        'valueInstant': instantOf(v.version.replaced[name]!),
                      },
                  ],
                },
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
    int? createdAt;
    final changed = <String, int>{};
    final replaced = <String, int>{};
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
        case 'createdAt':
          createdAt = msOf(part['valueInstant']);
          if (createdAt == null) {
            return (versions: out, problem: 'createdAt must be an instant');
          }
        case 'field':
          String? name;
          int? savedAt;
          int? was;
          for (final f in _parts(part)) {
            switch (f['name']) {
              case 'name':
                name = f['valueString'] as String?;
              case 'savedAt':
                savedAt = msOf(f['valueInstant']);
              case 'replaced':
                was = msOf(f['valueInstant']);
            }
          }
          if (name == null || savedAt == null) {
            return (
              versions: out,
              problem: 'each field needs a name and a savedAt instant',
            );
          }
          changed[name] = savedAt;
          if (was != null) replaced[name] = was;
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
        ('${json['resourceType']}/${json['id']}' != key || deletedAt != null)) {
      return (
        versions: out,
        problem: '$key: the resource is not $key, or carries a deletedAt too',
      );
    }
    out.add(
      (
        key: key!,
        version: UpVersion(
          json: json,
          changed: changed,
          deletedAt: deletedAt,
          createdAt: createdAt,
          replaced: replaced,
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
  int wrote,
  bool deleted,
  List<String> clashes,
  String? detail,
});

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
              {'name': 'wrote', 'valueInteger': r.wrote},
              if (r.deleted) {'name': 'deleted', 'valueBoolean': true},
              for (final c in r.clashes) {'name': 'clash', 'valueString': c},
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
            var wrote = 0;
            var deleted = false;
            final clashes = <String>[];
            String? detail;
            for (final part in _parts(p)) {
              switch (part['name']) {
                case 'key':
                  key = part['valueString'] as String?;
                case 'status':
                  status = part['valueInteger'] as int? ?? 0;
                case 'versionId':
                  versionId = part['valueString'] as String?;
                case 'wrote':
                  wrote = part['valueInteger'] as int? ?? 0;
                case 'deleted':
                  deleted = part['valueBoolean'] == true;
                case 'clash':
                  final c = part['valueString'];
                  if (c is String) clashes.add(c);
                case 'detail':
                  detail = part['valueString'] as String?;
              }
            }
            return (
              key: key ?? '',
              status: status,
              versionId: versionId,
              wrote: wrote,
              deleted: deleted,
              clashes: clashes,
              detail: detail,
            );
          }(),
    ];

/// One record as `$sync-down` gives it: its current version id and record
/// (null when deleted) and that version's times; [status] is 200 for a
/// record held (deleted included), and the level above's refusal
/// otherwise (404: it never had it).
typedef DownRecord = ({
  String key,
  int status,
  String? versionId,
  Map<String, dynamic>? json,
  RecordTimes times,
});

/// `$sync-down`'s input.
Map<String, dynamic> downRequest(List<String> keys) => {
      'resourceType': 'Parameters',
      'parameter': [
        for (final k in keys) {'name': 'key', 'valueString': k},
      ],
    };

/// `$sync-down`'s input read, or why it cannot be.
({List<String> keys, String? problem}) readDownRequest(
  Map<String, dynamic> parameters,
) {
  final keys = <String>[];
  for (final p in _params(parameters)) {
    final key = p['valueString'];
    if (p['name'] != 'key' || !isResourceKey(key)) {
      return (keys: keys, problem: 'each parameter is a key, Type/id');
    }
    keys.add(key as String);
  }
  if (keys.length > syncWireMaxKeys) {
    return (keys: keys, problem: 'at most $syncWireMaxKeys keys');
  }
  return (keys: keys, problem: null);
}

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
              {'name': 'times', 'valueString': r.times.toJson()},
            ],
          },
      ],
    };

/// `$sync-down`'s output read. A record whose key is not a type and id, or
/// whose resource is not that record, is a [FormatException]: the key
/// becomes a request path here.
List<DownRecord> readDownResponse(Map<String, dynamic> parameters) {
  final out = <DownRecord>[];
  for (final p in _params(parameters)) {
    if (p['name'] != 'record') continue;
    String? key;
    var status = 0;
    String? versionId;
    Map<String, dynamic>? json;
    var times = RecordTimes.none;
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
        case 'times':
          final t = part['valueString'];
          times = (t is String ? RecordTimes.tryParse(t) : null) ??
              RecordTimes.none;
      }
    }
    if (!isResourceKey(key)) {
      throw FormatException('a record names "$key", not a type and id');
    }
    if (json != null && '${json['resourceType']}/${json['id']}' != key) {
      throw FormatException('the record given for $key is not $key');
    }
    out.add(
      (
        key: key!,
        status: status,
        versionId: versionId,
        json: json,
        times: times,
      ),
    );
  }
  return out;
}
