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
      stillAllowed: any(named: 'stillAllowed'),
    ),
  ).thenAnswer(
    (i) => mockDb.saveResource(
      i.positionalArguments.first as fhir.Resource,
      ifMatchVersion: i.namedArguments[#ifMatchVersion] as String?,
      mergeTags: i.namedArguments[#mergeTags] as bool? ?? true,
    ),
  );
}

/// DELETE deletes with `deleteResourceIfStill`. On a mocked store it goes
/// on to `deleteResource`, which is what these tests stub and verify.
void forwardDeleteIfStill(FhirAntDb mockDb) {
  when(() => mockDb.latestVersionId(any(), any()))
      .thenAnswer((_) async => null);
  when(
    () => mockDb.deleteResourceIfStill(
      any(),
      any(),
      judged: any(named: 'judged'),
      ifMatchVersion: any(named: 'ifMatchVersion'),
    ),
  ).thenAnswer((i) {
    final type = i.positionalArguments[0] as fhir.R4ResourceType;
    final id = i.positionalArguments[1] as String;
    final ifMatch = i.namedArguments[#ifMatchVersion] as String?;
    // As the tests stub it: with the argument only when one was sent.
    return ifMatch == null
        ? mockDb.deleteResource(type, id)
        : mockDb.deleteResource(type, id, ifMatchVersion: ifMatch);
  });
}
