import 'dart:convert';
import 'dart:io';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:fhirant_server/src/auth/audit_feed.dart';
import 'package:fhirant_server/src/auth/request_authorization.dart';
import 'package:fhirant_server/src/auth/search_reach.dart';
import 'package:fhirant_server/src/services/file_scanner.dart';
import 'package:fhirant_server/src/services/subscription_service.dart';
import 'package:fhirant_server/src/utils/fhir_id.dart';
import 'package:fhirant_server/src/utils/file_refusal.dart';
import 'package:fhirant_server/src/utils/filter_evaluator.dart';
import 'package:fhirant_server/src/utils/filter_expression.dart';
import 'package:fhirant_server/src/utils/form_urlencoded.dart';
import 'package:fhirant_server/src/utils/http_headers.dart';
import 'package:fhirant_server/src/utils/operation_outcomes.dart';
import 'package:fhirant_server/src/utils/patient_scope.dart';
import 'package:fhirant_server/src/utils/response_shaper.dart';
import 'package:fhirant_server/src/utils/search_links.dart';
import 'package:fhirant_server/src/utils/search_page.dart';
import 'package:fhirant_server/src/utils/search_parser.dart';
import 'package:fhirant_server/src/utils/stored_resource.dart';
import 'package:fhirant_server/src/utils/unknown_codes.dart';
import 'package:meta/meta.dart';
import 'package:shelf/shelf.dart';

/// Handler to fetch all resources of a given type
Future<Response> getResourcesHandler(
  Request request,
  String resourceType,
  FhirAntDb dbInterface,
) async {
  // queryParametersAll, not queryParameters: R4 makes a repeated parameter an
  // AND join, and queryParameters keeps only the LAST value for a repeated
  // key, so every earlier one was silently discarded.
  final queryParams = request.url.queryParametersAll;
  return _searchResources(request, resourceType, dbInterface, queryParams);
}

/// Handler for POST-based search: POST /{resourceType}/_search
Future<Response> postSearchHandler(
  Request request,
  String resourceType,
  FhirAntDb dbInterface,
) async {
  try {
    final body = await request.readAsString();
    // Parse form-encoded body into query parameters
    // A form-encoded body repeats a key the same way a query string does, and
    // splitQueryString collapses those to the last one. Parsed by hand so a
    // repeated parameter in a POST body keeps its AND meaning too.
    final bodyParams = formToMapAll(body);
    // URL parameters take precedence over the body.
    final mergedParams = {...bodyParams, ...request.url.queryParametersAll};
    return await _searchResources(
      request,
      resourceType,
      dbInterface,
      mergedParams,
    );
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Failed to process POST _search for: $resourceType',
      e,
      stackTrace,
    );
    return exceptionOutcome('Failed to process search', 'Internal error');
  }
}

/// Handler for POST system-level search: POST /_search
Future<Response> postSystemSearchHandler(
  Request request,
  FhirAntDb dbInterface,
) async {
  final body = await request.readAsString();
  // Every repetition is kept: a repeated parameter is an AND join, so
  // collapsing to one value silently drops half the query.
  final bodyParams = formToMapAll(body);
  // Merge with URL query parameters (URL params take precedence)
  return systemSearchHandler(
    request,
    dbInterface,
    {...bodyParams, ...request.url.queryParametersAll},
  );
}

/// Handler for GET system-level search: GET [base]?parameter(s)
Future<Response> getSystemSearchHandler(
  Request request,
  FhirAntDb dbInterface,
) =>
    systemSearchHandler(request, dbInterface, request.url.queryParametersAll);

/// The all-types search context.
///
/// R4B search.html 3.1.1.2, read whole 2026-09-06: "All resource types: GET
/// [base]?parameter(s) (parameters common to all types). If the _type
/// parameter is included, all other search parameters SHALL be common to all
/// provided types. If _type is not included, all parameters SHALL be common
/// to all resource types."
///
/// So every search parameter is checked against every type it will run on
/// and refused with a 400 when one type lacks it (this used to run the search
/// anyway, and the store ignored the parameter on the types that lacked it,
/// which returned records the client had filtered out). Without `_type` the
/// types are the ones the store holds, and the parameters must be the ones
/// published on Resource and DomainResource (`_id`, `_lastUpdated`, `_tag`,
/// `_profile`, `_security`, `_source`, `_text`, `_content`, `_list`); it used
/// to be refused outright.
///
/// One result set is paged across the types in name order: each type's count
/// is taken in SQL and the requested page is cut from the concatenation, so
/// `_count` bounds the whole bundle (3.1.1.5.3: "Servers SHALL NOT return
/// more resources than requested") rather than each type. This used to
/// return up to `_count` resources PER type and report the page's size as
/// the total. `_sort` orders within each type.
Future<Response> systemSearchHandler(
  Request request,
  FhirAntDb dbInterface,
  Map<String, List<String>> mergedParams,
) async {
  try {
    // `_type` repeated is an AND, as every repeated parameter is: R4B
    // search.html 3.1.1.4.17, read whole 2026-12-27, verbatim: "If a
    // parameter repeats, such as /Patient?language=FR&language=NL , then
    // this matches a patient who speaks both languages. This is known as an
    // AND search parameter", and commas are the OR; 3.1.1.4.24, "Technically,
    // the _type parameter is a token parameter on the Resource Types Value
    // Set", so it is not an exception. A resource has one type, so the
    // types searched are those in every repetition: `_type=Patient&_type=
    // Observation` matches nothing. (This used to union the repetitions,
    // an unchecked assumption. HAPI unions repetitions where it reads
    // `_type` for `$everything` and includes, SearchBuilder
    // extractTypeSourceResourcesFromParams; Medplum keeps only the last.)
    // The parameters must still be common to every type named, and every
    // type named must be one the token may search.
    // Authorization per type (REVIEW-2026-09-08 rows 1 and 5). The
    // middleware sees no type in `GET /?…` or `POST /_search`, so each type
    // searched is checked here as `GET /[type]?…` would be: a type named
    // in `_type` the token may not search is refused; without `_type`, the
    // search runs over the types the token may search; a type the token's
    // scopes confine runs inside the patient compartment.
    final principal = Principal.of(request);
    // Each `_type` repetition's comma list. An empty one is dropped: R4B
    // search.html 3.1.1.3, verbatim: "Empty parameters are not an error -
    // they are just ignored by the server." So `_type=` alone is a search
    // with no `_type` (it used to fail with a 500), and `_type=Patient&
    // _type=` is `_type=Patient` (review 2026-12-27).
    final repetitions = [
      for (final value in mergedParams['_type'] ?? const <String>[])
        value
            .split(',')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet(),
    ]..removeWhere((r) => r.isEmpty);
    final typeParam = repetitions.isEmpty ? null : repetitions;
    final List<fhir.R4ResourceType> types;
    // Every type the request names, for the checks below.
    var named = const <fhir.R4ResourceType>[];
    if (typeParam == null) {
      types = (await dbInterface.getResourceTypes())
          .where((t) => principal == null || principal.may(t.toString(), 's'))
          .toList()
        ..sort((a, b) => a.toString().compareTo(b.toString()));
    } else {
      final names = repetitions.expand((r) => r).toSet().toList()..sort();
      final resolved = <fhir.R4ResourceType>[];
      for (final name in names) {
        final type = fhir.R4ResourceType.fromString(name);
        if (type == null) {
          return validationOutcome(
            'Invalid resource type in _type: $name',
          );
        }
        resolved.add(type);
      }
      named = resolved;
      types = [
        for (final type in resolved)
          if (repetitions.every((r) => r.contains(type.toString()))) type,
      ];
      if (principal != null) {
        final refusedTypes = principal.unauthorizedTypes(names, 's');
        if (refusedTypes.isNotEmpty) {
          return forbidden(
            'Insufficient scope for s on ${refusedTypes.join(', ')}',
          );
        }
      }
    }
    CompartmentScope? compartmentOf(fhir.R4ResourceType type) =>
        principal?.compartmentFor(type.toString(), 's');

    final searchParamsIn = Map<String, List<String>>.from(mergedParams)
      ..remove('_type');
    final parsed = SearchParameterParser.parseQueryParameters(searchParamsIn);
    var searchParameters = parsed.searchParams;
    final hasParams = parsed.has;
    final count = parsed.count ?? 20;
    final offset = parsed.offset ?? 0;
    var sort = parsed.sort;
    final total = parsed.total;
    final summary = parsed.summary;
    final namedQuery = parsed.query;
    final unknownParams = parsed.unknownParams;
    final invalidParams = parsed.invalidParams;
    if (invalidParams != null) {
      return _searchRefusal(invalidParams.join('; '), fhir.IssueType.invalid);
    }

    // R4 3.1.1.7, the same SHALL as on a type-level search.
    if (namedQuery != null) {
      return _searchRefusal(
        'This server defines no named queries; _query=$namedQuery is not '
        'recognised.',
        fhir.IssueType.notSupported,
      );
    }

    // "all other search parameters SHALL be common to all provided types":
    // each parameter's name must have a definition on every type, or on
    // Resource/DomainResource, which every type inherits.
    final commonScope = typeParam == null
        ? const <String>['Resource']
        : named.map((t) => t.toString()).toList();
    // The store's definitions, uploads included ([storeLookup]).
    final lookup = await storeLookup(dbInterface);
    // A parameter no named type defines is not a search parameter here at
    // all, so the SHALL above does not reach it. It is an unknown parameter
    // (R4B search.html 3.1.1.3, read whole 2026-10-01, verbatim: "servers
    // SHOULD ignore unknown or unsupported parameters" and "Prefer:
    // handling=strict: Client requests that the server return an error for
    // any unknown or unsupported parameter"): dropped and left out of the
    // self link, or refused under strict, as the type and compartment
    // searches do. This used to refuse it even under handling=lenient
    // (measured 2026-10-01).
    final handling = FhirHttpHeaders.parsePreferHandling(request.headers);
    // Unknown means no resource type defines the name. A real parameter
    // that is merely not common to the types named (`gender` with no
    // _type) is the SHALL's own case and is refused whatever the header.
    bool definedAnywhere(String name) =>
        fhir.R4ResourceType.values.any((t) => lookup('$t', name) != null);
    final unknownHere = <String>[];
    for (final key
        in (searchParameters ?? const <String, List<String>>{}).keys) {
      final name = SearchQueryKey.parse(key).name;
      final lacking =
          commonScope.where((t) => lookup(t, name) == null).toList();
      if (lacking.isNotEmpty && !definedAnywhere(name)) {
        unknownHere.add(key);
        continue;
      }
      if (lacking.isNotEmpty) {
        return _searchRefusal(
          typeParam == null
              ? 'A search across all resource types takes only the '
                  'parameters common to all types (_id, _lastUpdated, _tag, '
                  '_profile, _security, _source, _text, _content, _list); '
                  '"$name" is not one of them.'
              : 'Parameter "$name" is not defined for ${lacking.join(", ")}; '
                  'with _type, every parameter SHALL be common to all the '
                  'types named.',
          fhir.IssueType.invalid,
        );
      }
    }
    // For the has parameters the target type is named in the parameter
    // itself and validated by the store; for _sort, the rule is the same as
    // for a search parameter.
    final unknownSort = <String>[];
    for (final rule in sort ?? const <String>[]) {
      final name = rule.startsWith('-') ? rule.substring(1) : rule;
      if (name == '_id' || name == '_lastUpdated') continue;
      final lacking =
          commonScope.where((t) => lookup(t, name) == null).toList();
      if (lacking.isNotEmpty && !definedAnywhere(name)) {
        unknownSort.add(rule);
        continue;
      }
      if (lacking.isNotEmpty) {
        return _searchRefusal(
          '_sort=$rule is not defined for ${lacking.join(", ")}.',
          fhir.IssueType.invalid,
        );
      }
    }

    // Prefer: handling=strict, as for a type-level search.
    final unsupported = <String>[
      ...?unknownParams,
      ...unknownHere,
      for (final rule in unknownSort) '_sort=$rule',
    ];
    if (handling == 'strict' && unsupported.isNotEmpty) {
      return validationOutcome(
        'Unsupported search parameter(s): ${unsupported.join(', ')}',
      );
    }
    if (unknownHere.isNotEmpty) {
      searchParameters = {
        for (final e in searchParameters!.entries)
          if (!unknownHere.contains(e.key)) e.key: e.value,
      };
    }
    if (unknownSort.isNotEmpty) {
      sort = [
        for (final rule in sort!)
          if (!unknownSort.contains(rule)) rule,
      ];
    }

    // The criteria may read other types by chain or `_has` (R4B
    // security.html 6.1.0.5.1; REVIEW-2026-10-17 finding 6).
    final unreachable = {
      for (final type in types)
        ...unsearchableTypesReachedBy(
          principal,
          dbInterface,
          '$type',
          searchParamsIn,
        ),
    }.toList()
      ..sort();
    if (unreachable.isNotEmpty) {
      return forbidden(unsearchableTypesMessage(unreachable));
    }

    // The links: the parameters were checked common, so any one type decides
    // the same used set; `_type` is a control parameter and is kept.
    final links = SearchLinks.decide(commonScope.first, mergedParams, lookup);
    final requested = request.requestedUri;

    // Counts per type, in SQL, for the total and to place the page.
    final counts = <fhir.R4ResourceType, int>{};
    for (final type in types) {
      counts[type] = await dbInterface.searchCount(
        resourceType: type,
        searchParameters: searchParameters,
        hasParameters: hasParams,
        compartment: compartmentOf(type),
      );
    }
    final totalCount = counts.values.fold<int>(0, (a, b) => a + b);

    if (summary == 'count' || count == 0) {
      return Response.ok(
        countOnlyPage(requested: requested, links: links, total: totalCount)
            .toJsonString(),
        headers: {'Content-Type': 'application/json'},
      );
    }

    // The page [offset, offset + count) of the concatenation.
    final allMatches = <fhir.Resource>[];
    var skip = offset;
    var remaining = count > 0 ? count : totalCount;
    for (final type in types) {
      if (remaining <= 0) break;
      final available = counts[type]!;
      if (skip >= available) {
        skip -= available;
        continue;
      }
      final page = await dbInterface.search(
        resourceType: type,
        searchParameters: searchParameters,
        hasParameters: hasParams,
        count: remaining,
        offset: skip,
        sort: sort,
        compartment: compartmentOf(type),
      );
      skip = 0;
      remaining -= page.length;
      allMatches.addAll(page);
    }

    final bundle = searchsetPage(
      requested: requested,
      links: links,
      matches: allMatches,
      count: count,
      offset: offset,
      hasMore: count > 0 && offset + count < totalCount,
      total: total == 'none' ? null : totalCount,
    );

    FhirantLogging().logInfo(
      'System search returned ${allMatches.length} of $totalCount resources '
      'across ${types.length} types',
    );
    return Response.ok(
      bundle.toJsonString(),
      headers: {'Content-Type': 'application/json'},
    );
  } on ValueSetRefusal catch (e) {
    // `:in` / `:not-in` against a ValueSet this store cannot evaluate, or
    // does not hold (REVIEW-2026-09-06 finding 24, REVIEW-2026-09-17 T1):
    // refused, not answered from the parts it can.
    return _searchRefusal(e.message, valueSetIssue(e));
  } on UnsupportedSearchModifier catch (e) {
    return _searchRefusal(e.message, fhir.IssueType.notSupported);
  } on InvalidSearchValue catch (e) {
    return _searchRefusal(e.message, fhir.IssueType.invalid);
  } on AmbiguousReference catch (e) {
    return _searchRefusal(e.message, fhir.IssueType.invalid);
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Failed to process system-level search',
      e,
      stackTrace,
    );
    return exceptionOutcome(
      'Failed to process system search',
      'Internal error',
    );
  }
}

/// Shared search logic for both GET and POST _search
Future<Response> _searchResources(
  Request request,
  String resourceType,
  FhirAntDb dbInterface,
  Map<String, List<String>> queryParams,
) async {
  final type = fhir.R4ResourceType.fromString(resourceType);
  if (type == null) {
    FhirantLogging().logWarning(
      'Invalid resource type requested: $resourceType',
    );
    return validationOutcome('Invalid resource type');
  }
  // Patient-level scope enforcement: the whole search runs inside the
  // patient's compartment, as the compartment context of R4B search.html
  // 3.1.1.2, one SQL condition in the store. A type the compartment does
  // not include comes back empty from the store. This used to fetch every
  // id in the compartment for the type and pass the list back in as `_id`.
  final patientId = patientContextFor(request, resourceType, 's');
  try {
    final bundle = await typeSearch(
      dbInterface,
      type,
      queryParams,
      requestedUri: request.requestedUri,
      handling: FhirHttpHeaders.parsePreferHandling(request.headers),
      principal: Principal.of(request),
      compartment: patientId == null ? null : patientCompartment(patientId),
    );
    return Response.ok(
      bundle.toJsonString(),
      headers: {'Content-Type': 'application/json'},
    );
  } on SearchRefused catch (e) {
    return _searchRefusal(e.message, e.code, status: e.statusCode);
  } on ValueSetRefusal catch (e) {
    // `:in` / `:not-in` against a ValueSet this store cannot evaluate, or
    // does not hold (REVIEW-2026-09-06 finding 24, REVIEW-2026-09-17 T1):
    // refused, not answered from the parts it can.
    return _searchRefusal(e.message, valueSetIssue(e));
  } on UnsupportedSearchModifier catch (e) {
    // R4 3.1.1.4.4 is a SHALL: reject, with a 400 and an OperationOutcome
    // carrying a clear message. Ignoring it would silently change what the
    // query means.
    return _searchRefusal(e.message, fhir.IssueType.notSupported);
  } on InvalidSearchValue catch (e) {
    // R4B 3.1.1.3: "Where the content of the parameter is syntactically
    // incorrect, servers SHOULD return an error." A date that is not a date
    // used to come back as an empty bundle, which told the client there were
    // no such records when the question had not been understood; before
    // that, as a 500.
    return _searchRefusal(e.message, fhir.IssueType.invalid);
  } on AmbiguousReference catch (e) {
    // R4B 3.1.1.4.12: "Servers SHOULD reject a search where the logical id
    // refers to more than one matching resource across different types."
    return _searchRefusal(e.message, fhir.IssueType.invalid);
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Failed to fetch resources of type: $resourceType',
      e,
      stackTrace,
    );
    return exceptionOutcome('Failed to fetch resources', 'Internal error');
  }
}

/// The type-level search, `GET [base]/[type]?[parameters]`: the searchset
/// Bundle for [queryParams] on [type], with `_has`, `_include`,
/// `_revinclude`, `_summary`, `_elements`, `_filter`, `_total`, the page
/// and its links, or a [SearchRefused] for a query the server will not
/// answer (issue code and message as the REST path has always sent them).
///
/// ONE search. The REST handler wraps the Bundle in a Response and a
/// `SearchRefused` in a 400; a type-level GET entry of a batch or
/// transaction Bundle wraps them in an entry. The entry used to run a second,
/// reduced search that knew `searchParams`, `_count`, `_offset` and `_sort`
/// and nothing else, so `Patient?_has:...` inside a batch answered every
/// patient (fhirant REVIEW-2026-09-17 Q6).
///
/// [requestedUri] is what the links are built from (the REST request's
/// URI; for an entry, the entry's URL under the base). [handling] is the
/// `Prefer: handling=` value in force. Includes are authorised against
/// [principal], and the whole search runs inside [compartment] when the
/// caller's search of the type is confined.
Future<fhir.Bundle> typeSearch(
  FhirAntDb dbInterface,
  fhir.R4ResourceType type,
  Map<String, List<String>> queryParams, {
  required Uri requestedUri,
  required String handling,
  Principal? principal,
  CompartmentScope? compartment,
}) async {
  final resourceType = type.toString();
  FhirantLogging().logInfo('Fetching resources of type: $resourceType');

  // Parse query parameters into search params and pagination params
  final parsed = SearchParameterParser.parseQueryParameters(queryParams);
  final searchParams = parsed.searchParams;
  final hasParams = parsed.has;
  final count = parsed.count ?? 20;
  final offset = parsed.offset ?? 0;
  final sort = parsed.sort;
  final summary = parsed.summary;
  final elements = parsed.elements;
  final total = parsed.total;
  final unknownParams = parsed.unknownParams;
  final invalidParams = parsed.invalidParams;
  if (invalidParams != null) {
    throw SearchRefused(fhir.IssueType.invalid, invalidParams.join('; '));
  }
  final filter = parsed.filter;
  final contained = parsed.contained;
  final containedType = parsed.containedType;
  final namedQuery = parsed.query;

  // R4 3.1.1.7: "Servers processing search requests SHALL refuse to process
  // a search request if they do not recognize the _query parameter value."
  // This server defines no named queries, so every value is unrecognised.
  if (namedQuery != null) {
    throw SearchRefused(
      fhir.IssueType.notSupported,
      'This server defines no named queries; _query=$namedQuery is not '
      'recognised.',
    );
  }

  // R4 3.1.1.6: the self link carries "the parameters that were actually
  // used", so what was used is decided once, here, and every link is built
  // from it. A parameter the store has no definition for is ignored under
  // lenient handling (3.1.1.3) and refused under strict, whether or not it
  // starts with `_`: the old check only saw `_`-prefixed unknowns, so a
  // strict client sending `?gendr=male` was answered 200 with every
  // patient.
  final links =
      await SearchLinks.forStore(dbInterface, resourceType, queryParams);
  final refused = <String>[...?unknownParams, ...links.ignored];
  // The joins run are the ones the self link names: a value that can join
  // nothing is left out of both.
  final include = links.joins('_include');
  final revinclude = links.joins('_revinclude');
  final includeIterate = links.joins('_include:iterate');
  final revincludeIterate = links.joins('_revinclude:iterate');
  // R4B security.html 6.1.0.5.1: a chain, `_has` or `_filter` chain reads
  // the chained type, so the caller must be able to search it
  // (REVIEW-2026-10-17 finding 6; auth/search_reach.dart).
  final unreachable = unsearchableTypesReachedBy(
    principal,
    dbInterface,
    resourceType,
    queryParams,
  );
  if (unreachable.isNotEmpty) {
    throw SearchRefused(
      fhir.IssueType.forbidden,
      unsearchableTypesMessage(unreachable),
      statusCode: 403,
    );
  }
  if (handling == 'strict' && refused.isNotEmpty) {
    throw SearchRefused(
      fhir.IssueType.processing,
      // "Unsupported" rather than "unrecognized": the spec treats a
      // parameter the server does not know and one it knows but does not
      // implement the same way here, and _filter is the second kind.
      'Unsupported search parameter(s): ${refused.join(', ')}',
    );
  }

  // _contained: "Whether to return resources contained in other resources in
  // the search matches — true | false | both (false is default)".
  //
  // The default is what this server does, so `false` and an absent parameter
  // are answered normally. `true` and `both` are not supported: the store
  // indexes contained resources (under `#Type`, reached by chaining), but no
  // search answers from those rows. They are refused rather than ignored,
  // because ignoring would answer a search for contained resources with the
  // ordinary ones. R4B search.html 3.1.1.5.5 defines the parameter without
  // requiring it. Support was built and reverted on 2026-09-19 (nothing we
  // build uses it; REVIEW_DECISIONS.md).
  if (contained != null) {
    const allowed = {'true', 'false', 'both'};
    if (!allowed.contains(contained)) {
      throw SearchRefused(
        fhir.IssueType.processing,
        '_contained must be true, false or both; got "$contained"',
      );
    }
    if (contained != 'false') {
      throw SearchRefused(
        fhir.IssueType.processing,
        '_contained=$contained is not supported by this server. '
        '_contained=false, the default, is.',
      );
    }
  }
  if (containedType != null) {
    const allowed = {'container', 'contained'};
    if (!allowed.contains(containedType)) {
      throw SearchRefused(
        fhir.IssueType.processing,
        '_containedType must be container or contained; got '
        '"$containedType"',
      );
    }
    // With _contained=false nothing contained is returned, so this cannot
    // change the answer and is not an error on its own.
  }

  // _summary and _elements are mutually exclusive (per FHIR spec)
  if (summary != null &&
      summary != 'false' &&
      elements != null &&
      elements.isNotEmpty) {
    throw const SearchRefused(
      fhir.IssueType.processing,
      '_summary and _elements are mutually exclusive; specify only one',
    );
  }

  // Reject _include/_revinclude combined with _summary=text (per FHIR spec)
  final hasIncludes = include.isNotEmpty ||
      revinclude.isNotEmpty ||
      includeIterate.isNotEmpty ||
      revincludeIterate.isNotEmpty;
  if (hasIncludes && summary == 'text') {
    throw const SearchRefused(
      fhir.IssueType.processing,
      '_include/_revinclude cannot be combined with _summary=text',
    );
  }

  final hasHasParams = hasParams != null && hasParams.isNotEmpty;

  // _filter is evaluated into a set of ids, handed to the store as its own
  // set (`ids:`) and ANDed there with every other parameter, which is what
  // R4 3.1.1.4 says of parameters that appear together; the filter itself
  // runs through the same index rather than a second engine beside it. A
  // client's `_id` stays a parameter and ANDs in the store too. The ids
  // used to be joined into one comma-separated `_id` value: the string,
  // its re-parse and the existence check cost 14 of the 19.8 s of
  // `_filter=status eq final` over 813k Observations (REVIEW-2026-09-06
  // row 38). Evaluated before the count-only branch below, which used to
  // run first and count without the filter.
  Set<String>? filterIds;
  if (filter != null && filter.trim().isNotEmpty) {
    try {
      filterIds = await FilterEvaluator(dbInterface, type)
          .evaluate(parseFilter(filter));
    } on FilterParseException catch (e) {
      throw SearchRefused(fhir.IssueType.processing, 'Invalid _filter: $e');
    } on FilterNotSupported catch (e) {
      // R4 3.1.1.4.4 asks for "a clear error message" rather than a result
      // set that means something the client did not ask for.
      throw SearchRefused(fhir.IssueType.processing, e.message);
    }
    if (filterIds.isEmpty) {
      return searchsetPage(
        requested: requestedUri,
        links: links,
        matches: const [],
        count: count,
        offset: offset,
        hasMore: false,
        total: total != 'none' ? 0 : null,
      );
    }
  }

  // _summary=count returns the total and no entries. R4B 3.1.1.5.3: "if
  // _count has the value 0, this shall be treated the same as
  // _summary=count: the server returns a bundle that reports the total
  // number of resources that match in Bundle.total, but with no entries,
  // and no prev/next/last links". The DAO reads a count of 0 as "no page",
  // so without this branch `_count=0` returned every match.
  if (summary == 'count' || count == 0) {
    int totalCount;
    if ((searchParams != null && searchParams.isNotEmpty) ||
        hasHasParams ||
        compartment != null ||
        filterIds != null) {
      totalCount = await dbInterface.searchCount(
        resourceType: type,
        searchParameters: searchParams,
        hasParameters: hasParams,
        compartment: compartment,
        ids: filterIds,
      );
    } else {
      totalCount = await dbInterface.getResourceCount(type);
    }
    return countOnlyPage(
      requested: requestedUri,
      links: links,
      total: totalCount,
    );
  }

  final effectiveSearchParams = searchParams;

  // Use search if search parameters, _has params, or _sort are provided
  final List<fhir.Resource> resources;
  final hasSearchParams =
      effectiveSearchParams != null && effectiveSearchParams.isNotEmpty;
  final hasSort = sort != null && sort.isNotEmpty;
  // One row past the page is fetched and dropped. Its presence is what says
  // a `next` link is due, and it costs one extra row rather than a count:
  // with `_total=none` — the thing that makes a page fast on a large
  // database — the next link used to vanish, because it was derived from
  // `offset + count < total` and there was no total. R4 search.html asks
  // for no total to page; the link is what pages.
  final probeCount = count > 0 ? count + 1 : count;
  final List<fhir.Resource> fetched;
  if (hasSearchParams ||
      hasHasParams ||
      hasSort ||
      compartment != null ||
      filterIds != null) {
    // Use search functionality
    fetched = await dbInterface.search(
      resourceType: type,
      searchParameters: effectiveSearchParams,
      hasParameters: hasParams,
      count: probeCount,
      offset: offset,
      sort: sort,
      compartment: compartment,
      ids: filterIds,
    );
  } else {
    // Fall back to simple pagination if no search parameters
    fetched = await dbInterface.getResourcesWithPagination(
      resourceType: type,
      count: probeCount,
      offset: offset,
    );
  }
  final hasMore = count > 0 && fetched.length > count;
  resources = hasMore ? fetched.sublist(0, count) : fetched;

  final baseUrl = requestedUri.hasPort
      ? '${requestedUri.scheme}://${requestedUri.host}:${requestedUri.port}'
      : '${requestedUri.scheme}://${requestedUri.host}';

  // Get total count (respects _total parameter)
  // _total=none: skip count entirely, _total=estimate: use same as accurate
  int? totalCount;
  if (total != 'none') {
    if (hasSearchParams ||
        hasHasParams ||
        compartment != null ||
        filterIds != null) {
      totalCount = await dbInterface.searchCount(
        resourceType: type,
        searchParameters: effectiveSearchParams,
        hasParameters: hasParams,
        compartment: compartment,
        ids: filterIds,
      );
    } else {
      totalCount = await dbInterface.getResourceCount(type);
    }
  }

  if (resources.isEmpty) {
    FhirantLogging().logInfo(
      'Successfully fetched 0 resources of type: $resourceType',
    );
    return searchsetPage(
      requested: requestedUri,
      links: links,
      matches: const [],
      count: count,
      offset: offset,
      hasMore: false,
      total: totalCount == null ? null : 0,
    );
  }

  // Process _include and _revinclude parameters. The page carries at most
  // [maxIncluded] included resources; past that, the rest are left out and
  // an OperationOutcome entry says so (see [_includeBudgetOutcome]).
  final includedResources = <fhir.Resource>[];
  final includedResourceIds = <String>{};
  var includesTruncated = false;
  // An include is a read of another resource, and gets the same answer a
  // direct read would: a type the token may not read is left out, and a
  // type confined to the patient compartment yields only its members. An
  // include used to be neither scope- nor compartment-checked, so
  // `_include=Observation:has-member` handed a patient another patient's
  // Observation (REVIEW-2026-09-08 row 10).
  int remaining() => maxIncluded - includedResources.length;

  if (include.isNotEmpty) {
    includesTruncated |= await _processIncludes(
      include,
      resources,
      includedResources,
      includedResourceIds,
      dbInterface,
      principal: principal,
      limit: remaining(),
    );
  }

  // _include:iterate — iteratively resolve references from newly
  // included resources
  if (includeIterate.isNotEmpty) {
    var newlyIncluded = List<fhir.Resource>.from(includedResources);
    for (var i = 0; i < 5 && newlyIncluded.isNotEmpty; i++) {
      if (remaining() <= 0) {
        includesTruncated = true;
        break;
      }
      final nextBatch = <fhir.Resource>[];
      final nextBatchIds = <String>{};
      includesTruncated |= await _processIncludes(
        includeIterate,
        newlyIncluded,
        nextBatch,
        nextBatchIds,
        dbInterface,
        principal: principal,
        existingIds: includedResourceIds,
        limit: remaining(),
      );
      if (nextBatch.isEmpty) break;
      includedResources.addAll(nextBatch);
      includedResourceIds.addAll(nextBatchIds);
      newlyIncluded = nextBatch;
    }
  }

  if (revinclude.isNotEmpty) {
    includesTruncated |= await _processRevIncludes(
      revinclude,
      resources,
      includedResources,
      includedResourceIds,
      dbInterface,
      principal: principal,
      limit: remaining(),
    );
  }

  // _revinclude:iterate — iteratively find resources referencing newly
  // included
  if (revincludeIterate.isNotEmpty) {
    var newlyIncluded = List<fhir.Resource>.from(includedResources);
    for (var i = 0; i < 5 && newlyIncluded.isNotEmpty; i++) {
      if (remaining() <= 0) {
        includesTruncated = true;
        break;
      }
      final nextBatch = <fhir.Resource>[];
      final nextBatchIds = <String>{};
      includesTruncated |= await _processRevIncludes(
        revincludeIterate,
        newlyIncluded,
        nextBatch,
        nextBatchIds,
        dbInterface,
        principal: principal,
        existingIds: includedResourceIds,
        limit: remaining(),
      );
      if (nextBatch.isEmpty) break;
      includedResources.addAll(nextBatch);
      includedResourceIds.addAll(nextBatchIds);
      newlyIncluded = nextBatch;
    }
  }

  // Apply response shaping (_summary / _elements) to each resource
  fhir.Resource shapeResource(fhir.Resource resource) {
    if (summary != null && summary != 'false') {
      final json = jsonDecode(resource.toJsonString()) as Map<String, dynamic>;
      final shaped = FhirResponseShaper.shapeSummary(json, summary);
      return fhir.Resource.fromJson(shaped);
    } else if (elements != null && elements.isNotEmpty) {
      final json = jsonDecode(resource.toJsonString()) as Map<String, dynamic>;
      final shaped = FhirResponseShaper.shapeElements(json, elements);
      return fhir.Resource.fromJson(shaped);
    }
    return resource;
  }

  final matchResources = resources.map(shapeResource).toList();

  // Build include entries (from _include/_revinclude results)
  final includeEntries = includedResources.map((resource) {
    final shaped = shapeResource(resource);
    final resourceId = shaped.id?.toString() ?? '';
    final resType = shaped.resourceTypeString;
    final fullUrl = resourceId.isNotEmpty
        ? fhir.FhirUri('$baseUrl/$resType/$resourceId')
        : null;
    return fhir.BundleEntry(
      resource: shaped,
      fullUrl: fullUrl,
      search: const fhir.BundleSearch(mode: fhir.SearchEntryMode.include),
    );
  }).toList();

  FhirantLogging().logInfo(
    'Successfully fetched ${resources.length} '
    'resources of type: $resourceType',
  );
  return searchsetPage(
    requested: requestedUri,
    links: links,
    matches: matchResources,
    count: count,
    offset: offset,
    hasMore: hasMore,
    total: totalCount,
    extra: [
      ...includeEntries,
      if (includesTruncated) _includeBudgetOutcome(),
    ],
  );
}

/// A type-level search the server will not answer: the OperationOutcome
/// issue [code] and [message] the REST path sends with its 400, so a
/// Bundle entry can send the same.
class SearchRefused implements Exception {
  /// Creates the refusal.
  const SearchRefused(this.code, this.message, {this.statusCode = 400});

  /// The HTTP status: 400, or 403 when the criteria reach a type the caller
  /// may not search ([unsearchableTypesReachedBy]).
  final int statusCode;

  /// The OperationOutcome issue code.
  final fhir.IssueType code;

  /// What was refused and why.
  final String message;

  @override
  String toString() => 'SearchRefused($code): $message';
}

/// The most included resources one page carries, across `_include`,
/// `_revinclude` and their `:iterate` rounds. A thousand is a choice, not a
/// specification number. R4B search.html 3.1.1.5.4, read 2026-09-08: "both
/// clients and servers need to take care not to request or return too many
/// resources when doing this" and "Servers are expected to limit the number
/// of iterations done to an appropriate level and are not obliged to honor
/// requests to include additional resources in the search results." A
/// `_revinclude=Observation:patient` on a page of five MIMIC patients used to
/// read and return every one of their 21,000 Observations
/// (REVIEW-2026-09-06 finding 39).
@visibleForTesting
int maxIncluded = 1000;

/// The entry that tells the client the page's includes were cut at
/// [maxIncluded]. `search.mode=outcome` is, per the search-entry-mode code
/// system read from the R4B core package 2026-09-08, "An OperationOutcome
/// that provides additional information about the processing of a search";
/// `too-costly` is "The operation was stopped to protect server resources".
fhir.BundleEntry _includeBudgetOutcome() => fhir.BundleEntry(
      resource: fhir.OperationOutcome(
        issue: [
          fhir.OperationOutcomeIssue(
            severity: fhir.IssueSeverity.warning,
            code: fhir.IssueType.tooCostly,
            diagnostics: 'This page carries the first $maxIncluded included '
                    'resources; the rest were left out. Narrow the page with '
                    '_count or the include with a target type.'
                .toFhirString,
          ),
        ],
      ),
      search: const fhir.BundleSearch(mode: fhir.SearchEntryMode.outcome),
    );

/// `_include`: for each `[source type]:[parameter][:target type]`, the
/// resources the matches' reference parameter points at, added with
/// `search.mode=include`.
///
/// R4B search.html 3.1.1.5.4, read whole 2026-09-06: "Both _include and
/// _revinclude are based on search parameters, rather than paths in the
/// resource, since joins, such as chaining, are already done by search
/// parameter." The targets come from the store's reference index by
/// parameter name, so `_include=Observation:patient` follows the `patient`
/// parameter (element `subject`). This used to walk the resource JSON for a
/// key named like the parameter, and found nothing for `patient`,
/// `medication`, or any parameter whose element has another name.
///
/// "Parameter values for both _include and _revinclude have three parts,
/// separated by a : character: The name of the source resource from which the
/// join comes; The name of the search parameter which must be of type
/// reference; (Optional) A specific of type of target resource". A spec whose
/// source type matches none of the sources adds nothing. `*` is "any search
/// parameter of type=reference". "If there is no reference, or no matching
/// resource, the resource cannot be retrieved (e.g. on a different server),
/// then the resource is omitted, and no error is returned."
///
/// Adds at most [limit] resources and returns whether any were left out.
/// The targets are read per type in one `IN (...)` call each
/// (`getResources`); this used to read them one by one.
Future<bool> _processIncludes(
  List<String> includeSpecs,
  List<fhir.Resource> sourceResources,
  List<fhir.Resource> includedResources,
  Set<String> includedResourceIds,
  FhirAntDb dbInterface, {
  Principal? principal,
  Set<String>? existingIds,
  int limit = 1 << 30,
}) async {
  final allIds = existingIds ?? includedResourceIds;
  var added = 0;
  var truncated = false;

  // Sources by type: an include spec names the type it joins from.
  final sourceIdsByType = <String, List<String>>{};
  for (final resource in sourceResources) {
    final id = resource.id?.valueString;
    if (id == null || id.isEmpty) continue;
    (sourceIdsByType[resource.resourceTypeString] ??= <String>[]).add(id);
  }

  for (final includeSpec in includeSpecs) {
    final parts = includeSpec.split(':');
    if (parts.length < 2) continue;
    final sourceType = parts[0];
    final parameter = parts[1] == '*' ? null : parts[1];
    final targetTypeFilter = parts.length > 2 ? parts[2] : null;
    final sourceIds = sourceIdsByType[sourceType];
    if (sourceIds == null) continue;

    final targets = await dbInterface.referenceTargets(
      sourceType,
      sourceIds,
      parameter: parameter,
      targetType: targetTypeFilter,
    );
    // New targets, grouped by type, in (type, id) order.
    final wanted = <String, List<String>>{};
    for (final (refType, refId) in targets) {
      final compositeKey = '$refType/$refId';
      if (allIds.contains(compositeKey) ||
          includedResourceIds.contains(compositeKey)) {
        continue;
      }
      (wanted[refType] ??= <String>[]).add(refId);
    }
    for (final refType in wanted.keys.toList()..sort()) {
      final refTypeEnum = fhir.R4ResourceType.fromString(refType);
      if (refTypeEnum == null) continue;
      if (principal != null && !principal.may(refType, 'r')) continue;
      final compartment = principal?.compartmentFor(refType, 'r');
      final ids = wanted[refType]!..sort();
      if (added >= limit) {
        truncated = true;
        break;
      }
      // One read per type, the ids cut to what the budget still allows
      // (a target that does not exist costs nothing, so a short read may be
      // followed by another for the rest).
      var from = 0;
      while (from < ids.length && added < limit) {
        final take =
            ids.sublist(from, (from + (limit - added)).clamp(0, ids.length));
        from += take.length;
        // Confined to the compartment when the token's read of this type
        // is: the members among the ids, through the store's compartment
        // condition, rather than every id.
        final read = compartment == null
            ? await dbInterface.getResources(refTypeEnum, take)
            : await dbInterface.search(
                resourceType: refTypeEnum,
                searchParameters: {
                  '_id': [take.join(',')],
                },
                compartment: compartment,
                count: take.length,
              );
        for (final refResource in read) {
          final compositeKey = '$refType/${refResource.id?.valueString}';
          if (includedResourceIds.contains(compositeKey)) continue;
          includedResources.add(refResource);
          includedResourceIds.add(compositeKey);
          added++;
        }
      }
      if (from < ids.length) truncated = true;
    }
  }
  return truncated;
}

/// `_revinclude`: for each `[type]:[parameter][:target type]`, the resources
/// of that type whose reference parameter points at one of the matches
/// (3.1.1.5.4: "any provenance resources that refer to the prescription").
///
/// One search per spec, with the matches' references as ONE comma-joined
/// value: R4B 3.1.1.4.17 makes a comma an OR and a repeated parameter an AND,
/// and this used to pass one element per match, which since fhir_r4_db
/// 0.11.0 asked for a resource whose parameter pointed at every match at once
/// and returned nothing for any page with more than one match. The optional
/// third part names the target type the parameter must point at, which is
/// the matches' type; a spec naming another type adds nothing.
///
/// Adds at most [limit] resources and returns whether any were left out:
/// each spec's search asks for one more than the budget, so the store never
/// reads more than the page can carry (it used to read every referrer).
Future<bool> _processRevIncludes(
  List<String> revincludeSpecs,
  List<fhir.Resource> sourceResources,
  List<fhir.Resource> includedResources,
  Set<String> includedResourceIds,
  FhirAntDb dbInterface, {
  Principal? principal,
  Set<String>? existingIds,
  int limit = 1 << 30,
}) async {
  final allIds = existingIds ?? includedResourceIds;
  var added = 0;
  var truncated = false;

  // The matches' references, by their type, so a target-type filter can pick.
  final refsByType = <String, List<String>>{};
  for (final r in sourceResources) {
    final id = r.id?.valueString;
    if (id == null || id.isEmpty) continue;
    (refsByType[r.resourceTypeString] ??= <String>[])
        .add('${r.resourceTypeString}/$id');
  }

  for (final revincludeSpec in revincludeSpecs) {
    final parts = revincludeSpec.split(':');
    // Per FHIR spec, search param is required — skip if missing
    if (parts.length < 2) continue;
    final revincludeType = fhir.R4ResourceType.fromString(parts[0]);
    if (revincludeType == null) continue;
    if (principal != null && !principal.may(parts[0], 'r')) continue;
    final revincludeSearchParam = parts[1];
    final targetTypeFilter = parts.length > 2 ? parts[2] : null;

    final refs = targetTypeFilter == null
        ? refsByType.values.expand((v) => v).toList()
        : (refsByType[targetTypeFilter] ?? const <String>[]);
    if (refs.isEmpty) continue;

    if (added >= limit) {
      truncated = true;
      break;
    }
    final revincludeResults = await dbInterface.search(
      resourceType: revincludeType,
      searchParameters: {
        revincludeSearchParam: [refs.join(',')],
      },
      count: limit - added + 1,
      compartment: principal?.compartmentFor(parts[0], 'r'),
    );

    for (final revResource in revincludeResults) {
      final revType = revResource.resourceTypeString;
      final revId = revResource.id?.toString() ?? '';
      final compositeKey = '$revType/$revId';
      if (!allIds.contains(compositeKey) &&
          !includedResourceIds.contains(compositeKey)) {
        if (added >= limit) {
          truncated = true;
          break;
        }
        includedResources.add(revResource);
        includedResourceIds.add(compositeKey);
        added++;
      }
    }
  }
  return truncated;
}

/// Handler to create a resource of a given type
Future<Response> postResourceHandler(
  Request request,
  String resourceType,
  FhirAntDb dbInterface, {
  SubscriptionService? subscriptions,
  FileScanner? fileScanner,
}) async {
  // Defaults to a real service rather than to null. A nullable notifier that
  // quietly does nothing when a caller forgets to pass it is the same defect
  // as an empty exported handler: it looks wired and is not.
  final subs = subscriptions ?? SubscriptionService(dbInterface);
  // The body is parsed outside the block below: a garbled body is the
  // client's 400, and everything after it that fails is the server's 500.
  // One catch used to answer both as 400 "Internal error", so a store
  // failure was reported as the client's fault (found by
  // store_failure_carries_cause_test.dart, REVIEW-2026-09-17 ST7).
  final fhir.Resource resource;
  try {
    resource = fhir.Resource.fromJsonString(await request.readAsString());
  } catch (e) {
    return validationOutcome('Invalid resource: $e');
  }
  try {
    if (resource.resourceTypeString != resourceType) {
      FhirantLogging().logWarning(
        'Resource type mismatch: expected $resourceType, '
        'got ${resource.resourceTypeString}',
      );
      return validationOutcome(
        'Resource type in URL does not match resource type in body',
      );
    }

    // Before the If-None-Exist transaction below opens: a scan is a round
    // trip to clamd, and the store has one connection.
    final fileRefused = await fileRefusal(fileScanner, resource);
    if (fileRefused != null) return fileRefusalResponse(fileRefused);

    // Patient-level scope enforcement for create: decided first, because
    // the If-None-Exist search below runs inside the same compartment. It
    // used to run unconfined, so a patient-scoped token could name another
    // patient's resource in the header and be answered with it
    // (REVIEW-2026-09-08 row 8).
    final createPatientId = patientContextFor(request, resourceType, 'c');

    // The If-None-Exist search and the create are one database transaction,
    // so of two conditional creates at once the second sees the first's
    // resource (R4B http.html 3.1.0.8.1: the variant exists "to avoid the
    // risk of two clients creating duplicate resources"). They were separate
    // steps, and ten at once made ten (REVIEW-2026-10-17, ASVS 5.0.0
    // V15.4.2). The answer is a Response to send, or the saved resource.
    final ifNoneExist = request.headers['if-none-exist'];
    Future<Object> searchAndSave() async {
      // Conditional create: If-None-Exist header
      if (ifNoneExist != null && ifNoneExist.isNotEmpty) {
        final type = fhir.R4ResourceType.fromString(resourceType);
        if (type != null) {
          final searchUri = Uri(query: ifNoneExist);
          final searchParams = <String, List<String>>{};
          for (final entry in searchUri.queryParametersAll.entries) {
            searchParams[entry.key] = entry.value;
          }

          final unreachable = unsearchableTypesReachedBy(
            Principal.of(request),
            dbInterface,
            resourceType,
            searchParams,
            withSearchedType: true,
          );
          if (unreachable.isNotEmpty) {
            return forbidden(unsearchableTypesMessage(unreachable));
          }
          if (searchParams.isNotEmpty) {
            final List<fhir.Resource> existing;
            try {
              // Two rows settle it: none creates, one is returned, two or
              // more is a 412. Without a count every match was hydrated to
              // learn which (REVIEW-2026-09-17 Q9).
              existing = await dbInterface.search(
                resourceType: type,
                searchParameters: searchParams,
                count: 2,
                compartment: createPatientId == null
                    ? null
                    : patientCompartment(createPatientId),
              );
            } on ValueSetRefusal catch (e) {
              // `:in` / `:not-in` against a ValueSet this store cannot
              // evaluate or does not hold: refused, not answered from the
              // parts it can.
              return _searchRefusal(e.message, valueSetIssue(e));
            } on UnsupportedSearchModifier catch (e) {
              return _searchRefusal(
                'If-None-Exist: ${e.message}',
                fhir.IssueType.notSupported,
              );
            } on InvalidSearchValue catch (e) {
              return _searchRefusal(
                'If-None-Exist: ${e.message}',
                fhir.IssueType.invalid,
              );
            } on AmbiguousReference catch (e) {
              return _searchRefusal(
                'If-None-Exist: ${e.message}',
                fhir.IssueType.invalid,
              );
            }

            if (existing.length == 1) {
              return Response.ok(
                existing.first.toJsonString(),
                headers: FhirHttpHeaders.resourceHeaders(existing.first),
              );
            } else if (existing.length > 1) {
              return Response(
                412,
                body: fhir.OperationOutcome(
                  issue: [
                    fhir.OperationOutcomeIssue(
                      severity: fhir.IssueSeverity.error,
                      // Not `duplicate`, "An attempt was made to create a
                      // duplicate record": nothing was created. R4B
                      // codesystem-issue-type.html (read 2026-12-19):
                      // `multiple-matches`, "Multiple matching records were
                      // found when the operation required only one match",
                      // as a conditional update answers.
                      code: fhir.IssueType.multipleMatches,
                      diagnostics:
                          'Multiple matches found for If-None-Exist criteria'
                              .toFhirString,
                    ),
                  ],
                ).toJsonString(),
                headers: {'Content-Type': 'application/json'},
              );
            }
            // No match: proceed with create
          }
        }
      }

      if (createPatientId != null) {
        if (!await isNewResourceInPatientCompartment(
          resource,
          createPatientId,
          dbInterface,
        )) {
          return patientScopeForbiddenResponse(
            resourceType,
            resource.id?.toString() ?? 'new',
            createPatientId,
          );
        }
      }
      final storeRefused = await storeRefusal(
        Principal.of(request),
        resource,
        db: dbInterface,
        creating: true,
      );
      if (storeRefused != null) return storeRefused;
      // A device's log entry (auth/audit_feed.dart): IHE ITI-20 "shall
      // validate".
      if (resource is fhir.AuditEvent) {
        final invalid = await auditEventInvalid(dbInterface, resource);
        if (invalid != null) return invalid;
      }
      final unknownCreate = unknownRequiredCodes(resource);
      if (unknownCreate.isNotEmpty) {
        return outcome(
          400,
          fhir.IssueType.codeInvalid,
          unknownCodesMessage(unknownCreate),
        );
      }

      // R4B http.html §3.1.0.8 create (read 2026-09-08): "If an id is
      // provided, the server SHALL ignore it." and "The server SHALL populate
      // the id, meta.versionId and meta.lastUpdated with the new correct
      // values." A POST used to keep the client's id and update the resource
      // that had it, answering 201 (REVIEW-2026-09-08 row 21).
      var resourceWithId = withCreatedId(resource);
      // R4 subscription.html: a client creates a Subscription as `requested`,
      // and the SERVER decides whether it can process it. Deciding before the
      // save means the stored status is the server's answer, never the client's
      // claim.
      if (resourceWithId is fhir.Subscription) {
        resourceWithId = await subs.activate(
          resourceWithId,
          principal: Principal.of(request),
        );
      }
      try {
        // The rules again, with the save: they rest on other records too
        // (a note and the one it says it replaces).
        return await dbInterface.transaction<Object>(() async {
          await storeStillAllowed(
            Principal.of(request),
            resource,
            db: dbInterface,
            creating: true,
          )();
          return dbInterface.saveResource(resourceWithId);
        });
      } on RefusedAtSave catch (e) {
        return e.response;
      } on InvalidSearchParameter catch (e) {
        return invalidSearchParameter(e);
      }
    }

    late final Object saved;
    if (ifNoneExist != null && ifNoneExist.isNotEmpty) {
      await dbInterface.transaction<void>(() async {
        saved = await searchAndSave();
      });
    } else {
      saved = await searchAndSave();
    }
    final answer = saved;
    if (answer is Response) return answer;
    final savedResource = answer as fhir.Resource;
    {
      final responseResource = savedResource;

      await subs.onResourceChanged(
        responseResource,
        writtenBy: Principal.of(request),
      );

      FhirantLogging().logInfo(
        'Resource of type $resourceType saved successfully with ID: {id}',
      );

      final headers = FhirHttpHeaders.resourceHeaders(responseResource);
      // http.html create: "Location: [base]/[type]/[id]/_history/[vid] …
      // if the server understands versioning, the version is included."
      headers['Location'] = '/$resourceType/${savedResource.id}/_history/'
          '${responseResource.meta?.versionId?.valueString ?? '1'}';

      final preference = FhirHttpHeaders.parsePreferReturn(request.headers);
      // The request path (`Patient`) names no record, so the server's own
      // record of a create named none. AuditEvent.entity.what
      // (hl7.fhir.r4b.core#4.3.0 StructureDefinition-AuditEvent.json, read
      // 2026-12-06): "Identifies a specific instance of the entity."
      return FhirHttpHeaders.preferredResponse(
        statusCode: 201,
        resource: responseResource,
        headers: headers,
        preference: preference,
      ).change(context: {'audit_entity': '$resourceType/${savedResource.id}'});
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Error processing request for resource type: $resourceType',
      e,
      stackTrace,
    );
    return exceptionOutcome('Error processing request', 'Internal error');
  }
}

/// Handler to update a resource by its type and ID
///
/// With [deferredChanges], the saved resource is added to it instead of
/// being handed to the subscriptions: the caller runs this inside a database
/// transaction and notifies after the commit (subscriptions fire after
/// commit).
Future<Response> putResourceHandler(
  Request request,
  String resourceType,
  String id,
  FhirAntDb dbInterface, {
  SubscriptionService? subscriptions,
  FileScanner? fileScanner,
  List<fhir.Resource>? deferredChanges,
}) async {
  final subs = subscriptions ?? SubscriptionService(dbInterface);
  // The body is parsed outside the block below, as the POST's is: a garbled
  // body, or an element value the model refuses, is the client's 400. Inside
  // the one catch it was a 500 (REVIEW-2026-10-06 finding 6, probe P3),
  // which the garbled-body test did not see (finding 5).
  final fhir.Resource updatedResource;
  try {
    updatedResource =
        fhir.Resource.fromJsonString(await request.readAsString());
  } catch (e) {
    return validationOutcome('Invalid resource: $e');
  }
  try {
    if (updatedResource.resourceTypeString != resourceType) {
      FhirantLogging().logWarning(
        'Resource type mismatch in update: expected $resourceType, '
        'got ${updatedResource.resourceTypeString}',
      );
      return validationOutcome(
        'Resource type in URL does not match resource type in body',
      );
    }

    // Compare ID as string
    final resourceId = updatedResource.id?.toString() ?? '';
    if (resourceId != id) {
      FhirantLogging().logWarning(
        'Resource ID mismatch in update',
      );
      return validationOutcome(
        'Resource ID in URL does not match resource ID in body',
      );
    }
    // A client-supplied id must be an `id` (fhir_id.dart). `PUT
    // /Patient/a$b_c` was a 201, and the id then sat in every URL the
    // server built from it (REVIEW-2026-09-17 C5).
    if (!isFhirId(id)) {
      return validationOutcome(
        '"$id" is not a FHIR id: letters, digits, "-" and ".", 1 to 64 '
        'characters',
      );
    }

    // Patient-level scope enforcement for update: the stored resource must
    // be in the compartment, and so must the resource about to replace it.
    // Only the stored one used to be checked, so a patient could write its
    // own Observation with another patient as subject and move it out of
    // the compartment (REVIEW-2026-09-08 row 11).
    //
    // A resource that does not exist yet ("Update as Create", R4B
    // http.html, advertised as `updateCreate: true`) has no index rows to
    // be a member by, and the membership check refused it: `PUT
    // /Observation/new` of the patient's own Observation was 403 over REST
    // and 201 as a Bundle entry (REVIEW-2026-10-06 finding 7, probe P4).
    // The body is the rule for a create, as it is in the Bundle.
    final type = fhir.R4ResourceType.fromString(resourceType);
    // The newest version held before anything is decided from the stored
    // record: the save below writes only if it is still the newest
    // (saveResourceIfStill).
    final judged = await dbInterface.latestVersionId(resourceType, id);
    final existing =
        type == null ? null : await dbInterface.getResource(type, id);
    final updatePatientId = patientContextFor(request, resourceType, 'u');
    if (updatePatientId != null) {
      if (existing != null &&
          !await isInPatientCompartment(
            resourceType,
            id,
            updatePatientId,
            dbInterface,
          )) {
        return patientScopeForbiddenResponse(resourceType, id, updatePatientId);
      }
      if (!await isNewResourceInPatientCompartment(
        updatedResource,
        updatePatientId,
        dbInterface,
      )) {
        return patientScopeForbiddenResponse(resourceType, id, updatePatientId);
      }
    }

    final storeRefused = await storeRefusal(
      Principal.of(request),
      updatedResource,
      db: dbInterface,
    );
    if (storeRefused != null) return storeRefused;
    // A conditional update scanned the body before its transaction opened,
    // and calls this with no scanner (_resolveAndPut).
    final fileRefused = await fileRefusal(fileScanner, updatedResource);
    if (fileRefused != null) return fileRefusalResponse(fileRefused);
    final unknownUpdate = unknownRequiredCodes(updatedResource);
    if (unknownUpdate.isNotEmpty) {
      return outcome(
        400,
        fhir.IssueType.codeInvalid,
        unknownCodesMessage(unknownUpdate),
      );
    }

    // Conditional update: If-Match header. The check happens INSIDE the
    // database write (FhirAntDb.saveResource, ifMatchVersion), in the same
    // transaction as the version read, so no other update can land between
    // the check and the write; a mismatch surfaces as VersionConflict.
    final ifMatch = FhirHttpHeaders.parseETag(request.headers['if-match']);

    // A create (nothing stored under the id) or an update.
    final isCreate = existing == null;

    final toSave = updatedResource is fhir.Subscription
        ? await subs.activate(updatedResource, principal: Principal.of(request))
        : updatedResource;
    final fhir.Resource savedResource;
    try {
      savedResource = await dbInterface.saveResourceIfStill(
        toSave,
        judged: judged,
        ifMatchVersion: ifMatch,
        // The rules again, with the save: they rest on other records too.
        stillAllowed: storeStillAllowed(
          Principal.of(request),
          updatedResource,
          db: dbInterface,
        ),
      );
    } on RefusedAtSave catch (e) {
      return e.response;
    } on ChangedMeanwhile {
      return changedMeanwhile(resourceType, id);
    } on VersionConflict catch (e) {
      return _preconditionFailed(
        e.actual == null
            ? 'Resource does not exist (If-Match precondition failed)'
            : 'Version mismatch (If-Match precondition failed)',
      );
    } on InvalidSearchParameter catch (e) {
      return invalidSearchParameter(e);
    }
    {
      final responseResource = savedResource;

      if (deferredChanges != null) {
        deferredChanges.add(responseResource);
      } else {
        await subs.onResourceChanged(
          responseResource,
          writtenBy: Principal.of(request),
        );
      }

      FhirantLogging().logInfo(
        'Resource of type $resourceType '
        '${isCreate ? "created" : "updated"} successfully with ID: {id}',
      );

      final preference = FhirHttpHeaders.parsePreferReturn(request.headers);
      return FhirHttpHeaders.preferredResponse(
        statusCode: isCreate ? 201 : 200,
        resource: responseResource,
        headers: FhirHttpHeaders.resourceHeaders(responseResource),
        preference: preference,
      );
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Error updating resource of type: $resourceType with ID: {id}',
      e,
      stackTrace,
    );
    return exceptionOutcome('Error updating resource', 'Internal error');
  }
}

/// Handler to fetch a specific resource by its type and ID
Future<Response> getResourceByIdHandler(
  Request request,
  String resourceType,
  String id,
  FhirAntDb dbInterface,
) async {
  try {
    final lookup = await lookupStored(
      request,
      dbInterface,
      resourceType,
      id,
      permission: 'r',
    );
    if (lookup is StoredFound) {
      final resource = lookup.resource;

      // Check If-None-Match for conditional read (ETag-based)
      final ifNoneMatch =
          FhirHttpHeaders.parseETag(request.headers['if-none-match']);
      final currentVersion = resource.meta?.versionId?.valueString;
      if (ifNoneMatch != null &&
          currentVersion != null &&
          ifNoneMatch == currentVersion) {
        return Response(
          304,
          headers: FhirHttpHeaders.resourceHeaders(resource),
        );
      }

      // Check If-Modified-Since for conditional read (date-based)
      final ifModifiedSince = request.headers['if-modified-since'];
      if (ifModifiedSince != null) {
        try {
          final sinceDate = HttpDate.parse(ifModifiedSince);
          final lastUpdated = resource.meta?.lastUpdated?.valueDateTime;
          if (lastUpdated != null && !lastUpdated.isAfter(sinceDate)) {
            return Response(
              304,
              headers: FhirHttpHeaders.resourceHeaders(resource),
            );
          }
        } catch (_) {
          // Ignore malformed If-Modified-Since headers
        }
      }

      FhirantLogging().logInfo(
        'Resource of type $resourceType with ID: {id} found.',
      );

      // Apply response shaping
      final queryParams = request.url.queryParameters;
      final summary = queryParams['_summary'];
      final elementsParam = queryParams['_elements'];
      final elements = elementsParam
          ?.split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();

      // _summary and _elements are mutually exclusive (per FHIR spec)
      if (summary != null &&
          summary != 'false' &&
          elements != null &&
          elements.isNotEmpty) {
        return validationOutcome(
          '_summary and _elements are mutually exclusive; specify only one',
        );
      }

      String responseBody;
      if (summary != null && summary != 'false') {
        final json =
            jsonDecode(resource.toJsonString()) as Map<String, dynamic>;
        final shaped = FhirResponseShaper.shapeSummary(json, summary);
        responseBody = jsonEncode(shaped);
      } else if (elements != null && elements.isNotEmpty) {
        final json =
            jsonDecode(resource.toJsonString()) as Map<String, dynamic>;
        final shaped = FhirResponseShaper.shapeElements(json, elements);
        responseBody = jsonEncode(shaped);
      } else {
        responseBody = resource.toJsonString();
      }

      return Response.ok(
        responseBody,
        headers: FhirHttpHeaders.resourceHeaders(resource),
      );
    } else if (lookup is StoredAbsent) {
      // Absent, so the type is real. Check whether it was deleted (history
      // rows but no current version).
      final type = fhir.R4ResourceType.fromString(resourceType)!;
      if (await dbInterface.countHistory(type, id) > 0) {
        // A deleted resource has no compartment rows to check against, so a
        // confined caller cannot be told it was ever there: absent
        // (REVIEW-2026-09-17 A13).
        if (patientContextFor(request, resourceType, 'r') != null) {
          return patientScopeNotFoundResponse(resourceType, id);
        }
        FhirantLogging().logWarning(
          'Resource $resourceType/{id} was deleted (410 Gone).',
        );
        return Response(
          410,
          body: fhir.OperationOutcome(
            issue: [
              fhir.OperationOutcomeIssue(
                severity: fhir.IssueSeverity.error,
                code: fhir.IssueType.deleted,
                diagnostics:
                    'Resource $resourceType/$id has been deleted'.toFhirString,
              ),
            ],
          ).toJsonString(),
          headers: {'Content-Type': 'application/json'},
        );
      }

      FhirantLogging().logWarning(
        'Resource of type $resourceType with ID: {id} not found.',
      );
      return notFoundOutcome('$resourceType/$id');
    } else {
      return lookupRefusal(lookup);
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Error fetching resource of type: $resourceType with ID: {id}',
      e,
      stackTrace,
    );
    return exceptionOutcome('Failed to fetch resource', 'Internal error');
  }
}

/// Handler to delete a resource by its type and ID
Future<Response> deleteResourceHandler(
  Request request,
  String resourceType,
  String id,
  FhirAntDb dbInterface, {
  SubscriptionService? subscriptions,
}) async {
  try {
    // The newest version held before anything is decided from the stored
    // record: the delete below goes through only if it is still the
    // newest (deleteResourceIfStill; review 2026-12-28: a draft signed
    // while its delete was being allowed was deleted, signed).
    final judged = await dbInterface.latestVersionId(resourceType, id);
    final lookup = await lookupStored(
      request,
      dbInterface,
      resourceType,
      id,
      permission: 'd',
    );
    if (lookup is! StoredFound) return lookupRefusal(lookup);
    final type = lookup.type;
    final deleteRefused = await deleteRefusal(
      Principal.of(request),
      resourceType,
      id,
      dbInterface,
    );
    if (deleteRefused != null) return forbidden(deleteRefused);

    // Conditional delete: If-Match header, checked inside the delete's
    // transaction (FhirAntDb.deleteResource, ifMatchVersion).
    final ifMatch = FhirHttpHeaders.parseETag(request.headers['if-match']);
    final bool success;
    try {
      success = await dbInterface.deleteResourceIfStill(
        type,
        id,
        judged: judged,
        ifMatchVersion: ifMatch,
      );
    } on ChangedMeanwhile {
      return changedMeanwhile(resourceType, id);
    } on VersionConflict {
      return _preconditionFailed(
        'Version mismatch (If-Match precondition failed)',
      );
    }
    if (success) {
      FhirantLogging().logInfo(
        'Resource of type $resourceType with ID: {id} deleted successfully.',
      );
      // Live Subscriptions hear of deletes (LiveUpdates).
      await subscriptions?.onResourceDeleted(
        resourceType,
        id,
        writtenBy: Principal.of(request),
      );
      // Return 204 No Content per FHIR spec, or 200 with OperationOutcome
      // Using 204 as it's more RESTful for successful deletion
      return Response(204);
    } else {
      FhirantLogging().logError(
        'Failed to delete resource of type: $resourceType with ID: {id}',
      );
      return exceptionOutcome(
        'Failed to delete resource',
        'Database operation failed',
      );
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Error deleting resource of type: $resourceType with ID: {id}',
      e,
      stackTrace,
    );
    return exceptionOutcome('Error deleting resource', 'Internal error');
  }
}

/// The target of a conditional update, `PUT [base]/[type]?[search
/// parameters]`, from the matches of the criteria inside [compartment].
/// R4B http.html 3.1.0.4.3, section read whole 2026-09-18, the five rows
/// verbatim:
///
/// - "No matches, no id provided: The server creates the resource" → null;
///   the caller assigns the id.
/// - "No matches, id provided: The server treats the interaction as an
///   Update as Create interaction" → [bodyId].
/// - "One Match, no resource id provided OR (resource id provided and it
///   matches the found resource): The server performs the update against
///   the matching resource" → the match's id.
/// - "One Match, resource id provided but does not match resource found:
///   The server returns a 400 Bad Request error".
/// - "Multiple matches: The server returns a 412 Precondition Failed
///   error".
///
/// Criteria that name no search parameter are refused with a 400: a PUT
/// to the type with nothing to match is an update of nothing. The page
/// also says "If an id is provided, the server SHALL ignore it"; the rows
/// above, which use the id, are the behaviour this follows, and a provided
/// id never chooses the target over the criteria. Both the REST route and
/// a Bundle entry resolve through this; the store's own refusals (an
/// unsupported modifier, an invalid value) propagate for the caller to
/// answer as it answers a search.
Future<String?> resolveConditionalUpdate(
  FhirAntDb dbInterface,
  fhir.R4ResourceType type,
  Map<String, List<String>> query,
  String? bodyId, {
  CompartmentScope? compartment,
  Principal? principal,
}) async {
  final unreachable = unsearchableTypesReachedBy(
    principal,
    dbInterface,
    '$type',
    query,
    withSearchedType: true,
  );
  if (unreachable.isNotEmpty) {
    throw ConditionalUpdateRefused(
      403,
      unsearchableTypesMessage(unreachable),
    );
  }
  final parsed = SearchParameterParser.parseQueryParameters(query);
  final invalid = parsed.invalidParams;
  if (invalid != null) {
    throw ConditionalUpdateRefused(400, invalid.join('; '));
  }
  final searchParams = parsed.searchParams;
  if (searchParams == null || searchParams.isEmpty) {
    throw const ConditionalUpdateRefused(
      400,
      'A conditional update needs at least one search parameter: '
      'PUT [base]/[type]?[search parameters]',
    );
  }
  final matches = await dbInterface.search(
    resourceType: type,
    searchParameters: searchParams,
    count: 2,
    compartment: compartment,
  );
  if (matches.length > 1) {
    throw const ConditionalUpdateRefused(
      412,
      'The criteria match more than one resource; a conditional update '
      'needs criteria that select one',
    );
  }
  final id = bodyId == null || bodyId.isEmpty ? null : bodyId;
  if (matches.isEmpty) return id;
  final found = matches.single.id!.valueString!;
  if (id != null && id != found) {
    throw ConditionalUpdateRefused(
      400,
      'The resource carries id "$id" but the criteria match "$found"',
    );
  }
  return found;
}

/// A conditional update the server will not perform: the HTTP [status]
/// (400 or 412) and the message.
class ConditionalUpdateRefused implements Exception {
  /// Creates the refusal.
  const ConditionalUpdateRefused(this.status, this.message);

  /// 400 for a bad request, 412 for criteria matching more than one.
  final int status;

  /// What was refused and why.
  final String message;

  @override
  String toString() => 'ConditionalUpdateRefused($status): $message';
}

/// Handler for the conditional update, `PUT /[type]?[search parameters]`
/// (REVIEW-2026-09-17 C2: the CapabilityStatement claimed it and the route
/// did not exist). The target is resolved by [resolveConditionalUpdate];
/// the write is then `PUT /[type]/[id]` with every rule of that route
/// (If-Match, compartments, store refusals, Subscription activation, 200
/// or 201) through [putResourceHandler].
Future<Response> conditionalUpdateHandler(
  Request request,
  String resourceType,
  FhirAntDb dbInterface, {
  SubscriptionService? subscriptions,
  FileScanner? fileScanner,
}) async {
  final type = fhir.R4ResourceType.fromString(resourceType);
  if (type == null) {
    return validationOutcome('Invalid resource type');
  }
  final body = await request.readAsString();
  final fhir.Resource resource;
  try {
    resource = fhir.Resource.fromJsonString(body);
  } catch (e) {
    return validationOutcome('Invalid resource: $e');
  }
  if (resource.resourceTypeString != resourceType) {
    return validationOutcome(
      'Resource type in URL does not match resource type in body',
    );
  }
  // Scanned here, before the transaction opens; the put inside it is given
  // no scanner. The resource it stores carries the same files.
  final fileRefused = await fileRefusal(fileScanner, resource);
  if (fileRefused != null) return fileRefusalResponse(fileRefused);
  final patientId = patientContextFor(request, resourceType, 'u');
  // The search that picks the target and the write are one database
  // transaction, so of two conditional updates at once with no match only
  // one creates (R4B http.html 3.1.0.4.3, "No matches, no id provided: The
  // server creates the resource"); they were separate steps, and ten at
  // once made ten (REVIEW-2026-10-17, ASVS 5.0.0 V15.4.2). Subscriptions
  // are told after the commit.
  final subs = subscriptions ?? SubscriptionService(dbInterface);
  final changed = <fhir.Resource>[];
  late final Response response;
  await dbInterface.transaction<void>(() async {
    response = await _resolveAndPut(
      request,
      resourceType,
      type,
      resource,
      patientId,
      dbInterface,
      subs,
      changed,
    );
  });
  for (final c in changed) {
    await subs.onResourceChanged(c, writtenBy: Principal.of(request));
  }
  return response;
}

/// [conditionalUpdateHandler]'s search for the target and its write.
Future<Response> _resolveAndPut(
  Request request,
  String resourceType,
  fhir.R4ResourceType type,
  fhir.Resource resource,
  String? patientId,
  FhirAntDb dbInterface,
  SubscriptionService subs,
  List<fhir.Resource> changed,
) async {
  final String? target;
  try {
    target = await resolveConditionalUpdate(
      dbInterface,
      type,
      request.url.queryParametersAll,
      resource.id?.valueString,
      compartment: patientId == null ? null : patientCompartment(patientId),
      principal: Principal.of(request),
    );
  } on ConditionalUpdateRefused catch (e) {
    return _refusal(
      e.status,
      e.status == 412 ? fhir.IssueType.multipleMatches : fhir.IssueType.invalid,
      e.message,
    );
  } on ValueSetRefusal catch (e) {
    return _searchRefusal(e.message, valueSetIssue(e));
  } on UnsupportedSearchModifier catch (e) {
    return _searchRefusal(e.message, fhir.IssueType.notSupported);
  } on InvalidSearchValue catch (e) {
    return _searchRefusal(e.message, fhir.IssueType.invalid);
  } on AmbiguousReference catch (e) {
    return _searchRefusal(e.message, fhir.IssueType.invalid);
  }
  final fhir.Resource withId;
  if (target == null) {
    withId = withCreatedId(resource);
  } else if (resource.id?.valueString == target) {
    withId = resource;
  } else {
    withId = fhir.Resource.fromJson({...resource.toJson(), 'id': target});
  }
  return putResourceHandler(
    request.change(body: withId.toJsonString()),
    resourceType,
    withId.id!.valueString!,
    dbInterface,
    subscriptions: subs,
    deferredChanges: changed,
  );
}

/// An OperationOutcome with one error issue, at [status].
Response _refusal(int status, fhir.IssueType code, String message) => Response(
      status,
      body: fhir.OperationOutcome(
        issue: [
          fhir.OperationOutcomeIssue(
            severity: fhir.IssueSeverity.error,
            code: code,
            diagnostics: message.toFhirString,
          ),
        ],
      ).toJsonString(),
      headers: {'Content-Type': 'application/json'},
    );

/// Handler for conditional delete by search (DELETE /`<resourceType>`?params)
///
/// Supports both single and multiple deletion:
/// - 0 matches: return 200 with OperationOutcome (nothing to delete)
/// - 1+ matches: delete all and return 204
Future<Response> conditionalDeleteHandler(
  Request request,
  String resourceType,
  FhirAntDb dbInterface, {
  SubscriptionService? subscriptions,
}) async {
  try {
    final type = fhir.R4ResourceType.fromString(resourceType);
    if (type == null) {
      FhirantLogging().logWarning(
        'Invalid resource type for conditional delete: $resourceType',
      );
      return validationOutcome('Invalid resource type');
    }

    final queryParams = request.url.queryParametersAll;
    final parsed = SearchParameterParser.parseQueryParameters(queryParams);
    final searchParams = parsed.searchParams;

    if (searchParams == null || searchParams.isEmpty) {
      return validationOutcome(
        'Conditional delete requires at least one search parameter',
      );
    }
    final unreachable = unsearchableTypesReachedBy(
      Principal.of(request),
      dbInterface,
      resourceType,
      queryParams,
      withSearchedType: true,
    );
    if (unreachable.isNotEmpty) {
      return forbidden(unsearchableTypesMessage(unreachable));
    }

    // Bounded: R4B http.html "conditional delete" leaves the multiple-match
    // case to server policy ("the server may delete all matching resources,
    // or return 412 Precondition Failed"); this server deletes up to
    // [kMaxConditionalDeletes] in one transaction and refuses beyond that,
    // so one URL cannot empty a store or leave it half emptied
    // (REVIEW-2026-09-06 finding 41). One more than the limit is asked for,
    // to know whether the limit was exceeded without counting the whole set.
    // Inside the token's compartment, if it has one: a patient-scoped
    // `DELETE /Observation?status=final` used to delete every patient's
    // (REVIEW-2026-09-08 row 9).
    final deletePatientId = patientContextFor(request, resourceType, 'd');
    final results = await dbInterface.search(
      resourceType: type,
      searchParameters: searchParams,
      count: kMaxConditionalDeletes + 1,
      compartment:
          deletePatientId == null ? null : patientCompartment(deletePatientId),
    );
    if (results.length > kMaxConditionalDeletes) {
      return Response(
        412,
        body: fhir.OperationOutcome(
          issue: [
            fhir.OperationOutcomeIssue(
              severity: fhir.IssueSeverity.error,
              code: fhir.IssueType.tooCostly,
              diagnostics: 'Conditional delete matches more than '
                      '$kMaxConditionalDeletes $resourceType resources; narrow '
                      'the criteria'
                  .toFhirString,
            ),
          ],
        ).toJsonString(),
        headers: {'Content-Type': 'application/json'},
      );
    }

    if (results.isEmpty) {
      return Response.ok(
        fhir.OperationOutcome(
          issue: [
            fhir.OperationOutcomeIssue(
              severity: fhir.IssueSeverity.information,
              code: fhir.IssueType.notFound,
              diagnostics:
                  'No resources matched the search criteria'.toFhirString,
            ),
          ],
        ).toJsonString(),
        headers: {'Content-Type': 'application/json'},
      );
    }

    // Every match is checked first, so one refused deletes none.
    for (final resource in results) {
      final refused = await deleteRefusal(
        Principal.of(request),
        resourceType,
        resource.id?.valueString ?? '',
        dbInterface,
      );
      if (refused != null) return forbidden(refused);
    }

    // Delete all matching resources, together or not at all.
    // Each only if it is still the version the search found and the
    // check above judged; one changed since deletes none.
    final gone = <String>[];
    final int deleted;
    try {
      deleted = await dbInterface.transaction(() async {
        var n = 0;
        for (final resource in results) {
          final id = resource.id?.toString() ?? '';
          if (await dbInterface.deleteResourceIfStill(
            type,
            id,
            judged: resource.meta?.versionId?.valueString,
          )) {
            n++;
            gone.add(id);
          }
        }
        return n;
      });
    } on ChangedMeanwhile {
      return changedMeanwhile(
        resourceType,
        results.map((r) => r.id?.valueString ?? '').join(', '),
      );
    }
    // Once durable: live Subscriptions hear of deletes (LiveUpdates).
    for (final id in gone) {
      await subscriptions?.onResourceDeleted(
        resourceType,
        id,
        writtenBy: Principal.of(request),
      );
    }

    FhirantLogging().logInfo(
      'Conditional delete: deleted $deleted of ${results.length} '
      '$resourceType resources',
    );
    return Response(204);
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Error in conditional delete for $resourceType',
      e,
      stackTrace,
    );
    return exceptionOutcome('Error in conditional delete', 'Internal error');
  }
}

/// Helper method to extract references from a resource JSON
/// Returns an empty searchset Bundle response.
/// A 400 with an OperationOutcome for a search the store refused.
///
/// Three refusals come out of fhir_r4_db and each names its rule: an
/// unsupported modifier (R4 3.1.1.4.4, a SHALL: "using an HTTP 400 error with
/// an OperationOutcome with a clear error message"; issue code
/// `not-supported`), a value that is not syntactically valid for its
/// parameter's type (3.1.1.3; `invalid`), and a bare logical id that refers
/// to more than one resource type (3.1.1.4.12; `invalid`). The store's
/// message already says what was asked for and what was allowed.
/// The issue type of a [ValueSetRefusal]: what the store does not hold is
/// `not-found`, what it does not implement is `not-supported`.
fhir.IssueType valueSetIssue(ValueSetRefusal refusal) =>
    refusal.issueCode == 'not-found'
        ? fhir.IssueType.notFound
        : fhir.IssueType.notSupported;

Response _searchRefusal(
  String message,
  fhir.IssueType code, {
  int status = 400,
}) {
  FhirantLogging().logInfo('Rejected search ($code)');
  return Response(
    status,
    body: fhir.OperationOutcome(
      issue: [
        fhir.OperationOutcomeIssue(
          severity: fhir.IssueSeverity.error,
          code: code,
          diagnostics: message.toFhirString,
        ),
      ],
    ).toJsonString(),
    headers: {'Content-Type': 'application/json'},
  );
}

/// 412 with an OperationOutcome, for an `If-Match` the store did not accept.
Response _preconditionFailed(String diagnostics) => Response(
      412,
      body: fhir.OperationOutcome(
        issue: [
          fhir.OperationOutcomeIssue(
            severity: fhir.IssueSeverity.error,
            code: fhir.IssueType.conflict,
            diagnostics: diagnostics.toFhirString,
          ),
        ],
      ).toJsonString(),
      headers: {'Content-Type': 'application/json'},
    );
