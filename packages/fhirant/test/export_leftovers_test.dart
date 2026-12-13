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

    Directory('${temp.path}/file_picker/1765600000000').createSync(
      recursive: true,
    );
    File('${temp.path}/file_picker/1765600000000/bundle.json')
        .writeAsStringSync('{"resourceType":"Bundle"}');

    expect(await deleteLeftoverExports(temp), 3);
    expect(Directory('${temp.path}/file_picker').existsSync(), isFalse);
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

  group('exportAndShare deletes the export', () {
    Iterable<String> exports() => temp
        .listSync()
        .map((e) => e.uri.pathSegments.where((p) => p.isNotEmpty).last)
        .where((n) => n.startsWith(exportFilePrefix));

    test('after the share', () async {
      String? shared;
      await exportAndShare(
        temp: temp,
        stamp: 's1',
        create: (path) async => File(path).writeAsStringSync('db'),
        share: (path) async {
          expect(File(path).readAsStringSync(), 'db');
          shared = path;
        },
      );
      expect(shared, isNotNull);
      expect(exports(), isEmpty);
    });

    test('after a share that failed', () async {
      await expectLater(
        exportAndShare(
          temp: temp,
          stamp: 's2',
          create: (path) async => File(path).writeAsStringSync('db'),
          share: (_) async => throw StateError('no share sheet'),
        ),
        throwsStateError,
      );
      expect(exports(), isEmpty);
    });

    test('after an export cut short, with its side files', () async {
      var shared = false;
      await expectLater(
        exportAndShare(
          temp: temp,
          stamp: 's3',
          create: (path) async {
            File(path).writeAsStringSync('half');
            File('$path-journal').writeAsStringSync('j');
            throw const FileSystemException('No space left on device');
          },
          share: (_) async => shared = true,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(shared, isFalse);
      expect(exports(), isEmpty);
    });
  });

  test("share_plus's copy goes after the grace period", () async {
    Directory('${temp.path}/share_plus').createSync();
    final copy = File('${temp.path}/share_plus/${exportFilePrefix}a.sqlite')
      ..writeAsStringSync('x');
    deleteShareCopiesLater(temp, grace: const Duration(milliseconds: 300));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(copy.existsSync(), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(copy.existsSync(), isFalse);
  });

  test('a second share restarts the grace period', () async {
    Directory('${temp.path}/share_plus').createSync();
    deleteShareCopiesLater(temp, grace: const Duration(milliseconds: 300));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    // The second share: share_plus has replaced the folder's contents.
    final second = File('${temp.path}/share_plus/${exportFilePrefix}b.sqlite')
      ..writeAsStringSync('x');
    deleteShareCopiesLater(temp, grace: const Duration(milliseconds: 300));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(second.existsSync(), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(second.existsSync(), isFalse);
  });

  test("the picked file's copy is deleted, nothing outside it", () {
    final pickDir = Directory('${temp.path}/file_picker/1765600000001')
      ..createSync(recursive: true);
    final picked = File('${pickDir.path}/backup.sqlite')
      ..writeAsStringSync('x');
    final elsewhere = File('${temp.path}/mine.sqlite')..writeAsStringSync('k');
    deletePickedCopy(temp, picked.path);
    expect(pickDir.existsSync(), isFalse);
    deletePickedCopy(temp, elsewhere.path);
    expect(elsewhere.existsSync(), isTrue);
    // Never outside the folder file_picker made.
    Directory('${temp.path}/file_picker').createSync();
    deletePickedCopy(temp, '${temp.path}/file_picker/../mine.sqlite');
    deletePickedCopy(temp, '${temp.path}/file_picker/./x');
    expect(elsewhere.existsSync(), isTrue);
    expect(Directory('${temp.path}/file_picker').existsSync(), isTrue);
  });
}
