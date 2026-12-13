// Coverage-guided fuzz target: one HTTP request through the whole server
// pipeline (every middleware, the router, the handlers and an in-memory
// store). Run it with tool/fuzz/run.sh, not `dart test`.
//
// The failure it looks for: a 5xx answer. The server answers 5xx on purpose
// only when its malware scanner is unreachable (503) or the disk is nearly
// full (507), and this server has neither a scanner nor a disk floor, so
// every 5xx here is an error the server did not handle.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:shelf/shelf.dart';

import '../integration/test_helpers.dart';

Handler? _handler;
late String _adminToken;
late FhirAntDb _db;
var _inputs = 0;

/// Every [_statsEvery] inputs, one line to the file FUZZ_STATS names (when
/// set): inputs, resident memory in MB, history rows, AuditEvents. The
/// store persists between inputs, so memory that rises with the rows is
/// the store growing; memory that rises without them is something else.
const _statsEvery = 5000;

/// A fresh server and store every [_restartEvery] inputs. Every request
/// writes an AuditEvent, and the in-memory store kept them all: 518,400 of
/// them after 870,000 inputs, when resident memory reached the 4 GB limit
/// and the run stopped (stats.tsv, 2026-12-12; memory rose with the rows,
/// from 1.8 GB). A restart drops the store and keeps the run going.
const _restartEvery = 100000;
final String? _statsPath = Platform.environment['FUZZ_STATS'];

Future<void> _stats() async {
  final path = _statsPath;
  if (path == null) return;
  final history = await _db.countSystemHistory();
  final audits = await _db.countAuditEventsAfter(0);
  File(path).writeAsStringSync(
    '$_inputs\t${ProcessInfo.currentRss >> 20}\t$history\t$audits\n',
    mode: FileMode.append,
    flush: true,
  );
}

/// No input may reach the network. A request can name a URL the server then
/// calls (a Subscription's rest-hook endpoint, an audit forwarding target,
/// a sync peer), and a fuzzer chooses those URLs at random.
class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      // The client is made (the server builds one at start); every
      // connection it would open fails.
      super.createHttpClient(context)
        ..connectionFactory = (uri, proxyHost, proxyPort) =>
            throw const SocketException('fuzzing: the network is off');
}

Future<void> _start() async {
  HttpOverrides.global = _Offline();
  IOOverrides.global = _NoSockets();
  final export = Directory(
    '${Directory.systemTemp.path}/fhirant-fuzz-export-$pid',
  )..createSync(recursive: true);
  final s = await createTestServer(
    exportDir: export.path,
    maxRequests: 1 << 30,
    authMaxRequests: 1 << 30,
  );
  _adminToken = await issueTestToken(
    s.db,
    username: 'fuzz-admin',
    role: 'admin',
    scopes: ['system/*.*'],
  );
  // Something to read, update, search, page through and delete.
  for (final json in <Map<String, dynamic>>[
    {
      'resourceType': 'Patient',
      'id': 'p1',
      'name': [
        {
          'family': 'Okello',
          'given': ['Grace'],
        },
      ],
      'birthDate': '1990-04-01',
    },
    {
      'resourceType': 'Observation',
      'id': 'o1',
      'status': 'final',
      'code': {
        'coding': [
          {'system': 'http://loinc.org', 'code': '8867-4'},
        ],
      },
      'subject': {'reference': 'Patient/p1'},
      'valueQuantity': {'value': 72, 'unit': '/min'},
    },
  ]) {
    await s.db.saveResource(fhir.Resource.fromJson(json));
  }
  _handler = s.handler;
  _db = s.db;
}

final class _NoSockets extends IOOverrides {
  @override
  Future<Socket> socketConnect(
    dynamic host,
    int port, {
    dynamic sourceAddress,
    int sourcePort = 0,
    Duration? timeout,
  }) {
    throw const SocketException('fuzzing: the network is off');
  }
}

/// One request, from "METHOD path\nname: value\n...\n\nbody". A request
/// carries the administrator's token unless its own lines name an
/// `authorization` header.
Future<void> fuzzTarget(Uint8List data) async {
  if (_handler == null) await _start();
  if (++_inputs % _statsEvery == 0) await _stats();
  if (_inputs % _restartEvery == 0) {
    await _db.close();
    await _start();
  }
  final split = _indexOf(data, const [10, 10]);
  final head = utf8.decode(
    split < 0 ? data : data.sublist(0, split),
    allowMalformed: true,
  );
  final body = split < 0 ? Uint8List(0) : data.sublist(split + 2);
  final lines = head.split('\n');
  final first = lines.first.split(' ');
  final method = first.first;
  // What an HTTP server would refuse before any handler ran.
  if (!RegExp(r'^[A-Z]{1,10}$').hasMatch(method)) return;
  final target = first.length > 1 ? first[1] : '/';
  final Uri uri;
  try {
    uri = Uri.parse(
      'http://localhost:8080${target.startsWith('/') ? '' : '/'}$target',
    );
  } on FormatException {
    return;
  }
  final headers = <String, String>{
    'x-forwarded-for': '127.0.0.1',
    'authorization': 'Bearer $_adminToken',
  };
  for (final line in lines.skip(1)) {
    final colon = line.indexOf(':');
    if (colon <= 0) continue;
    final name = line.substring(0, colon).trim().toLowerCase();
    final value = line.substring(colon + 1).trim();
    if (!RegExp(r"^[!#$%&'*+.^_`|~0-9a-z-]+$").hasMatch(name)) continue;
    if (value.codeUnits.any((c) => c < 0x20 && c != 9 || c == 0x7f)) {
      continue;
    }
    headers[name] = value;
  }
  // The body as a stream, as shelf_io passes it: a String body makes shelf
  // parse Content-Type at once, which shelf_io never does.
  final Request request;
  try {
    request = Request(
      method,
      uri,
      headers: headers,
      body: Stream<List<int>>.value(body),
    );
    // As shelf_io does (shelf_io.dart, handleRequest).
    // ignore: avoid_catching_errors
  } on ArgumentError catch (e) {
    // shelf refuses the method or URL (a fragment, bytes that are not
    // UTF-8), and shelf_io answers 400 before the server sees it. Any
    // other refusal shelf_io answers 500, so it stays a failure here.
    if (e.name == 'method' || e.name == 'requestedUri') return;
    rethrow;
  }
  final response = await _handler!(request);
  final text = await response.readAsString().catchError((_) => '');
  if (response.statusCode >= 500) {
    throw StateError(
      '${response.statusCode} for $method $uri: '
      '${text.length > 400 ? text.substring(0, 400) : text}',
    );
  }
}

int _indexOf(List<int> data, List<int> needle) {
  for (var i = 0; i + needle.length <= data.length; i++) {
    var match = true;
    for (var j = 0; j < needle.length; j++) {
      if (data[i + j] != needle[j]) {
        match = false;
        break;
      }
    }
    if (match) return i;
  }
  return -1;
}
