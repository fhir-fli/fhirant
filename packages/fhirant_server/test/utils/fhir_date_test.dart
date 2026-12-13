import 'package:fhirant_server/src/utils/fhir_date.dart';
import 'package:test/test.dart';

void main() {
  test('FHIR dates are accepted', () {
    for (final d in ['2025', '2025-06', '2025-06-01', '2024-02-29', '0001']) {
      expect(fhirDateProblem(d), isNull, reason: d);
    }
  });

  test('what is not a FHIR date is refused', () {
    for (final d in [
      '',
      'abcdefgh',
      '2025-13-45',
      '2025-1-01',
      '2025-02-30',
      '2023-02-29',
      '2025-06-31',
      '0000',
      '2025-06-01T00:00:00Z',
    ]) {
      expect(fhirDateProblem(d), isNotNull, reason: d);
    }
  });
}
