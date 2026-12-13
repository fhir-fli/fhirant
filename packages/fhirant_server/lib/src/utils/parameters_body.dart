import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_server/src/utils/form_urlencoded.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:shelf/shelf.dart';

/// A FHIR Parameters resource as a map: each `parameter.name` to its
/// `value[x]` (whichever is present) or its `resource`. Before 2026-09-22
/// this was written three times (terminology, CQL, backup), each reading
/// a different subset of the value types.
Map<String, dynamic> parametersToMap(Map<String, dynamic> parameters) {
  final result = <String, dynamic>{};
  final list = parameters['parameter'];
  if (list is! List) return result;
  for (final p in list) {
    if (p is! Map<String, dynamic>) continue;
    final name = p['name'];
    if (name is! String) continue;
    for (final key in p.keys) {
      if (key.startsWith('value')) {
        result[name] = p[key];
        break;
      }
    }
    if (p.containsKey('resource')) result[name] = p['resource'];
  }
  return result;
}

/// What is wrong with the shape of a Parameters resource [json], or null.
///
/// Handlers walk a Parameters body as JSON (`p['name'] as String?`), and a
/// `parameter` that was not a list of objects, a `name` that was not a
/// string, or a `valueString` that was a number threw a TypeError there
/// and was answered 500 (found 2026-12-12, review of PR #173). The
/// generated model does not refuse those either: `Parameters.fromJson`
/// accepted `{"name": 5}` and `{"valueString": 5}` (measured 2026-12-12).
///
/// R4B json.html §2.6.2.3 (read 2026-12-12), verbatim: "The FHIR types
/// integer and decimal are represented as a JSON number, the FHIR type
/// boolean as a JSON boolean, and all other types are represented as a
/// JSON string"; datatypes.html gives unsignedInt and positiveInt "JSON
/// number" too. Complex types and resources are JSON objects.
/// Parameters.parameter.name is a string.
String? parametersProblem(Map<String, dynamic> json) {
  final list = json['parameter'];
  if (list == null) return null;
  if (list is! List) return '"parameter" must be a JSON array';
  for (final (i, p) in list.indexed) {
    final where = 'parameter[$i]';
    if (p is! Map<String, dynamic>) return '$where must be a JSON object';
    if (p['name'] is! String) return '$where.name must be a string';
    for (final MapEntry(:key, :value) in p.entries) {
      if (key == 'resource' && value is! Map<String, dynamic>) {
        return '$where.resource must be a JSON object';
      }
      if (key == 'part') {
        final nested = parametersProblem({'parameter': value});
        if (nested != null) return '$where.part: $nested';
      }
      if (!key.startsWith('value')) continue;
      final ok = switch (key) {
        'valueBoolean' => value is bool,
        'valueInteger' ||
        'valueUnsignedInt' ||
        'valuePositiveInt' =>
          value is int,
        'valueDecimal' => value is num,
        _ when _stringValued.contains(key) => value is String,
        _ => value is Map<String, dynamic>,
      };
      if (!ok) return '$where.$key has the wrong JSON type';
    }
  }
  return null;
}

/// The value[x] names whose FHIR type is a primitive written as a JSON
/// string (R4B datatypes.html, the primitive types but the four above).
const _stringValued = {
  'valueBase64Binary',
  'valueCanonical',
  'valueCode',
  'valueDate',
  'valueDateTime',
  'valueId',
  'valueInstant',
  'valueMarkdown',
  'valueOid',
  'valueString',
  'valueTime',
  'valueUri',
  'valueUrl',
  'valueUuid',
};

/// An operation's input parameters, however the client sent them: the
/// query string on a GET; on a POST a Parameters resource, any other JSON
/// object as it is, or (under a form content type) a form-encoded body.
/// An empty body is no parameters. A body that is none of those is the
/// client's 400, returned ready to send as [refusal]; every reader used
/// to fall back to reading it as a form, so `{this is not json` became a
/// parameter named `{this is not json`.
Future<({Map<String, dynamic> params, Response? refusal})>
    readOperationParameters(Request request) async {
  if (request.method == 'GET') {
    return (
      params: Map<String, dynamic>.from(request.url.queryParameters),
      refusal: null,
    );
  }
  final body = await request.readAsString();
  if (body.isEmpty) return (params: <String, dynamic>{}, refusal: null);
  final contentType = request.headers['content-type'] ?? '';
  if (contentType.contains('application/x-www-form-urlencoded')) {
    return (
      params: Map<String, dynamic>.from(formToMap(body)),
      refusal: null,
    );
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException catch (e) {
    return (
      params: <String, dynamic>{},
      refusal: outcome(
        400,
        fhir.IssueType.invalid,
        'Request body is not JSON: ${e.message}',
      ),
    );
  }
  if (decoded is! Map<String, dynamic>) {
    return (
      params: <String, dynamic>{},
      refusal: outcome(
        400,
        fhir.IssueType.invalid,
        'Request body must be a JSON object',
      ),
    );
  }
  if (decoded['resourceType'] == 'Parameters') {
    if (parametersProblem(decoded) case final problem?) {
      return (
        params: <String, dynamic>{},
        refusal: outcome(400, fhir.IssueType.invalid, problem),
      );
    }
    return (params: parametersToMap(decoded), refusal: null);
  }
  return (params: decoded, refusal: null);
}

/// Reads named fields of a JSON object a client sent, and records each one
/// whose JSON type is wrong instead of throwing.
///
/// `params['code'] as String?` throws a TypeError when the client sent a
/// number, and the handler's catch-all answered that 500 (found by
/// test/fuzz/server_request_fuzz.dart; rows in
/// every_route_refuses_wrongly_typed_fields_test.dart). The types are the
/// operation's: ValueSet-validate-code, for one, types `code` as code and
/// `coding` as Coding, so a Parameters body carries `valueCode` (a JSON
/// string) and `valueCoding` (a JSON object). Read every field, then return
/// [refusal] when it is not null.
const _minInt32 = -2147483648;
const _maxInt32 = 2147483647;
// Stands for a number too large for any int; outside the range above.
const int _outOfRange = _maxInt32 + 1;

final class ClientFields {
  ClientFields(this._map);

  final Map<String, dynamic> _map;
  final List<String> _wrong = [];

  /// [name] as a string; null when absent or of the wrong type. With
  /// [from], the field is read from that object instead, and reported as
  /// `within.name`.
  String? string(String name, {Map<String, dynamic>? from, String? within}) =>
      _typed<String>(name, 'a string', from, within);

  /// [name] as an integer: a JSON number with no fraction, or (from a
  /// query string or form, where every value is text) the FHIR integer
  /// form, R4B datatypes.html: `[0]|[-+]?[1-9][0-9]*`.
  int? integer(String name) {
    final value = _map[name];
    final number = switch (value) {
      null => null,
      final int n => n,
      final String text when RegExp(r'^(0|[-+]?[1-9][0-9]*)$').hasMatch(text) =>
        int.tryParse(text) ?? _outOfRange,
      _ => _outOfRange,
    };
    // The same row of datatypes.html: "A signed integer in the range
    // −2,147,483,648..2,147,483,647 (32-bit...)".
    if (number == null || (number >= _minInt32 && number <= _maxInt32)) {
      return number;
    }
    _wrong.add('"$name" must be an integer');
    return null;
  }

  /// [name] as a JSON object.
  Map<String, dynamic>? object(String name) =>
      _typed<Map<String, dynamic>>(name, 'a JSON object', null, null);

  T? _typed<T>(
    String name,
    String what,
    Map<String, dynamic>? from,
    String? within,
  ) {
    final value = (from ?? _map)[name];
    if (value == null || value is T) return value as T?;
    _wrong.add('"${within == null ? '' : '$within.'}$name" must be $what');
    return null;
  }

  /// The fields of the wrong type, joined; null when there were none.
  String? get problem => _wrong.isEmpty ? null : _wrong.join('; ');

  /// A 400 naming every field of the wrong type, or null.
  Response? get refusal => problem == null
      ? null
      : outcome(400, fhir.IssueType.invalid, 'Wrong parameter type: $problem');
}
