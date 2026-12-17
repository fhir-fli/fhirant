import 'dart:convert';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhir_r4_cql/fhir_r4_cql.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/utils/canonical.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:fhirant_server/src/utils/parameters_body.dart';
import 'package:fhirant_server/src/utils/program_sandbox.dart';
import 'package:fhirant_server/src/utils/stored_resource.dart';
import 'package:shelf/shelf.dart';

/// Library/$evaluate — evaluate a stored CQL Library resource.
///
/// Route: `POST /Library/<id>/$evaluate`
///
/// Standard parameters (in request body as FHIR Parameters):
/// - `subject` (string): Patient reference (e.g. "Patient/123")
/// - `parameters` (Parameters resource): Input parameters for the library
/// - `data` (Bundle resource): Additional data for evaluation context
///
/// The Library resource must have CQL or ELM content in its `content[]`
/// attachments with contentType `text/cql` or `application/elm+json`.
Future<Response> libraryEvaluateHandler(
  Request request,
  String libraryId,
  FhirAntDb dbInterface, {
  Duration deadline = kProgramDeadline,
}) async {
  try {
    FhirantLogging().logInfo('Library/${'evaluate'}: loading Library/{id}');

    // Load the Library resource from the database
    final lookup =
        await lookupStored(request, dbInterface, 'Library', libraryId);
    if (lookup is! StoredFound) return lookupRefusal(lookup);
    final library = lookup.resource as fhir.Library;

    // Extract CQL or ELM from the Library's content attachments
    final cqlLibrary = await _extractCqlFromLibrary(library, deadline);
    if (cqlLibrary == null) {
      return outcome(
        422,
        fhir.IssueType.invalid,
        'Library/$libraryId has no evaluable content. '
        'Expected content with contentType text/cql or application/elm+json',
      );
    }

    // Parse request body for evaluation parameters
    final evalParams = await _parseEvaluateParams(request);
    if (evalParams == null) {
      return outcome(400, fhir.IssueType.invalid, 'Request body is not JSON');
    }
    final refused = _evaluationRefusal(request, evalParams);
    if (refused != null) return refused;

    // Build execution context
    final context = await _buildContext(
      evalParams,
      dbInterface,
    );

    final answer = await _executeSandboxed(cqlLibrary, context, deadline);
    if (answer.refusal != null) return answer.refusal!;

    FhirantLogging()
        .logInfo('Library/{id}/${'evaluate'} completed successfully');

    return Response.ok(
      answer.body,
      headers: {'Content-Type': 'application/fhir+json'},
    );
  } on ProgramTimeout catch (e) {
    // The translation did not finish within the deadline (finding 14).
    return outcome(422, fhir.IssueType.tooCostly, '$e');
  } catch (e, stackTrace) {
    FhirantLogging().logError('Library/${'evaluate'} failed', e, stackTrace);
    return outcome(
      500,
      fhir.IssueType.exception,
      'CQL evaluation error',
    );
  }
}

/// Library/$evaluate without an ID — evaluate by canonical URL or inline.
///
/// Route: `POST /Library/$evaluate`
///
/// Parameters (FHIR Parameters body):
/// - `url` (uri): Canonical URL of a Library resource to look up
/// - `library` (Library resource): Inline Library resource
/// - `subject` (string): Patient reference
/// - `parameters` (Parameters resource): Input parameters
/// - `data` (Bundle resource): Additional data
Future<Response> libraryEvaluateByUrlHandler(
  Request request,
  FhirAntDb dbInterface, {
  Duration deadline = kProgramDeadline,
}) async {
  try {
    FhirantLogging().logInfo('Library/${'evaluate'} (by URL/inline)');

    final body = await request.readAsString();
    if (body.isEmpty) {
      return outcome(400, fhir.IssueType.invalid, 'Request body is required');
    }

    Map<String, dynamic> bodyJson;
    try {
      bodyJson = jsonDecode(body) as Map<String, dynamic>;
    } catch (e) {
      return outcome(
        400,
        fhir.IssueType.invalid,
        'Invalid JSON in request body',
      );
    }

    final evalParams = _parseParametersResource(bodyJson);
    final refused = _evaluationRefusal(request, evalParams);
    if (refused != null) return refused;

    // Resolve the Library — by URL, inline resource, or inline CQL/ELM
    // The library as ELM JSON: parsed into the engine's classes once, in
    // the worker. `CqlLibrary.fromJson(x).toJson()` is not stable in cql
    // 0.7.0 (a Literal's value comes back as a nested Literal, measured
    // 2026-10-06), so the JSON is what crosses isolates and nothing here
    // round-trips it.
    Map<String, dynamic>? cqlLibrary;

    if (evalParams.libraryResource != null) {
      // Inline Library resource: the client's, so one the model cannot read
      // is its 400 (it was a 500, review of PR #173). R4B http.html (read
      // 2026-12-12): "400 Bad Request - resource could not be parsed or
      // failed basic FHIR validation rules".
      final fhir.Library library;
      try {
        library = fhir.Library.fromJson(evalParams.libraryResource!);
      } catch (e) {
        return outcome(
          400,
          fhir.IssueType.invalid,
          'The library resource could not be read: $e',
        );
      }
      cqlLibrary = await _extractCqlFromLibrary(library, deadline);
    } else if (evalParams.url != null) {
      // Look up by canonical URL
      final found = await findOneByCanonical<fhir.Library>(
        dbInterface,
        fhir.R4ResourceType.Library,
        evalParams.url!,
      );
      if (found == null) {
        return outcome(
          404,
          fhir.IssueType.notFound,
          'No Library found with url: ${evalParams.url}',
        );
      }
      cqlLibrary = await _extractCqlFromLibrary(found, deadline);
    } else if (evalParams.cqlSource != null) {
      // Convenience: inline CQL source. CQL that does not translate is
      // the client's error (400), not a 500 (REVIEW-2026-09-08 row 32).
      try {
        cqlLibrary = await _parseCql(evalParams.cqlSource!, deadline);
      } on ProgramTimeout {
        rethrow;
      } catch (e) {
        return outcome(
          400,
          fhir.IssueType.invalid,
          'The CQL does not translate: $e',
        );
      }
    } else if (evalParams.elmJson != null) {
      // Convenience: inline ELM JSON. ELM that is not JSON, or whose
      // library is not an object, is the client's 400, as in $cql (it was a
      // 500, review of PR #173).
      try {
        cqlLibrary = _readElm(evalParams.elmJson!);
      } catch (e) {
        return outcome(400, fhir.IssueType.invalid, 'Failed to parse ELM: $e');
      }
    }

    if (cqlLibrary == null) {
      return outcome(
        400,
        fhir.IssueType.invalid,
        'No evaluable library provided. Supply a Library id, url, '
        'inline library resource, cql, or elm parameter',
      );
    }

    final context = await _buildContext(evalParams, dbInterface);
    final answer = await _executeSandboxed(cqlLibrary, context, deadline);
    if (answer.refusal != null) return answer.refusal!;

    FhirantLogging().logInfo('Library/${'evaluate'} (by URL/inline) completed');

    return Response.ok(
      answer.body,
      headers: {'Content-Type': 'application/fhir+json'},
    );
  } on ProgramTimeout catch (e) {
    // The translation did not finish within the deadline (finding 14).
    return outcome(422, fhir.IssueType.tooCostly, '$e');
  } catch (e, stackTrace) {
    FhirantLogging().logError('Library/${'evaluate'} failed', e, stackTrace);
    return outcome(
      500,
      fhir.IssueType.exception,
      'CQL evaluation error',
    );
  }
}

/// Convenience endpoint: `POST /$cql`
///
/// Ad-hoc CQL evaluation without needing a stored Library resource.
/// Accepts plain JSON or FHIR Parameters with:
/// - `cql` (string): CQL source text
/// - `elm` (string): ELM JSON
/// - `subject` or `patientId` (string): Patient reference
/// - `data` (Bundle): Resource context
/// - `parameters` (Parameters): Input parameters
Future<Response> cqlHandler(
  Request request,
  FhirAntDb dbInterface, {
  Duration deadline = kProgramDeadline,
}) async {
  try {
    FhirantLogging().logInfo(r'Received $cql request');

    final body = await request.readAsString();
    if (body.isEmpty) {
      return outcome(400, fhir.IssueType.invalid, 'Request body is required');
    }

    Map<String, dynamic> bodyJson;
    try {
      bodyJson = jsonDecode(body) as Map<String, dynamic>;
    } catch (e) {
      return outcome(
        400,
        fhir.IssueType.invalid,
        'Invalid JSON in request body',
      );
    }

    final evalParams = bodyJson['resourceType'] == 'Parameters'
        ? _parseParametersResource(bodyJson)
        : _parsePlainJson(bodyJson);

    if (evalParams.cqlSource == null && evalParams.elmJson == null) {
      return outcome(
        400,
        fhir.IssueType.invalid,
        'Either "cql" (CQL source text) or "elm" (ELM JSON) parameter '
        'is required',
      );
    }
    final refused = _evaluationRefusal(request, evalParams);
    if (refused != null) return refused;

    Map<String, dynamic> cqlLibrary;
    try {
      if (evalParams.elmJson != null) {
        cqlLibrary = _readElm(evalParams.elmJson!);
      } else {
        cqlLibrary = await _parseCql(evalParams.cqlSource!, deadline);
      }
    } on ProgramTimeout {
      rethrow;
    } catch (e) {
      return outcome(
        400,
        fhir.IssueType.invalid,
        'Failed to parse CQL/ELM: $e',
      );
    }

    final context = await _buildContext(evalParams, dbInterface);
    final answer = await _executeSandboxed(cqlLibrary, context, deadline);
    if (answer.refusal != null) return answer.refusal!;

    FhirantLogging().logInfo('CQL expression evaluated successfully');

    return Response.ok(
      answer.body,
      headers: {'Content-Type': 'application/fhir+json'},
    );
  } on ProgramTimeout catch (e) {
    // The translation did not finish within the deadline (finding 14).
    return outcome(422, fhir.IssueType.tooCostly, '$e');
  } catch (e, stackTrace) {
    FhirantLogging().logError('CQL evaluation failed', e, stackTrace);
    return outcome(
      500,
      fhir.IssueType.exception,
      'CQL evaluation error',
    );
  }
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

/// Refuses an evaluation the caller may not run, or returns null.
///
/// `_buildContext` reads the subject Patient and, absent a `data` Bundle,
/// searches a dozen types for that patient, so an evaluation is a read of
/// any patient's record that names it. The route passes the middleware on
/// `r` for Library alone, which a `patient/*.rs` token holds, and the
/// handler applied no compartment: a patient-scoped token evaluated
/// arbitrary CQL over any patient (REVIEW-2026-09-08 row 6). The rule: a
/// caller whose read of Patient is confined to a compartment may evaluate
/// over that patient and no other; any other caller needs a user- or
/// system-context read on every type, as `$cql` and `$fhirpath` already
/// require at the root.
Response? _evaluationRefusal(Request request, _EvalParams params) {
  if (params.problem case final problem?) {
    return outcome(
      400,
      fhir.IssueType.invalid,
      'Wrong parameter type: $problem',
    );
  }
  final principal = Principal.of(request);
  if (principal == null) return null;
  final compartment = principal.compartmentFor('Patient', 'r');
  if (compartment != null) {
    final subject = params.subject;
    final own = subject != null &&
        (subject == 'Patient/${compartment.id}' || subject == compartment.id);
    if (!own) {
      return outcome(
        403,
        fhir.IssueType.forbidden,
        'A patient-scoped token may evaluate over its own patient only '
        '(subject=Patient/${compartment.id})',
      );
    }
    return null;
  }
  if (!principal.mayReadUnscoped) {
    return outcome(
      403,
      fhir.IssueType.forbidden,
      "Evaluation reads the subject's whole record, so it requires a "
      'user- or system-context scope covering all resource types.',
    );
  }
  return null;
}

/// Parsed evaluation parameters shared across all three endpoints.
class _EvalParams {
  _EvalParams({
    this.subject,
    this.dataBundle,
    this.inputParameters,
    this.cqlSource,
    this.elmJson,
    this.url,
    this.libraryResource,
    this.problem,
  });

  /// The fields of the wrong JSON type (ClientFields.problem), or null.
  final String? problem;
  final String? subject;
  final Map<String, dynamic>? dataBundle;
  final fhir.Parameters? inputParameters;
  final String? cqlSource;
  final String? elmJson;
  final String? url;
  final Map<String, dynamic>? libraryResource;
}

/// Parse evaluation parameters from a FHIR Parameters resource body.
/// A Parameters body, read as the plain JSON form: the same names, with
/// `value[x]` and `resource` entries flattened by [parametersToMap].
_EvalParams _parseParametersResource(Map<String, dynamic> bodyJson) {
  if (parametersProblem(bodyJson) case final problem?) {
    return _EvalParams(problem: problem);
  }
  return _parsePlainJson(parametersToMap(bodyJson));
}

/// Parse evaluation parameters from a plain JSON object (convenience).
_EvalParams _parsePlainJson(Map<String, dynamic> json) {
  final f = ClientFields(json);
  var subject = f.string('subject');
  final patientId = f.string('patientId');
  if (subject == null && patientId != null) {
    subject =
        patientId.startsWith('Patient/') ? patientId : 'Patient/$patientId';
  }

  final inputParameters = f.object('parameters');
  // Read as a FHIR Parameters resource: the JSON types first, then the
  // model, whose refusal of a value it cannot read (valueDate "not-a-date")
  // is the client's 400, as an inline Library's is.
  String? inputProblem;
  fhir.Parameters? input;
  if (inputParameters?['resourceType'] == 'Parameters') {
    inputProblem = parametersProblem(inputParameters!);
    if (inputProblem == null) {
      try {
        input = fhir.Parameters.fromJson(inputParameters);
      } catch (e) {
        inputProblem = 'could not be read as a Parameters resource: $e';
      }
    }
  }

  return _EvalParams(
    subject: subject,
    dataBundle: f.object('data'),
    inputParameters: input,
    cqlSource: f.string('cql'),
    elmJson: f.string('elm'),
    url: f.string('url'),
    libraryResource: f.object('library'),
    problem: switch ((f.problem, inputProblem)) {
      (null, null) => null,
      (final a?, null) => a,
      (null, final b?) => 'parameters: $b',
      (final a?, final b?) => '$a; parameters: $b',
    },
  );
}

/// Parse evaluation parameters from the request body (for Library/$evaluate).
/// The evaluation parameters in the body, or null when the body is not a
/// JSON object (the caller's 400). This used to read a garbled body as no
/// parameters.
Future<_EvalParams?> _parseEvaluateParams(Request request) async {
  final body = await request.readAsString();
  if (body.isEmpty) return _EvalParams();
  final Object? json;
  try {
    json = jsonDecode(body);
  } on FormatException {
    return null;
  }
  if (json is! Map<String, dynamic>) return null;
  return json['resourceType'] == 'Parameters'
      ? _parseParametersResource(json)
      : _parsePlainJson(json);
}

/// The ELM JSON of a FHIR Library resource's content attachments, or null.
Future<Map<String, dynamic>?> _extractCqlFromLibrary(
  fhir.Library library,
  Duration deadline,
) async {
  final contents = library.content;
  if (contents == null || contents.isEmpty) return null;

  // Prefer ELM JSON over CQL source (already compiled)
  for (final attachment in contents) {
    final contentType = attachment.contentType?.primitiveValue;
    final data = attachment.data?.primitiveValue;
    if (data == null) continue;

    final decoded = _base64Decode(data);
    if (decoded == null) continue;

    if (contentType == 'application/elm+json') {
      try {
        return _readElm(decoded);
      } catch (e, stackTrace) {
        // The next attachment may serve; the reason this one did not is
        // logged rather than dropped.
        FhirantLogging().logWarning(
          'Library/${library.id}: an application/elm+json attachment could '
          'not be read, trying the next',
          e,
          stackTrace,
        );
        continue;
      }
    }
  }

  // Fall back to CQL source
  for (final attachment in contents) {
    final contentType = attachment.contentType?.primitiveValue;
    final data = attachment.data?.primitiveValue;
    if (data == null) continue;

    final decoded = _base64Decode(data);
    if (decoded == null) continue;

    if (contentType == 'text/cql') {
      try {
        return await _parseCql(decoded, deadline);
      } on ProgramTimeout {
        // Past the deadline is the caller's 422, not "try the next".
        rethrow;
      } catch (e, stackTrace) {
        FhirantLogging().logWarning(
          'Library/${library.id}: a text/cql attachment does not translate, '
          'trying the next',
          e,
          stackTrace,
        );
        continue;
      }
    }
  }

  return null;
}

/// Safely decode base64 content.
String? _base64Decode(String encoded) {
  try {
    return utf8.decode(base64Decode(encoded));
  } catch (_) {
    return null;
  }
}

/// Executes [library] over [context] in a worker isolate under [deadline]
/// (REVIEW-2026-09-17 A9), and returns the Parameters body, or the
/// refusal: 422 `too-costly` at the deadline, 400 for a program that threw.
/// The library crosses as its ELM JSON and comes back as the response text;
/// nothing else of this isolate is visible to the program.
Future<({String? body, Response? refusal})> _executeSandboxed(
  Map<String, dynamic> elm,
  Map<String, dynamic> context,
  Duration deadline,
) async {
  try {
    final body = await runProgram(
      () async {
        // cql 0.7.0 reads the model from the execution context and refuses
        // to run without one ("No ModelResolver in execution context");
        // the R4B resolver is this server's.
        final result = await CqlLibrary.fromJson(elm)
            .execute(context, const R4ModelResolver());
        return jsonEncode(_buildParametersResponse(result));
      },
      deadline: deadline,
    );
    return (body: body, refusal: null);
  } on ProgramTimeout catch (e) {
    return (body: null, refusal: outcome(422, fhir.IssueType.tooCostly, '$e'));
  } on ProgramFailed catch (e) {
    return (
      body: null,
      refusal:
          outcome(400, fhir.IssueType.invalid, 'The CQL failed: ${e.error}'),
    );
  }
}

/// Build a CQL execution context from evaluation parameters.
Future<Map<String, dynamic>> _buildContext(
  _EvalParams params,
  FhirAntDb dbInterface,
) async {
  final context = <String, dynamic>{};

  // Load data from inline bundle
  if (params.dataBundle != null) {
    context.addAll(BundleDataProvider.fromBundle(params.dataBundle!));
  }

  // Load patient context from subject reference
  if (params.subject != null) {
    final patientId = params.subject!.startsWith('Patient/')
        ? params.subject!.substring(8)
        : params.subject!;

    final patient = await dbInterface.getResource(
      fhir.R4ResourceType.Patient,
      patientId,
    );
    if (patient != null) {
      context['Patient'] = patient.toJson();

      // Auto-load common resource types if no data bundle was provided
      if (params.dataBundle == null) {
        await _loadPatientData(context, patientId, dbInterface);
      }
    }
  }

  // Add input parameters.
  if (params.inputParameters?.parameter case final input?) {
    context.addAll(_cqlParameters(input));
  }

  return context;
}

/// ELM JSON [text] as the library object the engine reads.
///
/// The reference translator wraps the library: its output is
/// `{"library": {...}}` (cql's test/test/exercises/*.json, translatorVersion
/// 3.18.0, read 2026-12-13; test/fixtures/simple_elm.json is Simple.json).
/// `CqlLibrary.fromJson` reads the library object itself and treats every
/// key as optional, so the wrapped form it read as an empty library, and
/// `$cql` and `$evaluate` answered 200 with no results (review of PR #173,
/// `{"library": 5}`). The wrapper is unwrapped here; a bare library object,
/// the form `_parseCql` produces, is taken as it is. Anything else is a
/// [FormatException] for the caller's 400.
Map<String, dynamic> _readElm(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! Map<String, dynamic>) {
    throw const FormatException('ELM JSON is an object.');
  }
  final library = decoded.containsKey('library') ? decoded['library'] : decoded;
  if (library is! Map<String, dynamic>) {
    throw const FormatException('The ELM "library" is not an object.');
  }
  // ELM schema, library.xsd complexType Library (cql.hl7.org/elm/schema/
  // library.xsd, read 2026-12-13): identifier and schemaIdentifier have
  // the default minOccurs, 1. Without them `{}` ran as an empty library
  // and answered 200 with nothing.
  for (final required in const ['identifier', 'schemaIdentifier']) {
    if (library[required] is! Map) {
      throw FormatException('The ELM library has no $required object.');
    }
  }
  CqlLibrary.fromJson(library); // Refused here if it is not ELM.
  return library;
}

/// Parse CQL source text into a CqlLibrary (CQL -> ELM translation).
///
/// `libraryFromCql` records translation errors as annotations on the
/// library (as the reference translator does) rather than throwing, so a
/// library that did not translate would otherwise be executed and answer
/// `null` for every definition. An error-severity annotation is refused
/// here as a [FormatException], which the callers answer with 400
/// (REVIEW-2026-09-08 row 32).
///
/// Translated in a worker isolate under [deadline], as the execution is
/// (REVIEW-2026-10-06 finding 14, probe P13: 15 KB of CQL held the server
/// isolate 915 ms, 269 KB 5.3 s, linear, against a 16 MiB body cap). The
/// source crosses as text and the ELM comes back as JSON; a translation
/// that does not finish is a [ProgramTimeout] for the caller's 422, a
/// translation error a [FormatException] for its 400.
Future<Map<String, dynamic>> _parseCql(
  String cqlSource,
  Duration deadline,
) async {
  try {
    return await runProgram(
      () => _translateCql(cqlSource),
      deadline: deadline,
    );
  } on ProgramFailed catch (e) {
    throw FormatException(e.error);
  }
}

/// [cqlSource] translated to ELM JSON, on the calling isolate.
Map<String, dynamic> _translateCql(String cqlSource) {
  final library = libraryFromCql(cqlSource);
  // Read through `toJson()`: the published `cql` 0.6.3 does not export the
  // annotation types (the export is on cql's main for the next release;
  // the keys are ErrorAnnotation.toJson's, read 2026-09-09).
  final errors = (library.annotation ?? const [])
      .map((a) => a.toJson())
      .where(
        (j) => (j['errorSeverity'] as String? ?? '').toLowerCase() == 'error',
      )
      .toList();
  if (errors.isNotEmpty) {
    final described = errors
        .map(
          (e) => 'line ${e['startLine'] ?? '?'}: '
              '${e['message'] ?? e['errorType']}',
        )
        .join('; ');
    throw FormatException('The CQL does not translate: $described');
  }
  return library.toJson();
}

/// Load common resource types for a patient from the database.
Future<void> _loadPatientData(
  Map<String, dynamic> context,
  String patientId,
  FhirAntDb dbInterface,
) async {
  const resourceTypes = [
    fhir.R4ResourceType.Condition,
    fhir.R4ResourceType.Observation,
    fhir.R4ResourceType.MedicationRequest,
    fhir.R4ResourceType.Procedure,
    fhir.R4ResourceType.Encounter,
    fhir.R4ResourceType.Immunization,
    fhir.R4ResourceType.AllergyIntolerance,
    fhir.R4ResourceType.DiagnosticReport,
    fhir.R4ResourceType.MedicationStatement,
    fhir.R4ResourceType.CarePlan,
  ];

  // A read that throws is thrown on and the request answers 500. It was
  // caught "to skip resource types that don't have a patient search param";
  // every type above has one (search-parameters.json, checked 2026-09-17),
  // so all the catch did was run the CQL on a partial record.
  for (final type in resourceTypes) {
    final results = await dbInterface.search(
      resourceType: type,
      searchParameters: {
        'patient': ['Patient/$patientId'],
      },
    );
    if (results.isNotEmpty) {
      context[type.name] = results.map((r) => r.toJson()).toList();
    }
  }
}

/// The values sent in an evaluation's `parameters`, by name, as the CQL
/// engine reads them. hl7.fhir.uv.cql#2.0.0, OperationDefinition cql-cql and
/// cql-library-evaluate, `parameters` (read 2026-12-17): "If a parameter
/// appears more than once in the input Parameters resource, it is
/// represented with a List in the input CQL. If a parameter has parts, it
/// is represented as a Tuple in the input CQL."
///
/// A value[x] goes as its CQL System type (integer → Integer, Coding →
/// Code, Period → `Interval<DateTime>`…), the conversion the R4 model
/// resolver declares; the engine's operators answer null on a bare Dart
/// value (`X + 1` with X the int 5 is null). A resource goes as its JSON,
/// as the patient and the data bundle do.
Map<String, dynamic> _cqlParameters(List<fhir.ParametersParameter> input) {
  const resolver = R4ModelResolver();
  final byName = <String, List<dynamic>>{};
  for (final param in input) {
    final name = param.name.valueString;
    if (name == null) continue;
    final dynamic value;
    if (param.valueX case final v?) {
      value = resolver.toCqlSystemType(v);
    } else if (param.resource case final resource?) {
      value = resource.toJson();
    } else if (param.part_ case final parts? when parts.isNotEmpty) {
      // A plain map: the engine's Property reads a tuple's elements from
      // one (cql 0.9.0 property.dart, "For plain Maps (CQL tuples)"), and a
      // tuple selector evaluates to one; a CqlTuple there reads as null.
      value = _cqlParameters(parts);
    } else {
      continue;
    }
    (byName[name] ??= []).add(value);
  }
  return {
    for (final MapEntry(:key, :value) in byName.entries)
      key: value.length == 1 ? value.single : value,
  };
}

/// Build a FHIR Parameters response from CQL execution results.
Map<String, dynamic> _buildParametersResponse(dynamic result) {
  final parameters = <Map<String, dynamic>>[];

  if (result is Map<String, dynamic>) {
    for (final entry in result.entries) {
      final param = _resultToParameter(entry.key, entry.value);
      if (param != null) parameters.add(param);
    }
  } else {
    final param = _resultToParameter('result', result);
    if (param != null) parameters.add(param);
  }

  return {
    'resourceType': 'Parameters',
    'parameter': parameters,
  };
}

/// Convert a CQL result value to a FHIR Parameters parameter entry.
Map<String, dynamic>? _resultToParameter(String name, dynamic value) {
  if (value == null) {
    return {'name': name, 'valueString': 'null'};
  }
  if (value is bool) {
    return {'name': name, 'valueBoolean': value};
  }
  if (value is int) {
    return {'name': name, 'valueInteger': value};
  }
  if (value is double) {
    return {'name': name, 'valueDecimal': value};
  }
  if (value is String) {
    return {'name': name, 'valueString': value};
  }

  // CQL engine primitive types (package:cql cql_primitives)
  if (value is CqlBoolean) {
    return {'name': name, 'valueBoolean': value.valueBoolean};
  }
  if (value is CqlInteger) {
    return {'name': name, 'valueInteger': value.valueInt};
  }
  if (value is CqlDecimal) {
    return {'name': name, 'valueDecimal': value.valueNum};
  }
  if (value is CqlString) {
    return {'name': name, 'valueString': value.valueString};
  }
  if (value is CqlDateTime) {
    return {'name': name, 'valueDateTime': value.valueString};
  }
  if (value is CqlDate) {
    return {'name': name, 'valueDate': value.valueString};
  }
  if (value is CqlTime) {
    return {'name': name, 'valueTime': value.valueString};
  }

  // FHIR primitive types
  if (value is fhir.FhirBoolean) {
    return {'name': name, 'valueBoolean': value.primitiveValue == 'true'};
  }
  if (value is fhir.FhirInteger) {
    return {
      'name': name,
      'valueInteger': int.tryParse(value.primitiveValue ?? ''),
    };
  }
  if (value is fhir.FhirDecimal) {
    return {
      'name': name,
      'valueDecimal': double.tryParse(value.primitiveValue ?? ''),
    };
  }
  if (value is fhir.FhirString) {
    return {'name': name, 'valueString': value.primitiveValue};
  }
  if (value is fhir.FhirDateTime) {
    return {'name': name, 'valueDateTime': value.primitiveValue};
  }
  if (value is fhir.FhirDate) {
    return {'name': name, 'valueDate': value.primitiveValue};
  }
  if (value is fhir.PrimitiveType) {
    return {'name': name, 'valueString': value.primitiveValue};
  }

  // Lists
  if (value is List) {
    final parts = <Map<String, dynamic>>[];
    for (var i = 0; i < value.length; i++) {
      final part = _resultToParameter('item', value[i]);
      if (part != null) parts.add(part);
    }
    return {'name': name, 'part': parts};
  }

  // FHIR Resources
  if (value is fhir.Resource) {
    return {'name': name, 'resource': value.toJson()};
  }

  // Maps (resource JSON or CQL tuples)
  if (value is Map<String, dynamic>) {
    if (value.containsKey('resourceType')) {
      return {'name': name, 'resource': value};
    }
    final parts = <Map<String, dynamic>>[];
    for (final entry in value.entries) {
      final part = _resultToParameter(entry.key, entry.value);
      if (part != null) parts.add(part);
    }
    return {'name': name, 'part': parts};
  }

  return {'name': name, 'valueString': value.toString()};
}
