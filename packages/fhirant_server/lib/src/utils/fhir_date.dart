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
/// fhir_r4 0.16.0 refuses these too, but only by throwing while the whole
/// request is read; checked here first so the answer names the element.
/// fhir_r4 0.15.0 did not refuse them: it read "2025-13-45" as "2025" and
/// kept "2025-02-30" (measured 2026-12-13), so a forecast for
/// "2025-13-45" answered 200, dated 2025-01-01 (review of PR #173).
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

/// The R4B `dateTime` regex (profiles-types.json 4.3.0, `dateTime.value`,
/// read 2026-12-13, verbatim).
final RegExp _fhirDateTime = RegExp(
  '^([0-9]([0-9]([0-9][1-9]|[1-9]0)|[1-9]00)|[1-9]000)'
  '(-(0[1-9]|1[0-2])(-(0[1-9]|[1-2][0-9]|3[0-1])'
  r'(T([01][0-9]|2[0-3]):[0-5][0-9]:([0-5][0-9]|60)(\.[0-9]+)?'
  r'(Z|(\+|-)((0[0-9]|1[0-3]):[0-5][0-9]|14:00)))?)?)?$',
);

/// Why [value] is not a FHIR R4B `dateTime`, or null when it is one: the
/// regex above, and its date part a day the calendar has (the type's
/// description, profiles-types.json 4.3.0: "Dates SHALL be valid dates").
///
/// Checked here, as [fhirDateProblem] is, so the answer names the element.
/// fhir_r4 0.15.0 read "2025-13-45" as "2025", and checked the day only in
/// an `assert`, off in the compiled server and the release app, so
/// "2025-02-30" became 2025-03-02 there (review of PR #173).
String? fhirDateTimeProblem(String value) {
  if (!_fhirDateTime.hasMatch(value)) {
    return '"$value" is not a FHIR dateTime.';
  }
  final datePart = value.split('T').first;
  return fhirDateProblem(datePart);
}
