import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/handlers/validate_handler.dart';
import 'package:fhirant_server/src/services/subscription_service.dart';
import 'package:fhirant_server/src/utils/spec_loader.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

/// fhirant writes two extensions of its own onto a Subscription
/// (services/subscription_service.dart): the count of failed deliveries in a
/// row, and the patient compartment the creator's searches were confined to.
/// Its servers write two more onto the meta of each version a sync stores
/// (fhirant_db local_save.dart): when, and by whom, it was first saved.
/// An extension with no definition is an error to the validator, as to HL7's
/// ("The extension ... could not be found so is not allowed here", measured
/// 2026-12-16 in tool/own_extensions_2026-12-16/results.txt). The
/// definitions ship in assets/fhir_spec/fhirant-extensions.ndjson and load
/// with the specification, so a Subscription fhirant wrote validates clean.

const _dir = 'assets/fhir_spec';
const _ownFile = 'fhirant-extensions.ndjson';

/// fhirant's own canonical base, as its OperationDefinitions use
/// (fhirant-operations.ndjson, chosen 2026-09-18).
const _ownBase = 'http://fhirfli.dev/fhirant/StructureDefinition/';

Stream<String> _lines(String file, [bool Function(String)? keep]) =>
    Stream.fromIterable(
      File('$_dir/$file')
          .readAsLinesSync()
          .where((l) => l.trim().isNotEmpty && (keep?.call(l) ?? true)),
    );

List<Map<String, dynamic>> _ownDefinitions() {
  final file = File('$_dir/$_ownFile');
  if (!file.existsSync()) return const [];
  return [
    for (final l in file.readAsLinesSync())
      if (l.trim().isNotEmpty) jsonDecode(l) as Map<String, dynamic>,
  ];
}

void main() {
  late FhirAntDb db;

  setUpAll(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await loadSpecLines(db, _lines('profiles-types.ndjson'), 'types');
    await loadSpecLines(
      db,
      _lines(
        'profiles-resources.ndjson',
        (l) =>
            l.contains(
              '"url":"http://hl7.org/fhir/StructureDefinition/Subscription"',
            ) ||
            l.contains(
              '"url":"http://hl7.org/fhir/StructureDefinition/Patient"',
            ),
      ),
      'resources',
    );
    await loadSpecLines(db, _lines('valuesets.ndjson'), 'valuesets');
    if (File('$_dir/$_ownFile').existsSync()) {
      await loadSpecLines(db, _lines(_ownFile), _ownFile);
    }
  });

  tearDownAll(() => db.close());

  /// The error issues `$validate` reports for [resource].
  Future<List<String>> errors(Map<String, dynamic> resource) async {
    final type = resource['resourceType'] as String;
    final response = await validateHandler(
      Request(
        'POST',
        Uri.parse('http://localhost/$type/\$validate'),
        body: jsonEncode(resource),
        headers: {'content-type': 'application/fhir+json'},
      ),
      db,
      type,
    );
    expect(response.statusCode, 200);
    final outcome =
        jsonDecode(await response.readAsString()) as Map<String, dynamic>;
    return [
      for (final issue in (outcome['issue'] as List? ?? const [])
          .cast<Map<String, dynamic>>())
        if (issue['severity'] == 'error' || issue['severity'] == 'fatal')
          '${issue['diagnostics']}',
    ];
  }

  Map<String, dynamic> subscription(List<Map<String, dynamic>> extensions) => {
        'resourceType': 'Subscription',
        'status': 'active',
        'reason': 'Tell the ward when a potassium result is saved',
        'criteria': 'Observation?code=http://loinc.org|2823-3',
        'channel': {
          'type': 'rest-hook',
          'endpoint': 'https://example.org/hook',
        },
        if (extensions.isNotEmpty) 'extension': extensions,
      };

  final failures = {
    'url': SubscriptionService.failureCountExtensionUrl,
    'valueInteger': 3,
  };
  final compartment = {
    'url': SubscriptionService.compartmentExtensionUrl,
    'valueReference': {'reference': 'Patient/p1'},
  };

  test('the two extension urls are under fhirant\'s own canonical base', () {
    expect(SubscriptionService.failureCountExtensionUrl, startsWith(_ownBase));
    expect(SubscriptionService.compartmentExtensionUrl, startsWith(_ownBase));
  });

  test('the shipped file defines exactly the extensions fhirant writes', () {
    final definitions = _ownDefinitions();
    expect(
      {for (final d in definitions) d['url']},
      {
        SubscriptionService.failureCountExtensionUrl,
        SubscriptionService.compartmentExtensionUrl,
        localSavedAtUrl,
        localSavedByUrl,
        localSentCopyUrl,
        localClockAheadUrl,
      },
    );
    for (final d in definitions) {
      expect(d['resourceType'], 'StructureDefinition');
      expect(d['type'], 'Extension');
      expect(d['fhirVersion'], '4.3.0');
      expect(d['context'], [
        {
          'type': 'element',
          'expression': '${d['url']}'.startsWith(localSaveExtensionBase)
              ? 'Meta'
              : 'Subscription',
        },
      ]);
    }
  });

  test('the server\'s directory load stores both definitions', () async {
    // The CLI and the container load every .ndjson in the folder
    // (loadSpecResources); here a folder holding only this file.
    final dir = Directory.systemTemp.createTempSync('own_ext_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final spec = Directory('${dir.path}/fhir_spec')..createSync();
    File('$_dir/$_ownFile').copySync('${spec.path}/$_ownFile');
    final store = FhirAntDb(NativeDatabase.memory());
    addTearDown(store.close);
    await store.initialize();
    await loadSpecResources(store, spec.path);
    for (final d in _ownDefinitions()) {
      expect(
        await store.getResource(
          fhir.R4ResourceType.StructureDefinition,
          d['id'] as String,
        ),
        isNotNull,
        reason: '${d['url']}',
      );
    }
  });

  test('a Subscription with no extension validates clean (control)', () async {
    expect(await errors(subscription(const [])), isEmpty);
  });

  test('the count of failed deliveries validates clean', () async {
    expect(await errors(subscription([failures])), isEmpty);
  });

  test('the patient compartment validates clean', () async {
    expect(await errors(subscription([compartment])), isEmpty);
  });

  test('both together validate clean', () async {
    expect(await errors(subscription([failures, compartment])), isEmpty);
  });

  test('an extension nobody defined is still an error (control)', () async {
    expect(
      await errors(
        subscription([
          {'url': '${_ownBase}no-such-extension', 'valueInteger': 1},
        ]),
      ),
      contains(contains('could not be found')),
    );
  });

  test('the failure count as text is an error', () async {
    expect(
      await errors(
        subscription([
          {
            'url': SubscriptionService.failureCountExtensionUrl,
            'valueString': 'three',
          },
        ]),
      ),
      contains(
          contains('allows for the types [integer] but found type string')),
    );
  });

  // R4B defining-extensions.html, "Maximum Cardinality" (read 2026-12-16):
  // "If the Extension maximum cardinality is 1, then the extension is only
  // allowed once on any element on which it appears." fhir_validation
  // applies it from 0.13.29 (fhir-fli/fhir_validation#35); HL7's
  // validator_cli 7.0.2 and 7.0.10 do not (tool/own_extensions_2026-12-16/
  // hl7/out/hl7-wrong-failures-twice.txt). fhirant itself never writes a
  // second copy: _withFailureCount and _withCompartment remove any first.
  test('the count twice on one Subscription is an error', () async {
    expect(
      await errors(subscription([failures, failures])),
      contains(
        contains(
          'extension:${SubscriptionService.failureCountExtensionUrl}: '
          'max allowed = 1, but found 2',
        ),
      ),
    );
  });

  test('the count on a Patient is an error: its context is Subscription',
      () async {
    expect(
      await errors({
        'resourceType': 'Patient',
        'extension': [failures],
      }),
      contains(contains('is not allowed to be used at this point')),
    );
  });

  group('when and by whom a version was first saved', () {
    Map<String, dynamic> patient(List<Map<String, dynamic>> ext) => {
          'resourceType': 'Patient',
          'meta': {'extension': ext},
        };
    final at = {
      'url': localSavedAtUrl,
      'valueInstant': '2026-12-19T10:05:00.000Z',
    };
    final by = {
      'url': localSavedByUrl,
      'valueUri': 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111',
    };

    test('both on a version\'s meta validate clean', () async {
      expect(await errors(patient([at, by])), isEmpty);
    });

    test('as the server writes them validate clean', () async {
      expect(
        await errors(
          withLocalSave(
            {'resourceType': 'Patient'},
            '2026-12-19T10:05:00.000Z',
            savedBy: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111',
          ),
        ),
        isEmpty,
      );
    });

    test('a copy as the server writes it validates clean', () async {
      expect(
        await errors(
          withLocalSave(
            {'resourceType': 'Patient'},
            '2026-12-19T10:05:00.000Z',
            savedBy: 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111',
            sentCopy: true,
          ),
        ),
        isEmpty,
      );
    });

    test('a copy mark that is not a boolean is an error', () async {
      expect(
        await errors(
          patient([
            at,
            {'url': localSentCopyUrl, 'valueString': 'yes'},
          ]),
        ),
        isNotEmpty,
      );
    });

    test('a time that is not an instant is an error', () async {
      expect(
        await errors(
          patient([
            {'url': localSavedAtUrl, 'valueString': 'yesterday'},
          ]),
        ),
        isNotEmpty,
      );
    });

    test('on the resource, not its meta, is an error: its context is Meta',
        () async {
      expect(
        await errors({
          'resourceType': 'Patient',
          'extension': [at],
        }),
        contains(contains('is not allowed to be used at this point')),
      );
    });
  });
}
