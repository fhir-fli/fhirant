import 'dart:io';

import 'package:android_file_picker/android_file_picker.dart';
import 'package:fhirant/src/services/export_leftovers.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';

/// Deletes the copy of a restore pick the app was killed during
/// ([discardLostPicks], HIPAA risk R10). Run at start and each time the
/// app comes back to the screen.
Future<void> discardLostPicksNow() async {
  if (!Platform.isAndroid) return;
  try {
    final removed = await discardLostPicks(
      await getTemporaryDirectory(),
      () async {
        if (FilePickerPlatform.instance case final FilePickerAndroid android) {
          await android.retrieveLostData();
        }
      },
    );
    if (removed > 0) {
      FhirantLogging()
          .logInfo('Deleted $removed file(s) of an interrupted restore pick');
    }
  } catch (e, stackTrace) {
    FhirantLogging().logError(
      'Could not delete an interrupted restore pick',
      e,
      stackTrace,
    );
  }
}
