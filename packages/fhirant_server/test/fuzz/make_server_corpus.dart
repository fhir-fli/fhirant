// Writes the starting inputs for server_request_fuzz.dart into the folder
// named as the first argument, one file per request:
//
//   dart run test/fuzz/make_server_corpus.dart <dir>
//
// - one request per registered route, read from lib/src/fhirant_server.dart
//   the way every_route_is_guarded_test.dart reads them, with each
//   placeholder filled with something that exists (Patient p1, Observation
//   o1), and a body where the method takes one;
// - a create and an update of each resource in seed_resources.ndjson (the
//   smallest published R4B example of each resource type; see
//   tool/fuzz/pick_seed_resources.py);
// - a transaction Bundle, a JSON Patch and a few searches.
//
// It prints how many routes it read and how many files it wrote, and fails
// when it reads fewer routes than the 103 registered on 2026-12-12: a
// shorter list means the pattern stopped matching the registrations.
import 'dart:convert';
import 'dart:io';

const _minRoutes = 103;

void main(List<String> args) {
  if (args.length != 1) {
    stderr.writeln('usage: make_server_corpus.dart <dir>');
    exit(64);
  }
  final out = Directory(args.single)..createSync(recursive: true);
  var n = 0;
  void write(String method, String path, {Object? json, String? text}) {
    final body = json != null ? jsonEncode(json) : text;
    final head = '$method $path\n'
        '${body == null ? '' : 'content-type: application/fhir+json\n'}';
    File('${out.path}/seed-${(n++).toString().padLeft(4, '0')}')
        .writeAsStringSync('$head\n${body ?? ''}');
  }

  final patient = {
    'resourceType': 'Patient',
    'id': 'p1',
    'name': [
      {
        'family': 'Okello',
        'given': ['Grace'],
      },
    ],
  };
  final parameters = {
    'resourceType': 'Parameters',
    'parameter': [
      {'name': 'url', 'valueUri': 'http://hl7.org/fhir/ValueSet/gender'},
      {'name': 'code', 'valueCode': 'male'},
      {'name': 'expression', 'valueString': 'Patient.name.given'},
      {'name': 'resource', 'resource': patient},
    ],
  };

  final source = File('lib/src/fhirant_server.dart').readAsStringSync();
  final routes = RegExp(
    r"\.\.(get|post|put|delete|patch|all|head|mount|add)\(\s*r?'([^']+)'",
    dotAll: true,
  ).allMatches(source).map(
        (m) => (verb: m.group(1)!.toUpperCase(), path: m.group(2)!),
      );
  var routeCount = 0;
  for (final route in routes) {
    routeCount++;
    final path = route.path
        .replaceAll('<resourceType>', 'Patient')
        .replaceAll('<compartmentType>', 'Patient')
        .replaceAll('<compartmentId>', 'p1')
        .replaceAll('<groupId>', 'g1')
        .replaceAll('<jobId>', 'j1')
        .replaceAll('<fileName>', 'Patient.ndjson')
        .replaceAll('<userId>', '1')
        .replaceAll('<clientId>', 'c1')
        .replaceAll('<vid>', '1')
        .replaceAll('<id>', 'p1');
    final verbs = route.verb == 'ALL' ? ['GET', 'POST'] : [route.verb];
    for (final verb in verbs) {
      if (verb == 'PATCH') {
        write(
          verb,
          path,
          text: jsonEncode([
            {'op': 'replace', 'path': '/name/0/family', 'value': 'Atim'},
          ]),
        );
      } else if (verb == 'POST' || verb == 'PUT') {
        write(verb, path, json: path.contains(r'$') ? parameters : patient);
      } else {
        write(verb, path);
      }
    }
  }
  if (routeCount < _minRoutes) {
    stderr.writeln('read $routeCount routes, expected at least $_minRoutes');
    exit(1);
  }

  final examples = File('test/fuzz/seed_resources.ndjson')
      .readAsLinesSync()
      .where((l) => l.isNotEmpty)
      .map((l) => jsonDecode(l) as Map<String, dynamic>)
      .toList()
    // Binary's smallest published example is 35 kB; this one is not.
    ..add({
      'resourceType': 'Binary',
      'id': 'b1',
      'contentType': 'text/plain',
      'data': 'aGVsbG8=',
    });
  for (final r in examples) {
    final type = r['resourceType'] as String;
    write('POST', '/$type', json: r);
    write(
      'PUT',
      '/$type/${r['id'] ?? 'x1'}',
      json: {...r, 'id': r['id'] ?? 'x1'},
    );
  }

  write(
    'POST',
    '/',
    json: {
      'resourceType': 'Bundle',
      'type': 'transaction',
      'entry': [
        {
          'fullUrl': 'urn:uuid:7f0e8b6a-1a8c-4a1e-9d55-8b1f0f0e0a01',
          'resource': {'resourceType': 'Patient', 'active': true},
          'request': {'method': 'POST', 'url': 'Patient'},
        },
        {
          'resource': {
            'resourceType': 'Observation',
            'status': 'final',
            'code': {'text': 'pulse'},
            'subject': {
              'reference': 'urn:uuid:7f0e8b6a-1a8c-4a1e-9d55-8b1f0f0e0a01',
            },
          },
          'request': {'method': 'POST', 'url': 'Observation'},
        },
        {
          'request': {'method': 'GET', 'url': 'Patient?name=Okello'},
        },
      ],
    },
  );
  for (final q in [
    '/Patient?name=Okello&_count=1&_sort=-birthdate',
    '/Observation?subject=Patient/p1&_include=Observation:subject',
    '/Observation?code=http://loinc.org|8867-4&value-quantity=gt70',
    '/Patient?_has:Observation:subject:code=8867-4',
    '/Patient?birthdate=ge1990-01-01&_summary=count',
    '/Patient?_filter=name eq "Okello"',
    '/Patient?_elements=name&_total=accurate',
  ]) {
    write('GET', q);
  }
  stdout.writeln('read $routeCount routes, wrote $n files to ${out.path}');
}
