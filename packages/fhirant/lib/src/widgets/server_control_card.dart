import 'dart:async';
import 'dart:io';

import 'package:fhirant/src/state/server_state.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant/src/widgets/admin_setup_dialog.dart';
import 'package:fhirant/src/widgets/keep_running_dialog.dart';
import 'package:fhirant_server/fhirant_server.dart' show AdminProvisioning;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class ServerControlCard extends StatefulWidget {
  const ServerControlCard({super.key});

  @override
  State<ServerControlCard> createState() => _ServerControlCardState();
}

class _ServerControlCardState extends State<ServerControlCard> {
  late TextEditingController _portController;

  @override
  void initState() {
    super.initState();
    _portController = TextEditingController(
      text: context.read<ServerState>().port.toString(),
    );
  }

  @override
  void dispose() {
    _portController.dispose();
    super.dispose();
  }

  /// Handles the Experimentation/Secure switch. Switching to Secure requires
  /// an active ADMIN account to exist first — otherwise the server would
  /// enforce auth with no administrator who can log in. Prompts to create one
  /// when none exists; the switch only completes if an admin then exists.
  ///
  /// The question is "is there an admin", not "is there any user": a store
  /// holding only non-admin accounts used to count as provisioned, and the
  /// dialog was skipped (REVIEW-2026-09-08 row 13).
  ///
  /// Secure mode also locks the records under the administrators' passwords
  /// and the phone's screen lock (state/store_gate.dart): a phone with no
  /// screen lock, or no secure hardware to hold the key, is refused, and an
  /// administrator signs in at once, which locks them. Back to
  /// Experimentation keeps the store key in the clear again.
  Future<void> _onModeChanged(ServerState state, bool experimentation) async {
    final gate = context.read<StoreGate>();
    if (experimentation) {
      await gate.useExperimentation();
      state.devMode = true;
      return;
    }

    if (!await AdminProvisioning.hasActiveAdmin(state.db)) {
      if (!mounted) return;
      final created = await showAdminSetupDialog(context, state.db);
      if (created != true) return; // no admin created — stay in Experimentation
    }
    final refused = await gate.useSecure();
    if (refused != null) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(refused)));
      }
      return;
    }
    state.devMode = false;
  }

  /// Starts the server, then, on Android, shows how to keep it running if
  /// fhirant is still subject to battery optimisation.
  Future<void> _start(ServerState state) async {
    await state.startServer();
    if (!Platform.isAndroid || !state.isRunning) return;
    if (await FlutterForegroundTask.isIgnoringBatteryOptimizations) return;
    if (!mounted) return;
    await showKeepRunningDialog(context);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<ServerState>(
      builder: (context, state, _) {
        final color = switch (state.status) {
          ServerStatus.running => Colors.green,
          ServerStatus.starting || ServerStatus.stopping => Colors.orange,
          ServerStatus.error => Colors.red,
          ServerStatus.stopped => Colors.grey,
        };

        final statusLabel = switch (state.status) {
          ServerStatus.running => 'Running',
          ServerStatus.starting => 'Starting...',
          ServerStatus.stopping => 'Stopping...',
          ServerStatus.error => 'Error',
          ServerStatus.stopped => 'Stopped',
        };

        final isBusy = state.status == ServerStatus.starting ||
            state.status == ServerStatus.stopping;

        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.dns, color: color),
                    const SizedBox(width: 8),
                    // Expanded rather than a Spacer: on a narrow phone the
                    // status badge needs the title to give way, not the row to
                    // overflow the card.
                    Expanded(
                      child: Text(
                        'FHIR Server',
                        style: Theme.of(context).textTheme.titleMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: color.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        statusLabel,
                        style: TextStyle(
                          color: color,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _portController,
                        enabled: state.status == ServerStatus.stopped ||
                            state.status == ServerStatus.error,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: 'Port',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                        onChanged: (value) {
                          final port = int.tryParse(value);
                          if (port != null && port > 0 && port <= 65535) {
                            state.port = port;
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 16),
                    FilledButton.icon(
                      onPressed: isBusy
                          ? null
                          : () {
                              if (state.isRunning) {
                                unawaited(state.stopServer());
                              } else {
                                unawaited(_start(state));
                              }
                            },
                      icon:
                          Icon(state.isRunning ? Icons.stop : Icons.play_arrow),
                      label: Text(state.isRunning ? 'Stop' : 'Start'),
                    ),
                  ],
                ),
                if (Platform.isAndroid)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () =>
                          unawaited(showKeepRunningDialog(context)),
                      icon: const Icon(Icons.battery_saver_outlined),
                      label: const Text('Keep running in the background'),
                    ),
                  ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Authentication',
                        style: Theme.of(context).textTheme.bodyMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    // Flexible, not fixed: on a 320px phone the posture word
                    // plus the switch are wider than the row on their own, so
                    // the Expanded label collapses to zero and this text is
                    // what has to give. The switch keeps showing the state,
                    // and Experimentation mode still spells itself out in the
                    // warning banner below.
                    Flexible(
                      child: Text(
                        state.devMode ? 'Experimentation' : 'Secure',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: state.devMode
                              ? Colors.orange.shade700
                              : Colors.green.shade700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Switch(
                      // On = Experimentation (no auth); off = Secure.
                      value: state.devMode,
                      onChanged: state.status == ServerStatus.stopped ||
                              state.status == ServerStatus.error
                          ? (value) => unawaited(_onModeChanged(state, value))
                          : null,
                    ),
                  ],
                ),
                if (state.devMode)
                  Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Colors.orange.shade50,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: Colors.orange.shade200),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.warning_amber,
                          size: 16,
                          color: Colors.orange.shade700,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Authentication is disabled. TEST DATA ONLY — do '
                            'not store real patient data (PHI) in this mode.',
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.orange.shade900,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (state.errorMessage != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    state.errorMessage!,
                    style: TextStyle(color: Colors.red.shade700, fontSize: 12),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
