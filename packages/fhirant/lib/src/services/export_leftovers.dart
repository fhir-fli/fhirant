import 'dart:io';

/// The name the phone's export is written under, in the temporary folder.
const exportFilePrefix = 'fhirant-backup-';

/// Deletes the export files left in [temp], the app's temporary folder
/// (`getTemporaryDirectory()`, the cache folder on Android), and returns how
/// many it removed.
///
/// HIPAA risk R10 (hipaa-program 02-risk-analysis.md): the export was left
/// there after sharing. The export screen deletes its own file once the
/// share sheet returns; two copies can still remain, and this removes them
/// when the app next starts:
/// - an export interrupted before that (the app killed mid-share), and
/// - share_plus's copy. On Android share_plus 10.1.4 copies every shared
///   file into `<cache>/share_plus/` and hands the receiving app that copy
///   (Share.kt, copyToShareCacheFolder, read 2026-12-12). The receiver may
///   still be reading it after the share sheet returns, so it is not
///   deleted then; share_plus itself clears the folder only at the next
///   share.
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
  final shareCopies = Directory('${temp.path}/share_plus');
  if (shareCopies.existsSync()) {
    for (final entry in shareCopies.listSync()) {
      if (entry is File) {
        entry.deleteSync();
        removed++;
      }
    }
  }
  return removed;
}
