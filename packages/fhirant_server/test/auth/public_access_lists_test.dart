import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
// The public library only: what Scarab imports (hipaa-program
// REQUEST-fhirant item 10; REQUEST-scarab items 11 and 16).
import 'package:fhirant_server/fhirant_server.dart';
import 'package:test/test.dart';

/// The clinician write list and the staff-record ownership check, as a
/// phone that syncs with this server reads them, so the two cannot drift
/// apart (role_scopes.dart: "One list, for this server and for the phones
/// that sync with it").
void main() {
  test('the clinician write list is the one the server holds', () {
    expect(clinicianWriteTypes, contains('AllergyIntolerance'));
    expect(clinicianWriteTypes, isNot(contains('Person')));
    expect(clinicianWriteTypes.toSet(), hasLength(clinicianWriteTypes.length));
  });

  test("the ownership check answers for a person's own staff record", () async {
    const me = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
    const them = 'urn:uuid:00000000-0000-4000-8000-00000000000b';
    final db = FhirAntDb(NativeDatabase.memory());
    addTearDown(db.close);
    expect(await wholeHistoryIsOwnBy(me, 'Practitioner', 'p', db), isNull);
    expect(await wholeHistoryIsOwnBy(me, 'NotAType', 'p', db), isFalse);
    await db.saveResource(
      fhir.Practitioner.fromJson({
        'resourceType': 'Practitioner',
        'id': 'p',
        'identifier': [
          // personIdSystem (request_authorization.dart).
          {'system': 'urn:ietf:rfc:3986', 'value': me},
        ],
      }),
    );
    expect(await wholeHistoryIsOwnBy(me, 'Practitioner', 'p', db), isTrue);
    expect(await wholeHistoryIsOwnBy(them, 'Practitioner', 'p', db), isFalse);
  });
}
