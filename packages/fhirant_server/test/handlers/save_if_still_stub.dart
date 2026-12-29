import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:mocktail/mocktail.dart';

/// PUT, PATCH, $meta-add and $meta-delete save with
/// `saveResourceIfStill`. On a mocked store that save goes on to
/// `saveResource`, which is what these tests stub and verify; the version
/// check itself is the real store's (fhirant_db save_if_still_test.dart,
/// and auth/signed_note_rule_test.dart over HTTP).
void forwardSaveIfStill(FhirAntDb mockDb) {
  when(() => mockDb.latestVersionId(any(), any()))
      .thenAnswer((_) async => null);
  when(
    () => mockDb.saveResourceIfStill(
      any(),
      judged: any(named: 'judged'),
      ifMatchVersion: any(named: 'ifMatchVersion'),
      mergeTags: any(named: 'mergeTags'),
    ),
  ).thenAnswer(
    (i) => mockDb.saveResource(
      i.positionalArguments.first as fhir.Resource,
      ifMatchVersion: i.namedArguments[#ifMatchVersion] as String?,
      mergeTags: i.namedArguments[#mergeTags] as bool? ?? true,
    ),
  );
}
