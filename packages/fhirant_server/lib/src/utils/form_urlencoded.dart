import 'dart:convert';

/// Parses an `application/x-www-form-urlencoded` body the way the URL
/// Standard does. It never fails: a `%` not followed by two hex digits is
/// kept as it is, and bytes that are not UTF-8 become U+FFFD.
///
/// `Uri.splitQueryString` and `Uri.decodeQueryComponent` throw instead
/// (ArgumentError for `%ZZ` or a lone `%`, FormatException for `%E9`;
/// measured 2026-12-12), and each handler that used them answered such a
/// body 500 (found by test/fuzz/server_request_fuzz.dart; rows in
/// every_route_refuses_wrongly_typed_fields_test.dart).
///
/// URL Standard (url.spec.whatwg.org, downloaded 2026-12-12), §5.1,
/// verbatim: "Let sequences be the result of splitting input on 0x26 (&)."
/// … "If bytes is the empty byte sequence, then continue." … "Replace any
/// 0x2B (+) in name and value with 0x20 (SP)." "Let nameString and
/// valueString be the result of running UTF-8 decode without BOM on the
/// percent-decoding of name and value, respectively." §1.3 percent-decode:
/// "if byte is 0x25 (%) and the next two bytes after byte in input are not
/// in the ranges 0x30 (0) to 0x39 (9), 0x41 (A) to 0x46 (F), and 0x61 (a)
/// to 0x66 (f), all inclusive, append byte to output." Encoding Standard §6:
/// UTF-8 decode without BOM runs the decoder with "replacement".
///
/// One difference remains: the standard parses bytes, and this takes the
/// body as text from shelf's readAsString, which drops a raw byte-order
/// mark at the very start of the body (measured 2026-12-12, review of PR
/// #173). Such a body's first name loses a leading U+FEFF it would keep
/// under the standard. An escaped one (`%EF%BB%BF`) is kept.
List<(String, String)> parseFormUrlencoded(String body) {
  final output = <(String, String)>[];
  for (final bytes in body.split('&')) {
    if (bytes.isEmpty) continue;
    final equals = bytes.indexOf('=');
    final name = equals < 0 ? bytes : bytes.substring(0, equals);
    final value = equals < 0 ? '' : bytes.substring(equals + 1);
    output.add((_decode(name), _decode(value)));
  }
  return output;
}

/// [parseFormUrlencoded] as a map; a repeated name keeps its last value,
/// as `Uri.splitQueryString` did.
Map<String, String> formToMap(String body) => {
      for (final (name, value) in parseFormUrlencoded(body)) name: value,
    };

/// [parseFormUrlencoded] as a map keeping every value of a repeated name
/// (a repeated search parameter is an AND join, R4 3.1.1.4.17).
Map<String, List<String>> formToMapAll(String body) {
  final result = <String, List<String>>{};
  for (final (name, value) in parseFormUrlencoded(body)) {
    (result[name] ??= <String>[]).add(value);
  }
  return result;
}

String _decode(String part) {
  final input = utf8.encode(part.replaceAll('+', ' '));
  final output = <int>[];
  for (var i = 0; i < input.length; i++) {
    final byte = input[i];
    if (byte == 0x25 &&
        i + 2 < input.length &&
        _isHex(input[i + 1]) &&
        _isHex(input[i + 2])) {
      output
          .add(int.parse(String.fromCharCodes(input, i + 1, i + 3), radix: 16));
      i += 2;
    } else {
      output.add(byte);
    }
  }
  // Dart's decoder drops a leading byte-order mark (measured 2026-12-12);
  // the standard's "UTF-8 decode without BOM" keeps it, so it is put back.
  final text = utf8.decode(output, allowMalformed: true);
  final bom = output.length >= 3 &&
      output[0] == 0xEF &&
      output[1] == 0xBB &&
      output[2] == 0xBF;
  return bom && !text.startsWith('\uFEFF') ? '\uFEFF$text' : text;
}

bool _isHex(int b) =>
    (b >= 0x30 && b <= 0x39) ||
    (b >= 0x41 && b <= 0x46) ||
    (b >= 0x61 && b <= 0x66);
