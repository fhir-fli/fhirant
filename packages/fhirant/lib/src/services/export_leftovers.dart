import 'dart:async';
import 'dart:io';

/// The name the phone's export is written under, in the temporary folder.
const exportFilePrefix = 'fhirant-backup-';

/// How long share_plus's copy of an export is left for the app it was
/// shared to. That app may read the copy after the share sheet returns
/// (an email app reads an attachment when the message is sent). An hour
/// is a choice, not a measurement.
const shareCopyGrace = Duration(hours: 1);

/// Deletes the backup copies left in [temp], the app's temporary folder
/// (`getTemporaryDirectory()`, the cache folder on Android), and returns how
/// many files it removed. Run at every start.
///
/// HIPAA risk R10 (hipaa-program 02-risk-analysis.md): the export was left
/// there after sharing. Three copies can outlive their use:
/// - our export, interrupted before [exportAndShare] deleted it (the app
///   killed mid-share);
/// - share_plus's copy. On Android share_plus 13.3.1 copies every shared
///   file into `<cache>/share_plus/` and hands the receiving app that copy
///   (Share.kt, copyToShareCacheFolder; read for 10.1.4 on 2026-12-12 and
///   unchanged in 13.3.1, read 2026-12-27), and clears the folder only at
///   the next share. [deleteShareCopiesLater] removes it
///   [shareCopyGrace] after the share while the app runs;
/// - file_picker's copy of a file picked for a restore. On Android
///   file_picker 13.6.3 copies every pick into
///   `<cache>/file_picker/<random UUID>/<name>` (android_file_picker
///   2.4.1, PickerPaths.kt uniqueCachedFile, read 2026-12-27; 8.3.7 named
///   the folder by the clock's milliseconds) and never deletes it itself;
///   a plain Bundle refused for not being encrypted stayed there,
///   unencrypted (review of PR #175). [deletePickedCopy] removes it after
///   the restore.
Future<int> deleteLeftoverExports(Directory temp) async {
  var removed = 0;
  if (!temp.existsSync()) return 0;
  for (final entry in temp.listSync()) {
    if (entry is File &&
        entry.uri.pathSegments.last.startsWith(exportFilePrefix)) {
      entry.deleteSync();
      removed++;
    }
  }
  removed += deleteShareCopies(temp);
  final picked = Directory('${temp.path}/file_picker');
  if (picked.existsSync()) {
    removed += picked.listSync(recursive: true).whereType<File>().length;
    picked.deleteSync(recursive: true);
  }
  return removed;
}

/// Deletes the files in share_plus's copy folder under [temp]; returns
/// how many.
int deleteShareCopies(Directory temp) {
  var removed = 0;
  final shareCopies = Directory('${temp.path}/share_plus');
  if (!shareCopies.existsSync()) return 0;
  for (final entry in shareCopies.listSync()) {
    if (entry is File) {
      entry.deleteSync();
      removed++;
    }
  }
  return removed;
}

Timer? _pendingShareCleanup;

/// Deletes share_plus's copies [grace] from now. The app runs as a
/// foreground service and may not restart for days, so waiting for the
/// next start ([deleteLeftoverExports]) left a copy of the whole store in
/// the cache all that time (review of PR #175).
///
/// One timer at a time: a new share replaces the pending one. share_plus
/// 13.3.1 clears its folder at every share (Share.kt,
/// clearShareCacheFolder, from prepareShareIntent), so the earlier copy is
/// gone already, and the earlier timer would have deleted the new copy
/// before its own grace was up (review of PR #175).
Timer deleteShareCopiesLater(
  Directory temp, {
  Duration grace = shareCopyGrace,
}) {
  _pendingShareCleanup?.cancel();
  return _pendingShareCleanup = Timer(grace, () {
    _pendingShareCleanup = null;
    try {
      deleteShareCopies(temp);
    } on FileSystemException {
      // Tried again at the next start.
    }
  });
}

/// Deletes file_picker's copy of a picked file: the `<random UUID>`
/// folder it made under `[temp]/file_picker/`. A [path] outside that
/// folder (a platform that hands back the original file) is left alone.
void deletePickedCopy(Directory temp, String path) {
  // The same folder by either path: file_picker 13.6.3 returns its copy's
  // canonical path (PickerPaths.kt, canonicalFile), and on a Pixel 7
  // (2026-12-27) that was /data/data/<app>/cache while
  // getTemporaryDirectory() gave /data/user/0/<app>/cache; the copy stayed.
  final roots = {
    temp.path,
    if (temp.existsSync()) temp.resolveSymbolicLinksSync(),
  };
  for (final base in roots) {
    final root = '$base/file_picker/';
    if (!path.startsWith(root)) continue;
    final first = path.substring(root.length).split('/').first;
    // file_picker 13.6.3 names the folder by UUID.randomUUID()
    // (PickerPaths.kt): hex digits and dashes only. Anything else, `..`
    // included, would reach outside the folder it made (review of PR
    // #175). The check for 8.3.7's digit-only names left 13.6.3's copy in
    // place (export_leftovers_test, 2026-12-27).
    if (!_uuid.hasMatch(first)) return;
    final dir = Directory('$root$first');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    return;
  }
}

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// Whether a restore pick of ours is under way, from opening the picker
/// to deleting its copy ([deletePickedCopy]). [discardLostPicks] leaves
/// the picker's folder alone meanwhile.
bool pickUnderWay = false;

/// Runs [pick] with [pickUnderWay] set, and returns whether it ran. A
/// second pick while one is open does not run: the plugin refuses it
/// (`already_active`, android_file_picker FileUtils.kt), and its clean-up
/// would clear the mark while the first picker is still open, letting
/// [discardLostPicks] delete the first pick's copy (review of #226).
Future<bool> guardPick(Future<void> Function() pick) async {
  if (pickUnderWay) return false;
  pickUnderWay = true;
  try {
    await pick();
  } finally {
    pickUnderWay = false;
  }
  return true;
}

/// Takes a pick the app was killed during from file_picker with
/// [takeLost] and deletes the picker's copies under [temp]; returns how
/// many files went. Does nothing while [pickUnderWay].
///
/// android_file_picker 2.4.1 (file_picker 13.6.3) keeps such a pick: it
/// stores each request before the picker opens, and when the result
/// reaches a new process it copies the file into `file_picker/<uuid>/`
/// and holds it until `retrieveLostData` is called (LostDataStore.kt,
/// FilePickerDelegate.kt, read 2026-12-27). file_picker 8.3.7 dropped the
/// result. Nothing restores from it, the passphrase dialog having gone
/// with the old process, so a refused plain Bundle stayed in the cache
/// (review of #226). Run at start and each time the app comes back, as
/// the result can arrive after the start-up sweep.
Future<int> discardLostPicks(
  Directory temp,
  Future<void> Function() takeLost,
) async {
  if (pickUnderWay) return 0;
  await takeLost();
  // A pick may have begun while the plugin answered.
  if (pickUnderWay) return 0;
  final picked = Directory('${temp.path}/file_picker');
  if (!picked.existsSync()) return 0;
  final removed = picked.listSync(recursive: true).whereType<File>().length;
  picked.deleteSync(recursive: true);
  return removed;
}

/// Writes an export to a new file in [temp] with [create], hands it to
/// [share], and deletes it whatever happens: after the share, after a
/// failed share, and after [create] failed partway with part of a file
/// written. The path is fixed before [create] runs so that last case can
/// be cleaned; when [create] threw, there was no file to delete by
/// reference (review of PR #175).
Future<void> exportAndShare({
  required Directory temp,
  required String stamp,
  required Future<void> Function(String path) create,
  required Future<void> Function(String path) share,
}) async {
  final path = '${temp.path}/$exportFilePrefix$stamp.sqlite';
  try {
    await create(path);
    await share(path);
  } finally {
    // With SQLite's side files, which a write cut short can leave.
    for (final suffix in const ['', '-journal', '-wal', '-shm']) {
      final file = File('$path$suffix');
      if (file.existsSync()) file.deleteSync();
    }
  }
}
