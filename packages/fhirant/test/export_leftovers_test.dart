import 'dart:io';

import 'package:fhirant/src/services/export_leftovers.dart';
import 'package:flutter_test/flutter_test.dart';

/// HIPAA risk R10: no export is left in the temporary folder.
void main() {
  late Directory temp;
  setUp(() => temp = Directory.systemTemp.createTempSync('fhirant_leftovers_'));
  tearDown(() => temp.deleteSync(recursive: true));

  test('removes our exports and share_plus copies, nothing else', () async {
    File('${temp.path}/${exportFilePrefix}2026-12-12T10-00-00.sqlite')
        .writeAsStringSync('x');
    File('${temp.path}/unrelated.txt').writeAsStringSync('keep');
    Directory('${temp.path}/share_plus').createSync();
    File('${temp.path}/share_plus/${exportFilePrefix}a.sqlite')
        .writeAsStringSync('x');
    Directory('${temp.path}/other').createSync();
    File('${temp.path}/other/${exportFilePrefix}b.sqlite')
        .writeAsStringSync('keep');

    expect(await deleteLeftoverExports(temp), 2);
    final left = temp
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.substring(temp.path.length))
        .toSet();
    expect(left, {'/unrelated.txt', '/other/${exportFilePrefix}b.sqlite'});
  });

  test('a missing folder is nothing to do', () async {
    expect(await deleteLeftoverExports(Directory('${temp.path}/none')), 0);
  });
}
