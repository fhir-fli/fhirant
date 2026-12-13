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
  return (
    params: decoded['resourceType'] == 'Parameters'
        ? parametersToMap(decoded)
        : decoded,
    refusal: null,
  );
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
final class ClientFields {
  ClientFields(this._map);

  final Map<String, dynamic> _map;
  final List<String> _wrong = [];

  /// [name] as a string; null when absent or of the wrong type. With
  /// [from], the field is read from that object instead, and reported as
  /// `within.name`.
  String? string(String name, {Map<String, dynamic>? from, String? within}) =>
      _typed<String>(name, 'a string', from, within);

  /// [name] as a boolean.
  bool? boolean(String name) => _typed<bool>(name, 'a boolean', null, null);

  /// [name] as an integer: a JSON number with no fraction, or (from a
  /// query string or form, where every value is text) a string of digits.
  int? integer(String name) {
    final value = _map[name];
    if (value == null || value is int) return value as int?;
    if (value is String && int.tryParse(value) != null) {
      return int.parse(value);
    }
    _wrong.add('"$name" must be an integer');
    return null;
  }

  /// [name] as a JSON object.
  Map<String, dynamic>? object(String name) =>
      _typed<Map<String, dynamic>>(name, 'a JSON object', null, null);

  /// [name] as a JSON array.
  List<dynamic>? array(String name) =>
      _typed<List<dynamic>>(name, 'a JSON array', null, null);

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
