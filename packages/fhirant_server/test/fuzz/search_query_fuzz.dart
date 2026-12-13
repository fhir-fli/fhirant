import 'dart:convert';
import 'dart:typed_data';

import 'package:fhirant_server/src/utils/search_parser.dart';

/// Probe target: any query string through the search parser. It has no
/// documented exception; anything thrown is a crash.
void fuzzTarget(Uint8List data) {
  final text = utf8.decode(data, allowMalformed: true);
  final Map<String, List<String>> params;
  try {
    params = Uri(query: text).queryParametersAll;
  } on FormatException {
    return; // shelf would refuse this query before any handler sees it
  }
  SearchParameterParser.parseQueryParameters(params);
}
