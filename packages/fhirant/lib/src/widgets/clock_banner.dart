import 'dart:async';

import 'package:fhirant/src/state/server_state.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show ClockCheck, clockCheck, clockIsOff;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

/// The channel MainActivity.kt answers `openDateSettings` on.
const settingsChannel = MethodChannel('dev.fhirfli.fhirant/settings');

/// Opens the phone's date and time settings (Android
/// `Settings.ACTION_DATE_SETTINGS`), as CommCare's "Correct Time" button
/// does (commcare-android SettingsHelper.launchDateSettings, read
/// 2026-12-23).
Future<void> openDateSettings() =>
    settingsChannel.invokeMethod<void>('openDateSettings');

/// Tells whoever looks at the dashboard that this server's clock is off,
/// and opens the setting that fixes it. A Material 3 banner ("a prominent
/// message and related optional actions"), in the page, never over it:
/// nothing else on the screen is blocked, and it stays while the clock is
/// off. Grey 2026-12-20: the main server warns someone its clock is off.
///
/// Off is more than [clockOffLimit] from the level above's clock, or from
/// the middle of the phones' that signed in in the last hour
/// (`clockCheck`). Checked when shown and every [every].
class ClockBanner extends StatefulWidget {
  /// A banner over [check] (the store's, by default) that opens
  /// [openSettings].
  const ClockBanner({
    super.key,
    this.check,
    this.openSettings = openDateSettings,
    this.every = const Duration(minutes: 1),
  });

  /// What is known of this clock; the server store's by default.
  final Future<ClockCheck?> Function()? check;

  /// Opens the date and time settings.
  final Future<void> Function() openSettings;

  /// How often the clock is checked again while shown.
  final Duration every;

  @override
  State<ClockBanner> createState() => _ClockBannerState();
}

class _ClockBannerState extends State<ClockBanner> {
  ClockCheck? _check;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(widget.every, (_) => _refresh());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    ClockCheck? check;
    try {
      check = await (widget.check ??
          () => clockCheck(context.read<ServerState>().db))();
    } on Object {
      // No store open yet: nothing is known of the clock.
      check = null;
    }
    if (mounted) setState(() => _check = check);
  }

  @override
  Widget build(BuildContext context) {
    final check = _check;
    if (check == null || !clockIsOff(check)) return const SizedBox.shrink();
    final ahead = check.othersAhead;
    final minutes = (ahead.abs().inSeconds / 60).round();
    final by = '$minutes minute${minutes == 1 ? '' : 's'}';
    final behind = !ahead.isNegative;
    final against = check.fromServer
        ? 'the cloud server'
        : '${check.phones} phones that signed in';
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: MaterialBanner(
        backgroundColor: scheme.errorContainer,
        // Below the message: beside it, a 320-wide phone overflowed.
        forceActionsBelow: true,
        leading: Icon(Icons.schedule, color: scheme.onErrorContainer),
        content: Text(
          "This server's clock is $by ${behind ? 'behind' : 'ahead'}, "
          'against $against. Until it is set right, phones may be refused '
          'when they sign in, and saves here are dated wrong.',
          style: TextStyle(color: scheme.onErrorContainer),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              try {
                await widget.openSettings();
              } on PlatformException {
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'This phone has no date screen to open. Set the time '
                      'in Settings, under System, Date & time.',
                    ),
                  ),
                );
              }
              await _refresh();
            },
            child: const Text('Set date and time'),
          ),
        ],
      ),
    );
  }
}
