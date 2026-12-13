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

  test('FHIR dateTimes are accepted', () {
    for (final d in [
      '2025',
      '2025-06',
      '2025-06-01',
      '2025-06-01T10:30:00Z',
      '2025-06-01T10:30:00.123-05:00',
      '2025-06-01T23:59:59+14:00',
      '2016-12-31T23:59:60Z',
      '2024-02-29T00:00:00Z',
    ]) {
      expect(fhirDateTimeProblem(d), isNull, reason: d);
    }
  });

  // The calendar check runs here, not only the regex: fhir_r4 0.15.0 lets
  // these through with asserts off (the compiled server, the release app).
  test('what is not a FHIR dateTime is refused', () {
    for (final d in [
      '',
      '2025-13-45',
      '2025-02-30',
      '2025-02-30T10:00:00Z',
      '2023-02-29T00:00:00Z',
      '2025-06-31T00:00:00Z',
      '2025-06-01T10:30:00',
      '2025-06-01T24:00:00Z',
      '2025-06-01T10:30Z',
    ]) {
      expect(fhirDateTimeProblem(d), isNotNull, reason: d);
    }
  });
}
