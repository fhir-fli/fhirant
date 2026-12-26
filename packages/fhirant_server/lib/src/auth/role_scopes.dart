/// What each role may do on this server, as SMART v2 scopes
/// (smart-app-launch 2.2.0, scopes-and-launch-context), and the record
/// types behind them. One list, for this server and for the phones that
/// sync with it (Scarab), so the two cannot drift apart.
///
/// Grey 2026-12-26 ("yes"), from:
/// - HL7 V3 RBAC Healthcare Permission Catalog R2 (2010), Appendix A: its
///   example tasks are order entry, review documentation, perform
///   documentation, scheduling and administration; registration, billing,
///   coding and the master patient index are administration (Table 8).
///   The catalog is a vocabulary and does not forbid clinicians holding
///   registration.
/// - OpenMRS reference application (referencemetadata
///   RolePrivilegeMetadata): Doctor writes clinical notes, allergies and
///   admit/discharge/transfer; setup (forms, metadata) is the System
///   Administrator's.
/// - DHIS2 (Authorities): entering data is apart from managing setup.
/// - OpenEvidence, 2026-12-26: in field clinics doctors and nurses register
///   patients and correct demographics, logged; merging or unmerging
///   records and deleting a patient are a data manager's or supervisor's.
///   Checked against McCoy 2013 (PMID 23362505), Bittle 2007 (17283939),
///   Lenert 2011 (21709162).
/// - HIPAA 45 CFR 164.308(a)(4) and 164.514(d): access by role, the
///   minimum necessary.
library;

/// The record types a clinician may create, change and delete: the R4B
/// Patient compartment (CompartmentDefinition/patient, 4.3.0, 66 types)
/// less what is not clinical work, plus Task (an order's progress; R4B
/// gives Task no Patient compartment parameter). Left out of the
/// compartment's 66:
/// - AuditEvent: the server's log (request_authorization.dart);
/// - Patient: a clinician registers and corrects, never deletes or merges
///   ([clinicianScopes], storeRefusal);
/// - billing: Account, ChargeItem, Claim, ClaimResponse, Coverage,
///   CoverageEligibilityRequest, CoverageEligibilityResponse,
///   EnrollmentRequest, ExplanationOfBenefit, Invoice (RBAC Table 8,
///   PAD-012);
/// - Provenance: the record of who saved what;
/// - Person: links one person's records together (the master patient
///   index, RBAC PAD-021);
/// - Appointment, AppointmentResponse, Schedule: booking (RBAC scheduling
///   task; OpenMRS gives doctors request and view only);
/// - Group, MeasureReport, ResearchSubject, Basic: administration,
///   reporting, research, and a type for anything else.
const clinicianWriteTypes = [
  'AdverseEvent',
  'AllergyIntolerance',
  'BodyStructure',
  'CarePlan',
  'CareTeam',
  'ClinicalImpression',
  'Communication',
  'CommunicationRequest',
  'Composition',
  'Condition',
  'Consent',
  'DetectedIssue',
  'DeviceRequest',
  'DeviceUseStatement',
  'DiagnosticReport',
  'DocumentManifest',
  'DocumentReference',
  'Encounter',
  'EpisodeOfCare',
  'FamilyMemberHistory',
  'Flag',
  'Goal',
  'ImagingStudy',
  'Immunization',
  'ImmunizationEvaluation',
  'ImmunizationRecommendation',
  'List',
  'Media',
  'MedicationAdministration',
  'MedicationDispense',
  'MedicationRequest',
  'MedicationStatement',
  'MolecularSequence',
  'NutritionOrder',
  'Observation',
  'Procedure',
  'QuestionnaireResponse',
  'RelatedPerson',
  'RequestGroup',
  'RiskAssessment',
  'ServiceRequest',
  'Specimen',
  'SupplyDelivery',
  'SupplyRequest',
  'Task',
  'VisionPrescription',
];

/// The staff records a person may write for themselves alone: the
/// Practitioner carrying their person id, and the PractitionerRole that
/// names it. A phone writes both when someone joins it, and they reach
/// this server as that person (storeRefusal checks whose they are).
const ownStaffTypes = ['Practitioner', 'PractitionerRole'];

/// A clinician: reads and searches every record; creates, changes and
/// deletes [clinicianWriteTypes]; registers and corrects patients but does
/// not delete them; writes their own staff records.
final List<String> clinicianScopes = List.unmodifiable([
  'user/*.rs',
  for (final type in clinicianWriteTypes) 'user/$type.cud',
  'user/Patient.cu',
  for (final type in ownStaffTypes) 'user/$type.cu',
]);

/// Registration: registers and corrects patients and their relatives, and
/// keeps patient lists (OpenMRS Registration Clerk; Scarab
/// lib/core/security/access.dart); no clinical record. Writes their own
/// staff records, as every person a phone joins does.
///
/// Not yet for a person on a phone: a phone's sync sends and takes the
/// whole record ($sync-up and $sync-down ask for reads of every type,
/// SmartScopeEnforcer.isRootDataOperation), so a registration person's
/// saves wait on the phone, refused (review of 2026-12-26). A sync of
/// only what a person may read is work still to do.
final List<String> registrationScopes = List.unmodifiable([
  'user/Patient.crus',
  'user/RelatedPerson.crus',
  'user/List.cruds',
  for (final type in ownStaffTypes) 'user/$type.cu',
]);
