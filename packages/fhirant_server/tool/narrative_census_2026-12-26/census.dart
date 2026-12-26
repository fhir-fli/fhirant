// Every narrative (Narrative.div) and every XHTML file (application/xhtml
// or application/xhtml+xml) in
// the published examples on disk, put to the rules fhirant now applies on
// save (lib/src/utils/safe_xhtml.dart): how many would be refused, and why.
//
// dart run tool/narrative_census_2026-12-26/census.dart OUT.tsv DIR...
// Each directory is walked for *.json. One row per
// refusal, written and flushed as found; the totals last.
import 'dart:convert';
import 'dart:io';

import 'package:fhirant_server/src/utils/safe_xhtml.dart';

Future<void> main(List<String> args) async {
  final out = File(args.first).openWrite()..writeln('source\twhere\tproblem');
  var narratives = 0;
  var files = 0;
  var refusedN = 0;
  var refusedF = 0;
  var docs = 0;
  final reasons = <String, int>{};

  void walk(String source, Object? node, String path) {
    if (node is Map) {
      final div = node['div'];
      if (div is String && node.containsKey('status')) {
        narratives++;
        final p = xhtmlProblem(div, narrative: true);
        if (p != null) {
          refusedN++;
          reasons.update(
            'narrative: ${_kind(p)}',
            (n) => n + 1,
            ifAbsent: () => 1,
          );
          out.writeln('$source\t$path\t${p.replaceAll('\t', ' ')}');
        }
      }
      final type = node['contentType'];
      final data = node['data'];
      if (type is String &&
          type.toLowerCase().startsWith('application/xhtml') &&
          data is String) {
        files++;
        String? p;
        try {
          p = xhtmlProblem(utf8.decode(base64.decode(data)));
        } on FormatException catch (e) {
          p = 'not base64 UTF-8: ${e.message}';
        }
        if (p != null) {
          refusedF++;
          reasons.update('file: ${_kind(p)}', (n) => n + 1, ifAbsent: () => 1);
          out.writeln('$source\t$path\t${p.replaceAll('\t', ' ')}');
        }
      }
      for (final e in node.entries) {
        walk(source, e.value, '$path.${e.key}');
      }
    } else if (node is List) {
      for (var i = 0; i < node.length; i++) {
        walk(source, node[i], '$path[$i]');
      }
    }
  }

  void read(String source, List<int> bytes) {
    docs++;
    try {
      walk(source, jsonDecode(utf8.decode(bytes)), r'$');
    } on FormatException {
      // Not JSON: skipped.
    }
  }

  for (final arg in args.skip(1)) {
    for (final f in Directory(arg).listSync(recursive: true)) {
      if (f is File && f.path.endsWith('.json')) {
        read(f.path, f.readAsBytesSync());
        await out.flush();
      }
    }
    await out.flush();
  }
  out
    ..writeln('# documents\t$docs')
    ..writeln('# narratives\t$narratives\trefused\t$refusedN')
    ..writeln('# xhtml files\t$files\trefused\t$refusedF');
  for (final e in reasons.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value))) {
    out.writeln('# ${e.key}\t${e.value}');
  }
  await out.close();
}

/// A problem with its specifics cut, to count kinds.
String _kind(String p) => p
    .replaceAll(RegExp('"[^"]*"'), '"…"')
    .replaceAll(RegExp('<[^>]*>'), '<…>')
    .replaceAll(RegExp(r':.*$'), '');
