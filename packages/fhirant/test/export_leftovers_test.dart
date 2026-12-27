import 'dart:async';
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

    Directory('${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f600')
        .createSync(
      recursive: true,
    );
    File('${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f600/'
            'bundle.json')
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

  // file_picker 13.6.3 (android_file_picker 2.4.1, PickerPaths.kt
  // uniqueCachedFile, read 2026-12-27) names each pick's folder by a random
  // UUID; 8.3.7 named it by the clock's milliseconds.
  // Measured on a Pixel 7, 2026-12-27: getTemporaryDirectory() gave
  // /data/user/0/<app>/cache, and file_picker 13.6.3 returned the copy
  // under /data/data/<app>/cache, the same folder by another path
  // (PickerPaths.kt takes canonicalFile). The copy stayed.
  test("the picked file's copy is deleted when reached by another path", () {
    final real = Directory('${temp.path}/real')..createSync();
    final alias = Link('${temp.path}/alias')..createSync(real.path);
    final aliasTemp = Directory(alias.path);
    final pickDir = Directory(
      '${real.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f608',
    )..createSync(recursive: true);
    final picked = File('${pickDir.path}/backup.json')..writeAsStringSync('x');
    deletePickedCopy(aliasTemp, picked.path);
    expect(pickDir.existsSync(), isFalse);
  });

  test("the picked file's copy is deleted, nothing outside it", () {
    final pickDir = Directory(
      '${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f607',
    )..createSync(recursive: true);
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

  // android_file_picker 2.4.1 keeps a pick whose app Android killed while
  // the picker was open: it copies the file into file_picker/<uuid>/ when
  // the result reaches the new process and holds it for retrieveLostData
  // (LostDataStore.kt, FilePickerDelegate.kt; review of #226). Nothing
  // restores from such a pick, so its copy is deleted.
  group('a pick the app was killed during', () {
    test('is taken from the plugin and its copy deleted', () async {
      final copy = Directory(
        '${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f609',
      )..createSync(recursive: true);
      File('${copy.path}/bundle.json').writeAsStringSync('{}');
      var taken = 0;
      final removed = await discardLostPicks(temp, () async => taken++);
      expect(taken, 1);
      expect(removed, 1);
      expect(Directory('${temp.path}/file_picker').existsSync(), isFalse);
    });

    test('is left alone while a pick of ours is under way', () async {
      final copy = Directory(
        '${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f60a',
      )..createSync(recursive: true);
      pickUnderWay = true;
      addTearDown(() => pickUnderWay = false);
      var taken = 0;
      expect(await discardLostPicks(temp, () async => taken++), 0);
      expect(taken, 0);
      expect(copy.existsSync(), isTrue);
    });

    test('is left alone when a pick of ours began while the plugin answered',
        () async {
      final copy = Directory(
        '${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f60b',
      )..createSync(recursive: true);
      addTearDown(() => pickUnderWay = false);
      expect(
        await discardLostPicks(temp, () async => pickUnderWay = true),
        0,
      );
      expect(copy.existsSync(), isTrue);
    });

    test('deletes a copy the plugin finished while answering', () async {
      // retrieveLostData answers only after the lost copy is written
      // (LostDataStore.retrieve waits while restoring).
      final removed = await discardLostPicks(temp, () async {
        Directory(
          '${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f60c',
        ).createSync(recursive: true);
        File(
          '${temp.path}/file_picker/3f2b8c1e-9d4a-4e7b-a6f0-12c3d4e5f60c/b.json',
        ).writeAsStringSync('{}');
      });
      expect(removed, 1);
      expect(Directory('${temp.path}/file_picker').existsSync(), isFalse);
    });
  });

  group('guardPick', () {
    tearDown(() => pickUnderWay = false);

    test('a second pick while one is open does not run or clear the mark',
        () async {
      final first = Completer<void>();
      var runs = 0;
      final open = guardPick(() async {
        runs++;
        await first.future;
      });
      expect(pickUnderWay, isTrue);
      expect(await guardPick(() async => runs++), isFalse);
      expect(runs, 1);
      expect(pickUnderWay, isTrue);
      first.complete();
      expect(await open, isTrue);
      expect(pickUnderWay, isFalse);
    });

    test('a failed pick clears the mark', () async {
      await expectLater(
        guardPick(() async => throw StateError('picker')),
        throwsStateError,
      );
      expect(pickUnderWay, isFalse);
    });
  });
}
