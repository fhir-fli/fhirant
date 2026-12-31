import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/auth/person_grant.dart' show isPersonId;
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/role_scopes.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:shelf/shelf.dart';

/// A person reads their own staff records, whatever their role (Grey
/// 2026-12-26). Every role creates and changes them ([ownStaffTypes]: a
/// phone writes them when someone joins it), but registration reads no
/// staff record, and the main server settles what a phone sends by reading
/// that record's history as the person who sent it (sync/upper_side.dart):
/// a clerk's own Practitioner waited on the phone, refused, and a change
/// made to it on the main server never came down. Their own and no one
/// else's: the Practitioner carrying their person id, the one kept at
/// the id of their person id before it carries any, and a
/// PractitionerRole naming that Practitioner (request_authorization.dart
/// [readsAsOwnStaff]): the records they may write.
///
/// A read, version read or history of one record:
/// `[type]/[id]`, `[type]/[id]/_history`, `[type]/[id]/_history/[vid]`
/// (R4B http.html; ids as R4B datatypes.html `id`).
final _staffRecordRead = RegExp(
  r'^/?(Practitioner|PractitionerRole)/([A-Za-z0-9\-.]{1,64})'
  r'(/_history(/[A-Za-z0-9\-.]{1,64})?)?$',
);

/// [authorizeRequest], and then what needs the store: a person's read of
/// one of their own staff records goes through when the scope check alone
/// refused it.
Future<Response?> authorizeRequestOf(
  Principal principal,
  String method,
  String path,
  FhirAntDb db,
) async {
  final refused = authorizeRequest(principal, method, path);
  if (refused == null) return null;
  final verb = method.toUpperCase();
  if (verb != 'GET' && verb != 'HEAD') return refused;
  final match = _staffRecordRead.firstMatch(path);
  if (match == null) return refused;
  final type = match.group(1)!;
  final id = match.group(2)!;
  if (!_writesStaff(principal, type)) return refused;
  final own = await readsAsOwnStaff(principal, type, id, db);
  if (own ?? false) return null;
  // Never held: answered here, not let through to the handler, so a
  // record made for someone else between this check and its read is not
  // handed over (second review of 2026-12-26).
  // Someone else's: answered as one not held is, so a person who reads
  // only their own cannot tell which staff records exist. R4B
  // security.html (hl7.org/fhir/R4B/security.html, read 2026-12-26) lists
  // a 404 as one way to refuse: it "is indistinguishable from a query
  // against a resource that doesn't exist".
  return notFoundOutcome('$type/$id');
}

/// Whether [principal] may read the staff record [type]/[id] as their own
/// ([authorizeRequestOf]): a person who may create or change [type], and
/// every version of the record held here is theirs ([readsAsOwnStaff]).
/// (A read of one never held is answered 404 by [authorizeRequestOf], so
/// one they create on a phone can go up: the main server reads it first.)
Future<bool> mayReadOwnStaffRecord(
  Principal principal,
  String type,
  String id,
  FhirAntDb db,
) async {
  if (!_writesStaff(principal, type)) return false;
  return await readsAsOwnStaff(principal, type, id, db) ?? false;
}

/// Whether [principal] is a person who may create or change the staff
/// record type [type].
bool _writesStaff(Principal principal, String type) =>
    principal.personId != null &&
    ownStaffTypes.contains(type) &&
    (principal.may(type, 'c') || principal.may(type, 'u'));

/// The keys (`Type/id`) of [principal]'s own staff records in the staff
/// types they write and may not read as a whole: what a history of every
/// record adds for them (handlers/history_handler.dart), deletes included.
/// Empty for anyone who is not a person.
Future<Set<String>> ownStaffKeys(Principal principal, FhirAntDb db) async {
  final person = principal.personId;
  if (person == null) return const {};
  Future<Set<String>> own(
    String type,
    Iterable<String> texts, {
    Iterable<String> ids = const [],
  }) async {
    final resourceType = fhir.R4ResourceType.fromString(type)!;
    return {
      for (final id in {
        ...ids,
        for (final text in texts)
          ...await db.idsHoldingText(resourceType, text),
      })
        if (await readsAsOwnStaff(principal, type, id, db) ?? false) id,
    };
  }

  bool adds(String type) =>
      _writesStaff(principal, type) && !principal.may(type, 'r');
  // Their Practitioner carries their person id, or is kept at the id of
  // it; their PractitionerRole names that Practitioner.
  final practitioners = await own(
    'Practitioner',
    [person],
    ids: [if (isPersonId(person)) staffRecordIdOf(person)],
  );
  return {
    if (adds('Practitioner'))
      for (final id in practitioners) 'Practitioner/$id',
    if (adds('PractitionerRole'))
      for (final id in await own('PractitionerRole', [
        for (final p in practitioners) 'Practitioner/$p',
      ]))
        'PractitionerRole/$id',
  };
}
