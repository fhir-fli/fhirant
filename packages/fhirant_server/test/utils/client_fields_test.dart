import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:test/test.dart';

/// ClientFields.integer takes R4B's integer: the form
/// `[0]|[-+]?[1-9][0-9]*`, in the range −2,147,483,648..2,147,483,647
/// (datatypes.html, read 2026-12-12). A number past the range used to be
/// read as absent (review of PR #173).
void main() {
  int? read(Object value) {
    final f = ClientFields({'count': value});
    final n = f.integer('count');
    return f.problem == null ? n : -1;
  }

  test('integers in range are read, from JSON or text', () {
    expect(read(5), 5);
    expect(read('2147483647'), 2147483647);
    expect(read('-2147483648'), -2147483648);
    expect(read('+7'), 7);
    expect(read('0'), 0);
  });

  test('anything else is the wrong type, never absent', () {
    for (final bad in <Object>[
      '2147483648',
      '99999999999999999999',
      2147483648,
      '0x10',
      ' 5',
      '05',
      '5.0',
      5.0,
      true,
    ]) {
      expect(read(bad), -1, reason: '$bad');
    }
  });
}
