import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/role_scopes.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

import '../integration/test_helpers.dart';

/// What a clinician and registration may change (auth/role_scopes.dart,
/// Grey 2026-12-26), on both sides of the line, for every R4B resource
/// type and one that is none.
void main() {
  // The decided list, written out here on its own so that a change to
  // role_scopes.dart has to change this too.
  const clinicianWrites = {
    'AdverseEvent', 'AllergyIntolerance', 'BodyStructure', 'CarePlan', //
    'CareTeam', 'ClinicalImpression', 'Communication',
    'CommunicationRequest', 'Composition', 'Condition', 'Consent',
    'DetectedIssue', 'DeviceRequest', 'DeviceUseStatement',
    'DiagnosticReport', 'DocumentManifest', 'DocumentReference',
    'Encounter', 'EpisodeOfCare', 'FamilyMemberHistory', 'Flag', 'Goal',
    'ImagingStudy', 'Immunization', 'ImmunizationEvaluation',
    'ImmunizationRecommendation', 'List', 'Media',
    'MedicationAdministration', 'MedicationDispense', 'MedicationRequest',
    'MedicationStatement', 'MolecularSequence', 'NutritionOrder',
    'Observation', 'Procedure', 'QuestionnaireResponse', 'RelatedPerson',
    'RequestGroup', 'RiskAssessment', 'ServiceRequest', 'Specimen',
    'SupplyDelivery', 'SupplyRequest', 'Task', 'VisionPrescription',
  };

  Principal as(String role, {String? personId}) => Principal(
        userId: 7,
        username: role,
        role: role,
        scopes: SmartScopeEnforcer.defaultScopesForRole(role),
        personId: personId,
      );

  group('a clinician, by record type', () {
    final clinician = as('clinician');
    final types = [for (final t in fhir.R4ResourceType.values) t.toString()];

    test('there are 46 record types a clinician writes in full', () {
      expect(clinicianWriteTypes.toSet(), clinicianWrites);
      expect(clinicianWriteTypes, hasLength(46));
      // Proof the loop below runs over every type: R4B has 141.
      expect(types, hasLength(141));
      expect(types, contains('Observation'));
    });

    test('creates, changes and deletes exactly those', () {
      for (final type in types) {
        final full = clinicianWrites.contains(type);
        for (final p in ['c', 'u', 'd']) {
          final expected = full ||
              (type == 'Patient' && p != 'd') ||
              ((type == 'Practitioner' || type == 'PractitionerRole') &&
                  p != 'd') ||
              // One kind, made once, PUT as a phone sends it
              // (copied_from_provenance_test.dart).
              (type == 'Provenance' && p != 'd');
          expect(
            clinician.may(type, p),
            expected,
            reason: '$p on $type',
          );
        }
      }
    });

    test('reads and searches every type but the access log', () {
      for (final type in types) {
        for (final p in ['r', 's']) {
          expect(clinician.may(type, p), type != 'AuditEvent', reason: type);
        }
      }
    });

    test('changes nothing of a type R4B does not have', () {
      for (final p in ['c', 'u', 'd']) {
        expect(clinician.may('NoSuchType', p), isFalse);
      }
    });

    test('billing, setup, scheduling and linking records are refused', () {
      for (final type in [
        'Account', 'ChargeItem', 'Claim', 'ClaimResponse', 'Coverage', //
        'CoverageEligibilityRequest', 'CoverageEligibilityResponse',
        'EnrollmentRequest', 'ExplanationOfBenefit', 'Invoice',
        'Person', 'Appointment', 'AppointmentResponse',
        'Schedule', 'Group', 'MeasureReport', 'ResearchSubject', 'Basic',
        'Organization', 'Location', 'Device', 'Endpoint',
        'HealthcareService', 'Medication', 'Questionnaire',
        'PlanDefinition', 'ActivityDefinition', 'Library', 'ValueSet',
        'CodeSystem', 'StructureDefinition', 'SearchParameter',
        'Subscription',
      ]) {
        expect(clinician.may(type, 'c'), isFalse, reason: type);
      }
      // One kind of Provenance, made once: the notes copied from. `u`
      // for a phone's PUT that makes one; storeRefusal refuses a change
      // (copied_from_provenance_test.dart).
      expect(clinician.may('Provenance', 'c'), isTrue);
      expect(clinician.may('Provenance', 'u'), isTrue);
      expect(clinician.may('Provenance', 'd'), isFalse);
    });
  });

  group('registration', () {
    final clerk = as('registration');

    test('registers patients and relatives, keeps lists, nothing clinical', () {
      expect(clerk.may('Patient', 'c'), isTrue);
      expect(clerk.may('Patient', 'u'), isTrue);
      expect(clerk.may('Patient', 'd'), isFalse);
      expect(clerk.may('RelatedPerson', 'c'), isTrue);
      expect(clerk.may('List', 'd'), isTrue);
      for (final type in ['Observation', 'Condition', 'Encounter']) {
        expect(clerk.may(type, 'r'), isFalse, reason: type);
        expect(clerk.may(type, 'c'), isFalse, reason: type);
      }
    });

    // The decided list (Grey 2026-12-27), written out on its own.
    const reads = {
      'ActivityDefinition',
      'AdministrableProductDefinition',
      'CapabilityStatement',
      'CatalogEntry',
      'ChargeItemDefinition',
      'Citation',
      'ClinicalUseDefinition',
      'CodeSystem',
      'CompartmentDefinition',
      'ConceptMap',
      'DeviceDefinition',
      'DeviceMetric',
      'EventDefinition',
      'Evidence',
      'EvidenceReport',
      'EvidenceVariable',
      'ExampleScenario',
      'GraphDefinition',
      'HealthcareService',
      'ImplementationGuide',
      'Ingredient',
      'InsurancePlan',
      'Library',
      'Location',
      'ManufacturedItemDefinition',
      'Measure',
      'Medication',
      'MedicationKnowledge',
      'MedicinalProductDefinition',
      'MessageDefinition',
      'NamingSystem',
      'NutritionProduct',
      'ObservationDefinition',
      'OperationDefinition',
      'Organization',
      'OrganizationAffiliation',
      'PackagedProductDefinition',
      'PlanDefinition',
      'Questionnaire',
      'RegulatedAuthorization',
      'ResearchDefinition',
      'ResearchElementDefinition',
      'ResearchStudy',
      'SearchParameter',
      'Slot',
      'SpecimenDefinition',
      'StructureDefinition',
      'StructureMap',
      'SubscriptionTopic',
      'Substance',
      'SubstanceDefinition',
      'TerminologyCapabilities',
      'TestReport',
      'TestScript',
      'ValueSet',
    };

    test('reads its own records and the 55 types that name no one', () {
      final types = [for (final t in fhir.R4ResourceType.values) t.toString()];
      expect(types, hasLength(141));
      expect(registrationReadTypes.toSet(), reads);
      expect(reads, hasLength(55));
      for (final type in types) {
        final expected = reads.contains(type) ||
            {'Patient', 'RelatedPerson', 'List'}.contains(type);
        for (final p in ['r', 's']) {
          expect(clerk.may(type, p), expected, reason: '$p on $type');
        }
      }
      for (final type in reads) {
        for (final p in ['c', 'u', 'd']) {
          expect(clerk.may(type, p), isFalse, reason: '$p on $type');
        }
      }
    });

    // R4B resourcelist.html, Security Category tab (read 2026-12-27),
    // written out here: the types it says hold individual data. Being
    // outside the Patient compartment is not enough on its own:
    // GuidanceResponse, for one, is outside it and names a patient.
    const patientCategory = {
      'Account', 'AdverseEvent', 'AllergyIntolerance', 'Appointment', //
      'AppointmentResponse', 'BiologicallyDerivedProduct', 'BodyStructure',
      'CarePlan', 'CareTeam', 'ChargeItem', 'Claim', 'ClaimResponse',
      'ClinicalImpression', 'Communication', 'CommunicationRequest',
      'Condition', 'Consent', 'Contract', 'Coverage',
      'CoverageEligibilityRequest', 'CoverageEligibilityResponse',
      'DetectedIssue', 'DeviceRequest', 'DeviceUseStatement',
      'DiagnosticReport', 'Encounter', 'EnrollmentRequest',
      'EnrollmentResponse', 'EpisodeOfCare', 'ExplanationOfBenefit',
      'FamilyMemberHistory', 'Flag', 'Goal', 'GuidanceResponse',
      'ImagingStudy', 'Immunization', 'ImmunizationEvaluation',
      'ImmunizationRecommendation', 'Invoice', 'Linkage', 'Media',
      'MedicationAdministration', 'MedicationDispense', 'MedicationRequest',
      'MedicationStatement', 'MolecularSequence', 'NutritionOrder',
      'Observation', 'Patient', 'PaymentNotice', 'PaymentReconciliation',
      'Person', 'Procedure', 'QuestionnaireResponse', 'RelatedPerson',
      'ResearchSubject', 'RiskAssessment', 'ServiceRequest', 'Specimen',
      'SupplyDelivery', 'SupplyRequest', 'VisionPrescription',
    };
    const individualCategory = {'Practitioner', 'PractitionerRole'};
    const notClassified = {
      'AuditEvent', 'Basic', 'Binary', 'Bundle', 'Composition', //
      'DocumentManifest', 'DocumentReference', 'List', 'MessageHeader',
      'Provenance', 'Task',
    };

    test('none of those types is one R4B says holds individual data', () {
      expect(patientCategory, hasLength(62));
      expect(patientCategory, contains('GuidanceResponse'));
      expect(reads.intersection(patientCategory), isEmpty);
      expect(reads.intersection(individualCategory), isEmpty);
      expect(reads.intersection(notClassified), isEmpty);
    });

    test('none of those types is in the Patient compartment', () {
      final compartment = compartmentDefinitions['Patient']!.keys.toSet();
      expect(compartment, contains('Observation'));
      expect(reads.intersection(compartment), isEmpty);
    });

    test('is a role an account can be given', () {
      expect(SmartScopeEnforcer.defaultScopesForRole('registration'),
          registrationScopes);
    });
  });

  group('what an app asking for every type is given', () {
    test('a clinician asking for user/*.* gets their list, not only reads', () {
      final granted = SmartScopeEnforcer.grantScopes(
        ['user/*.*'],
        SmartScopeEnforcer.defaultScopesForRole('clinician'),
      );
      expect(granted, contains('user/*.rs'));
      expect(granted, contains('user/Observation.cud'));
      expect(granted, contains('user/Patient.cu'));
      expect(granted, isNot(contains('user/Organization.cud')));
      expect(
        SmartScopeEnforcer.isAuthorized(granted, 'Organization', 'c'),
        isFalse,
      );
    });

    test('a narrower request stays narrow', () {
      expect(
        SmartScopeEnforcer.grantScopes(
          ['user/*.rs'],
          SmartScopeEnforcer.defaultScopesForRole('clinician'),
        ),
        ['user/*.rs'],
      );
      expect(
        SmartScopeEnforcer.grantScopes(
          ['user/Observation.c'],
          SmartScopeEnforcer.defaultScopesForRole('clinician'),
        ),
        ['user/Observation.c'],
      );
    });
  });

  group('over HTTP', () {
    late FhirAntDb db;
    late Handler handler;
    late String clinician;
    late String admin;
    late String clerk;
    late String other;
    const nursePerson = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
    const otherPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000b';
    // Their staff records' ids: their person ids (staffRecordIdOf).
    const meId = '00000000-0000-4000-8000-00000000000a';
    const themId = '00000000-0000-4000-8000-00000000000b';

    Future<String> person(String username, String personId) async {
      final token = await issueTestToken(db, username: username);
      final account = (await db.getUserByUsername(username))!;
      await db.customStatement(
        'UPDATE users SET person_id = ? WHERE id = ?',
        [personId, account.id],
      );
      return token;
    }

    setUp(() async {
      final server = await createTestServer();
      db = server.db;
      handler = server.handler;
      clinician = await person('nurse', nursePerson);
      other = await person('other', otherPerson);
      admin = await issueTestToken(db, username: 'admin', role: 'admin');
      clerk = await issueTestToken(db, username: 'clerk', role: 'registration');
    });

    tearDown(() async => db.close());

    Future<(int, Map<String, dynamic>)> send(
      String method,
      String path,
      String token, [
      Map<String, dynamic>? body,
    ]) async {
      final r = await handler(
        testRequest(
          method,
          path,
          body: body == null ? null : jsonEncode(body),
          headers: {'content-type': 'application/fhir+json'},
          authToken: token,
        ),
      );
      final text = await r.readAsString();
      return (
        r.statusCode,
        text.isEmpty
            ? <String, dynamic>{}
            : jsonDecode(text) as Map<String, dynamic>,
      );
    }

    Map<String, dynamic> patient(String id, {List<String>? links}) => {
          'resourceType': 'Patient',
          'id': id,
          'name': [
            {'family': 'Achieng'},
          ],
          if (links != null)
            'link': [
              for (final l in links)
                {
                  'other': {'reference': 'Patient/$l'},
                  'type': 'replaced-by',
                },
            ],
        };

    Map<String, dynamic> practitioner(String id, String personId) => {
          'resourceType': 'Practitioner',
          'id': id,
          'identifier': [
            {'system': personIdSystem, 'value': personId},
          ],
        };

    Map<String, dynamic> role(String id, String practitionerId) => {
          'resourceType': 'PractitionerRole',
          'id': id,
          'practitioner': {'reference': 'Practitioner/$practitionerId'},
        };

    test('a clinician writes an Observation and no Organization', () async {
      final (obs, _) = await send('PUT', '/Observation/o1', clinician, {
        'resourceType': 'Observation',
        'id': 'o1',
        'status': 'final',
        'code': {'text': 'weight'},
      });
      expect(obs, 201);
      final (org, body) = await send('PUT', '/Organization/g1', clinician, {
        'resourceType': 'Organization',
        'id': 'g1',
        'name': 'Clinic',
      });
      expect(org, 403, reason: '$body');
    });

    test('a clinician registers and corrects a patient', () async {
      expect(
          (await send('PUT', '/Patient/p1', clinician, patient('p1'))).$1, 201);
      final changed = {
        ...patient('p1'),
        'birthDate': '1990-01-01',
      };
      expect((await send('PUT', '/Patient/p1', clinician, changed)).$1, 200);
    });

    test('a clinician deletes no patient, the administrator does', () async {
      await send('PUT', '/Patient/p1', admin, patient('p1'));
      expect((await send('DELETE', '/Patient/p1', clinician)).$1, 403);
      expect(
          (await send('DELETE', '/Patient?name=Achieng', clinician)).$1, 403);
      expect((await send('DELETE', '/Patient/p1', admin)).$1, 204);
    });

    test('a clinician links or unlinks no patients, the administrator does',
        () async {
      await send('PUT', '/Patient/p1', admin, patient('p1'));
      await send('PUT', '/Patient/p2', admin, patient('p2'));
      final (linked, body) = await send(
          'PUT', '/Patient/p1', clinician, patient('p1', links: ['p2']));
      expect(linked, 403, reason: '$body');
      expect(
        (await send('PUT', '/Patient/p1', admin, patient('p1', links: ['p2'])))
            .$1,
        200,
      );
      // Unlinking is refused too, and so is a change that keeps the link
      // but points it elsewhere.
      expect(
          (await send('PUT', '/Patient/p1', clinician, patient('p1'))).$1, 403);
      expect(
        (await send(
          'PUT',
          '/Patient/p1',
          clinician,
          patient('p1', links: ['p3']),
        ))
            .$1,
        403,
      );
      // A change that leaves the link as it was goes through.
      expect(
        (await send('PUT', '/Patient/p1', clinician, {
          ...patient('p1', links: ['p2']),
          'gender': 'female',
        }))
            .$1,
        200,
      );
    });

    test('the same rules hold inside a Bundle', () async {
      await send('PUT', '/Patient/p1', admin, patient('p1'));
      Map<String, dynamic> bundle(Map<String, dynamic> request,
              [Map<String, dynamic>? resource]) =>
          {
            'resourceType': 'Bundle',
            'type': 'transaction',
            'entry': [
              {
                if (resource != null) 'resource': resource,
                'request': request,
              },
            ],
          };
      expect(
        (await send(
          'POST',
          '/',
          clinician,
          bundle({'method': 'DELETE', 'url': 'Patient/p1'}),
        ))
            .$1,
        403,
      );
      expect(
        (await send(
          'POST',
          '/',
          clinician,
          bundle(
            {'method': 'PUT', 'url': 'Patient/p1'},
            patient('p1', links: ['p2']),
          ),
        ))
            .$1,
        403,
      );
      expect(
        (await send(
          'POST',
          '/',
          clinician,
          bundle(
            {'method': 'PUT', 'url': 'Practitioner/x'},
            practitioner('x', otherPerson),
          ),
        ))
            .$1,
        403,
      );
    });

    test("a person writes their own staff records and no one else's", () async {
      expect(
        (await send('PUT', '/Practitioner/$meId', clinician,
                practitioner(meId, nursePerson)))
            .$1,
        201,
      );
      expect(
        (await send('PUT', '/PractitionerRole/r1', clinician, role('r1', meId)))
            .$1,
        201,
      );
      // Someone else's.
      expect(
        (await send('PUT', '/Practitioner/$themId', clinician,
                practitioner(themId, otherPerson)))
            .$1,
        403,
      );
      await send('PUT', '/Practitioner/$themId', other,
          practitioner(themId, otherPerson));
      expect(
        (await send(
                'PUT', '/PractitionerRole/r2', clinician, role('r2', themId)))
            .$1,
        403,
      );
      // Taking over another's record by writing one's own id into it.
      expect(
        (await send('PUT', '/Practitioner/$themId', clinician,
                practitioner(themId, nursePerson)))
            .$1,
        403,
      );
      // Moving one's role onto another's Practitioner, or another's role
      // onto one's own.
      expect(
        (await send(
                'PUT', '/PractitionerRole/r1', clinician, role('r1', themId)))
            .$1,
        403,
      );
      await send('PUT', '/PractitionerRole/r3', other, role('r3', themId));
      expect(
        (await send('PUT', '/PractitionerRole/r3', clinician, role('r3', meId)))
            .$1,
        403,
      );
      // An account that is no phone person's has no staff record to write.
      expect(
        (await send('PUT', '/Practitioner/x', clerk,
                practitioner('x', nursePerson)))
            .$1,
        403,
      );
      // The administrator writes anyone's.
      expect(
        (await send('PUT', '/Practitioner/$themId', admin,
                practitioner(themId, otherPerson)))
            .$1,
        200,
      );
    });

    test('a clinician creates no linked patient, whatever id the body names',
        () async {
      await send('PUT', '/Patient/p2', admin, patient('p2'));
      await send('PUT', '/Patient/p1', admin, patient('p1', links: ['p2']));
      // Review 2026-12-26: a POST whose body named a linked patient's id
      // was compared with that patient, and its link kept.
      expect(
        (await send(
                'POST', '/Patient', clinician, patient('p1', links: ['p2'])))
            .$1,
        403,
      );
      expect(
        (await send(
                'POST', '/Patient', clinician, patient('new', links: ['p2'])))
            .$1,
        403,
      );
      expect(
        (await send('POST', '/Patient', clinician, patient('p1'))).$1,
        201,
      );
    });

    test('every part of a link counts', () async {
      Map<String, dynamic> byIdentifier(String value,
              {bool modifier = false}) =>
          {
            ...patient('p1'),
            'link': [
              {
                'other': {
                  'identifier': {'system': 'urn:x', 'value': value},
                },
                'type': 'seealso',
                if (modifier)
                  'modifierExtension': [
                    {'url': 'http://example.org/x', 'valueBoolean': true},
                  ],
              },
            ],
          };
      await send('PUT', '/Patient/p1', admin, byIdentifier('A'));
      expect(
          (await send('PUT', '/Patient/p1', clinician, byIdentifier('B'))).$1,
          403);
      expect(
        (await send('PUT', '/Patient/p1', clinician,
                byIdentifier('A', modifier: true)))
            .$1,
        403,
      );
      expect(
        (await send('PUT', '/Patient/p1', clinician, {
          ...byIdentifier('A'),
          'gender': 'male',
        }))
            .$1,
        200,
      );
    });

    test("a label on another person's staff record is a change to it",
        () async {
      await send('PUT', '/Practitioner/$themId', other,
          practitioner(themId, otherPerson));
      final meta = {
        'resourceType': 'Parameters',
        'parameter': [
          {
            'name': 'meta',
            'valueMeta': {
              'tag': [
                {'system': 'urn:x', 'code': 'y'},
              ],
            },
          },
        ],
      };
      expect(
        (await send(
                'POST', '/Practitioner/$themId/\$meta-add', clinician, meta))
            .$1,
        403,
      );
      expect(
        (await send(
          'POST',
          '/Practitioner/$themId/\$meta-delete',
          clinician,
          meta,
        ))
            .$1,
        403,
      );
      await send('PUT', '/Practitioner/$meId', clinician,
          practitioner(meId, nursePerson));
      expect(
        (await send('POST', '/Practitioner/$meId/\$meta-add', clinician, meta))
            .$1,
        200,
      );
    });

    // Reviews of 2026-12-30 and 2026-12-31: a person could put their id on
    // the staff record an administrator made for them, and could not read
    // it first, so a sync that settles what they send against what they
    // read replaced it whole.
    test(
        'a clerk reads the staff record kept at her own id before it '
        "carries her person id, with its role, and no one else's", () async {
      const ritaPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000c';
      const ritaId = '00000000-0000-4000-8000-00000000000c';
      const saraPerson = 'urn:uuid:00000000-0000-4000-8000-00000000000d';
      const saraId = '00000000-0000-4000-8000-00000000000d';
      Future<String> clerkWith(String name, String personId) async {
        final token =
            await issueTestToken(db, username: name, role: 'registration');
        final account = (await db.getUserByUsername(name))!;
        await db.customStatement(
          'UPDATE users SET person_id = ? WHERE id = ?',
          [personId, account.id],
        );
        return token;
      }

      final rita = await clerkWith('rita', ritaPerson);
      final sara = await clerkWith('sara', saraPerson);
      Map<String, dynamic> staff(String id, [String? carries]) => {
            'resourceType': 'Practitioner',
            'id': id,
            if (carries != null)
              'identifier': [
                {'system': personIdSystem, 'value': carries},
              ],
            'name': [
              {'text': 'Made by the administrator'},
            ],
          };
      Map<String, dynamic> role(String id, String reference) => {
            'resourceType': 'PractitionerRole',
            'id': id,
            'practitioner': {'reference': reference},
          };
      for (final made in [
        staff(ritaId),
        staff(themId),
        staff('no-ones'),
        role('rita-plain', 'Practitioner/$ritaId'),
        role('rita-full', 'https://example.org/fhir/Practitioner/$ritaId'),
        role('rita-versioned', 'Practitioner/$ritaId/_history/1'),
        role('theirs', 'Practitioner/$themId'),
      ]) {
        final (status, _) = await send(
          'PUT',
          '/${made['resourceType']}/${made['id']}',
          admin,
          made,
        );
        expect(status, 201, reason: '${made['id']}');
      }
      // At Sara's id, a record that carried another person's id once and
      // carries none now (no route stores that; the store holds it).
      await db.saveResource(fhir.Resource.fromJson(staff(saraId, otherPerson)));
      await db.saveResource(fhir.Resource.fromJson(staff(saraId)));

      for (final path in [
        '/Practitioner/$ritaId',
        '/Practitioner/$ritaId/_history',
        '/Practitioner/$ritaId/_history/1',
        '/PractitionerRole/rita-plain',
        '/PractitionerRole/rita-full',
        '/PractitionerRole/rita-versioned',
        '/PractitionerRole/rita-full/_history',
      ]) {
        expect((await send('GET', path, rita)).$1, 200, reason: path);
      }
      for (final path in [
        '/Practitioner/$themId',
        '/Practitioner/no-ones',
        '/Practitioner/never-held',
        '/PractitionerRole/theirs',
        '/PractitionerRole/theirs/_history',
        '/Practitioner/$saraId',
      ]) {
        expect((await send('GET', path, rita)).$1, 404, reason: path);
      }
      for (final path in [
        '/Practitioner/$saraId',
        '/Practitioner/$saraId/_history',
        '/Practitioner/$ritaId',
        '/PractitionerRole/rita-plain',
      ]) {
        expect((await send('GET', path, sara)).$1, 404, reason: path);
      }
      // A history of every record gives her those and no other staff
      // record.
      final (status, all) = await send('GET', '/_history', rita);
      expect(status, 200);
      final staffKeys = {
        for (final e in (all['entry'] as List? ?? const <dynamic>[]))
          if ((e as Map)['resource'] case final Map<dynamic, dynamic> r)
            if ('${r['resourceType']}'.startsWith('Practitioner'))
              '${r['resourceType']}/${r['id']}',
      };
      expect(staffKeys, {
        'Practitioner/$ritaId',
        'PractitionerRole/rita-plain',
        'PractitionerRole/rita-full',
        'PractitionerRole/rita-versioned',
      });
      // It is hers to put her id on, and then to change.
      final (put, _) = await send(
        'PUT',
        '/Practitioner/$ritaId',
        rita,
        staff(ritaId, ritaPerson),
      );
      expect(put, 200);
      expect((await send('GET', '/Practitioner/$ritaId', rita)).$1, 200);
    });

    test('a person has one Practitioner, carrying their id alone', () async {
      final both = {
        ...practitioner(meId, nursePerson),
        'identifier': [
          {'system': personIdSystem, 'value': nursePerson},
          {'system': personIdSystem, 'value': otherPerson},
        ],
      };
      expect(
          (await send('PUT', '/Practitioner/$meId', clinician, both)).$1, 403);
      expect(
        (await send('PUT', '/Practitioner/$meId', clinician,
                practitioner(meId, nursePerson)))
            .$1,
        201,
      );
      expect(
        (await send('PUT', '/Practitioner/me2', clinician,
                practitioner('me2', nursePerson)))
            .$1,
        403,
      );
      expect(
        (await send('POST', '/Practitioner', clinician,
                practitioner('x', nursePerson)))
            .$1,
        403,
      );
      // Changing the one kept goes through.
      expect(
        (await send('PUT', '/Practitioner/$meId', clinician, {
          ...practitioner(meId, nursePerson),
          'active': true,
        }))
            .$1,
        200,
      );
    });

    test('a role names its Practitioner in any form of reference', () async {
      await send('PUT', '/Practitioner/$meId', clinician,
          practitioner(meId, nursePerson));
      for (final (id, ref) in [
        ('r1', 'http://localhost:8080/Practitioner/$meId'),
        ('r2', 'Practitioner/$meId/_history/1'),
      ]) {
        expect(
          (await send('PUT', '/PractitionerRole/$id', clinician, {
            'resourceType': 'PractitionerRole',
            'id': id,
            'practitioner': {'reference': ref},
          }))
              .$1,
          201,
          reason: ref,
        );
      }
    });

    test('a transaction makes one\'s own Practitioner and role together',
        () async {
      final (status, body) = await send('POST', '/', clinician, {
        'resourceType': 'Bundle',
        'type': 'transaction',
        'entry': [
          {
            'fullUrl': 'urn:uuid:11111111-1111-4111-8111-111111111111',
            'resource': {
              'resourceType': 'Practitioner',
              'identifier': [
                {'system': personIdSystem, 'value': nursePerson},
              ],
            },
            'request': {'method': 'POST', 'url': 'Practitioner'},
          },
          {
            'resource': {
              'resourceType': 'PractitionerRole',
              'practitioner': {
                'reference': 'urn:uuid:11111111-1111-4111-8111-111111111111',
              },
            },
            'request': {'method': 'POST', 'url': 'PractitionerRole'},
          },
        ],
      });
      expect(status, 200, reason: '$body');
    });

    test('registration loads a form and its code list, and no record',
        () async {
      final questionnaire = {
        'resourceType': 'Questionnaire',
        'id': 'reg',
        'status': 'active',
        'item': [
          {'linkId': 'sex', 'type': 'choice', 'answerValueSet': 'urn:x:vs'},
        ],
      };
      final valueSet = {
        'resourceType': 'ValueSet',
        'id': 'vs',
        'url': 'urn:x:vs',
        'status': 'active',
        'compose': {
          'include': [
            {
              'system': 'http://hl7.org/fhir/administrative-gender',
              'concept': [
                {'code': 'female'},
                {'code': 'male'},
              ],
            },
          ],
        },
      };
      expect((await send('PUT', '/Questionnaire/reg', admin, questionnaire)).$1,
          201);
      expect((await send('PUT', '/ValueSet/vs', admin, valueSet)).$1, 201);
      final (formStatus, form) = await send('GET', '/Questionnaire/reg', clerk);
      expect(formStatus, 200, reason: '$form');
      final (expandStatus, expanded) =
          await send('GET', r'/ValueSet/vs/$expand', clerk);
      expect(expandStatus, 200, reason: '$expanded');
      expect(
        (await send('PUT', '/Questionnaire/reg', clerk, questionnaire)).$1,
        403,
      );
      expect((await send('GET', '/Observation', clerk)).$1, 403);
    });

    test('registration registers a patient and writes no Observation',
        () async {
      expect((await send('PUT', '/Patient/p9', clerk, patient('p9'))).$1, 201);
      expect(
        (await send('PUT', '/Observation/o9', clerk, {
          'resourceType': 'Observation',
          'id': 'o9',
          'status': 'final',
          'code': {'text': 'weight'},
        }))
            .$1,
        403,
      );
    });
  });
}
