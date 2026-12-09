import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/services/server_service.dart';
import 'package:fhirant/src/state/server_state.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant/src/widgets/apps_view.dart' show ServerAddress;
import 'package:fhirant_server/fhirant_server.dart' show DeviceConsole;
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

/// The way into the Administration section, in Secure mode only: in
/// Experimentation mode authentication is off and there are no accounts.
class AdministrationCard extends StatelessWidget {
  const AdministrationCard({super.key});

  @override
  Widget build(BuildContext context) {
    final state = context.watch<ServerState>();
    if (state.devMode) return const SizedBox.shrink();
    return Card(
      child: ListTile(
        key: const Key('open-administration'),
        leading: const Icon(Icons.admin_panel_settings),
        title: const Text('Administration'),
        subtitle: const Text(
          'Accounts, the apps allowed to sign in, sync with another server, '
          'and the search index',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () {
          // This server's address while it runs, for the QR code a phone
          // scans to join it.
          ServerAddress? ownAddress() {
            final url = state.serverUrl;
            return url == null
                ? null
                : (url: url, certificate: state.certificateFingerprint);
          }

          // The administrator's sign-in that opened the app: the section
          // asks for none of its own (state/store_gate.dart).
          final gate = context.read<StoreGate>();
          final session = gate.session;
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => session != null && session.signedIn
                  ? AdministrationScreen(
                      session: session,
                      ownAddress: ownAddress,
                    )
                  : AdministrationScreen(
                      ownAddress: ownAddress,
                      openConsole: () async => DeviceConsole(
                        state.db,
                        jwtSecret: await loadJwtSecret(),
                        exportDir: await state.exportDir(),
                        syncJobs: state.syncJobs,
                        // While this screen runs the server, the
                        // section's requests go through it, so its writes
                        // reach the server's subscribers.
                        running: () => state.runningServer,
                        passwordWatch: gate,
                      ),
                    ),
            ),
          );
        },
      ),
    );
  }
}
