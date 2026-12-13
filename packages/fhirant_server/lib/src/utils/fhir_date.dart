/// The R4B `date` regex (profiles-types.json 4.3.0, `date.value`,
/// structuredefinition-regex extension, read 2026-12-13, verbatim).
final RegExp _fhirDate = RegExp(
  '^([0-9]([0-9]([0-9][1-9]|[1-9]0)|[1-9]00)|[1-9]000)'
  r'(-(0[1-9]|1[0-2])(-(0[1-9]|[1-2][0-9]|3[0-1]))?)?$',
);

/// Why [value] is not a FHIR R4B `date`, or null when it is one.
///
/// R4B profiles-types.json 4.3.0, the `date` type's description (verbatim):
/// "A date or partial date (e.g. just year or year + month). There is no
/// time zone. The format is a union of the schema types gYear, gYearMonth
/// and date. Dates SHALL be valid dates." So the regex above, and a full
/// date must be a day the calendar has (2025-02-30 matches the regex and
/// is not one).
///
/// Checked here because fhir_r4 0.15.0's `FhirDate.fromString` does not:
/// it reads "2025-13-45" as "2025" and keeps "2025-02-30" (measured
/// 2026-12-13), so a forecast for "2025-13-45" answered 200, dated
/// 2025-01-01 (review of PR #173).
String? fhirDateProblem(String value) {
  final m = _fhirDate.firstMatch(value);
  if (m == null) {
    return '"$value" is not a FHIR date (YYYY, YYYY-MM or YYYY-MM-DD).';
  }
  final parts = value.split('-').map(int.parse).toList();
  if (parts.length == 3) {
    final d = DateTime.utc(parts[0], parts[1], parts[2]);
    if (d.month != parts[1] || d.day != parts[2]) {
      return '"$value" is not a day the calendar has (FHIR: "Dates SHALL '
          'be valid dates").';
    }
  }
  return null;
}
