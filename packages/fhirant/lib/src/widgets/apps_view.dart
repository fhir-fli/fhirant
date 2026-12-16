import 'dart:async';
import 'dart:convert';

import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant/src/widgets/accounts_view.dart' show clock;
import 'package:fhirant_server/fhirant_server.dart'
    show
        ConsoleResult,
        DeviceConsole,
        DeviceInvitation,
        RegisteredApp,
        auditForwardScope,
        deviceRecordsScope;
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// This server's address and its certificate's SHA-256 fingerprint, while
/// it runs.
typedef ServerAddress = ({String url, String? certificate});

/// The apps allowed to sign people in to this server, and the addresses
/// each may be sent back to after sign-in; and the devices that sign in as
/// themselves to send their access log here (another phone's Access log
/// tab copies what to paste). An app not here gets no
/// sign-in: OWASP ASVS 5.0.0 V10.4.1 asks for "a client-specific allowlist
/// of pre-registered URIs" (0x19-V10-OAuth-and-OIDC.md at tag v5.0.0,
/// read 2026-11-22). Each action is one of the server's own routes
/// (`DeviceConsole`), so its checks and the audit trail apply.
class AppsView extends StatefulWidget {
  const AppsView({required this.session, this.ownAddress, super.key});
  final AdminSession session;

  /// This server's address while it runs, or null; a phone joins it there.
  final ServerAddress? Function()? ownAddress;

  @override
  State<AppsView> createState() => _AppsViewState();
}

class _AppsViewState extends State<AppsView> {
  List<RegisteredApp>? _apps;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final result = await console.apps(session);
    if (!mounted) return;
    if (result.ok) {
      setState(() {
        _apps = result.value;
        _error = null;
      });
    } else if (result.refusal!.status == 401) {
      await handleRefusal(context, widget.session, result);
    } else {
      setState(() => _error = result.refusal!.message);
    }
  }

  Future<void> _act(
    Future<ConsoleResult<void>> Function(DeviceConsole console) action,
    String done,
  ) async {
    widget.session.touch();
    final console = await widget.session.console();
    final result = await action(console);
    if (!mounted) return;
    if (result.ok) {
      showMessage(context, done);
    } else {
      await handleRefusal(context, widget.session, result);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final apps = _apps;
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('new-app'),
        onPressed: () => _edit(null),
        icon: const Icon(Icons.add_link),
        label: const Text('Register an app'),
      ),
      body: _error != null
          ? Center(child: Text(_error!))
          : apps == null
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 88),
                    children: [
                      // An action row heads the list, as "Create group"
                      // heads Android's new-conversation list.
                      ListTile(
                        key: const Key('add-phone'),
                        leading: const Icon(Icons.qr_code_2),
                        title: const Text('Add a phone'),
                        subtitle: const Text(
                          'The phone scans a code shown here and joins this '
                          'server: it sends its access log here, and each '
                          'person on it syncs once approved on the Accounts '
                          'tab.',
                        ),
                        isThreeLine: true,
                        onTap: _addPhone,
                      ),
                      const Divider(),
                      if (apps.isEmpty)
                        const Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'No app is registered. An app must be '
                            'registered here, with its sign-in return '
                            'addresses, before anyone can sign in to it.',
                            key: Key('no-apps'),
                          ),
                        ),
                      for (final a in apps)
                        ListTile(
                          key: Key('app-${a.clientId}'),
                          title: Text(a.name.isEmpty ? a.clientId : a.name),
                          subtitle: Text(
                            [
                              a.clientId,
                              ...a.redirectUris,
                              if (a.jwks != null)
                                'signs in as itself: ${_scopes(a)}',
                              if (a.systemScopes.contains(deviceRecordsScope))
                                "keeps this server's records",
                              if (a.auditForwarder)
                                "passes on its phones' access logs",
                              'registered ${clock(a.registered)}',
                            ].join('\n'),
                          ),
                          isThreeLine: true,
                          onTap: () => _open(a),
                        ),
                    ],
                  ),
                ),
    );
  }

  Future<void> _open(RegisteredApp a) async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(a.name.isEmpty ? a.clientId : a.name),
              subtitle: Text(a.clientId),
            ),
            ListTile(
              key: const Key('app-change'),
              leading: const Icon(Icons.edit),
              title: const Text('Change the name or addresses'),
              onTap: () => Navigator.of(context).pop('change'),
            ),
            ListTile(
              key: const Key('app-remove'),
              leading: const Icon(Icons.link_off),
              title: const Text('Remove'),
              onTap: () => Navigator.of(context).pop('remove'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'change') return _edit(a);
    if (!await confirmAction(
      context,
      'Remove ${a.name.isEmpty ? a.clientId : a.name}?',
      'Everyone signed in through it is signed out now, and it cannot sign '
          'anyone in until it is registered again.',
    )) {
      return;
    }
    final session = widget.session.session;
    if (session == null) return;
    await _act(
      (c) => c.removeApp(session, a.clientId),
      '${a.clientId} removed.',
    );
  }

  /// Asks the phone's name, then shows the QR code it scans to join:
  /// this server's address, its certificate fingerprint and a one-time
  /// code (`DeviceInvitation`).
  Future<void> _addPhone() async {
    widget.session.touch();
    final ownAddress = widget.ownAddress?.call();
    if (ownAddress == null) {
      showMessage(
        context,
        'Start the server first: the phone joins it at its network address.',
      );
      return;
    }
    final name = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Add a phone'),
        content: TextField(
          key: const Key('phone-name'),
          controller: name,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Name',
            helperText: 'How this list will show it, such as "Ward 3 phone"',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('phone-name-ok'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Show the code'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final result = await console.inviteDevice(session, name.text.trim());
    if (!mounted) return;
    if (!result.ok) {
      await handleRefusal(context, widget.session, result);
      return;
    }
    final made = result.value!;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Scan with ${name.text.trim()}'),
        content: PhoneInvitationView(
          invitation: DeviceInvitation(
            mainServer: ownAddress.url,
            code: made.code,
            certificate: ownAddress.certificate,
          ),
          expires: made.expires,
        ),
        actions: [
          FilledButton(
            key: const Key('phone-invitation-done'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );
    if (mounted) await _load();
  }

  static String _scopes(RegisteredApp a) => a.systemScopes.join(' ');

  /// The client id, key set and scopes in what a device's Access log tab
  /// copies, or null when [text] is not that.
  static ({String clientId, Map<String, dynamic> jwks, List<String> scopes})?
      _deviceRegistration(String text) {
    try {
      final j = jsonDecode(text) as Map<String, dynamic>;
      final id = j['client_id'];
      final jwks = j['jwks'];
      final scopes = j['system_scopes'];
      if (id is! String || jwks is! Map<String, dynamic> || scopes is! List) {
        return null;
      }
      return (clientId: id, jwks: jwks, scopes: scopes.cast<String>());
    } catch (_) {
      return null;
    }
  }

  /// Registers a new app ([existing] null) or changes one.
  Future<void> _edit(RegisteredApp? existing) async {
    final clientId = TextEditingController(text: existing?.clientId);
    final name = TextEditingController(text: existing?.name);
    final addresses = TextEditingController(
      text: existing?.redirectUris.join('\n'),
    );
    final device = TextEditingController(
      text: existing?.jwks == null
          ? null
          : const JsonEncoder.withIndent('  ').convert({
              'client_id': existing!.clientId,
              'jwks': existing.jwks,
              'system_scopes': existing.systemScopes,
            }),
    );
    // A server below this one (the ground server, registered at the cloud
    // server) that keeps this server's records reads and writes every
    // record. Only the administrator grants that, here; a pasted
    // registration asking for it is the device's word, not a grant. A
    // phone syncs as its people instead (Grey 2026-12-16).
    var keepsRecords =
        existing?.systemScopes.contains(deviceRecordsScope) ?? false;
    // On the cloud server: the server on the ground, which passes on its
    // phones' access logs. Only the administrator grants it, here.
    var passesOnLogs = existing?.auditForwarder ?? false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: Text(existing == null ? 'Register an app' : 'Change the app'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const Key('app-client-id'),
                  controller: clientId,
                  enabled: existing == null,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'Client id',
                    helperText: "Exactly as the app's settings give it",
                  ),
                ),
                TextField(
                  key: const Key('app-name'),
                  controller: name,
                  decoration: const InputDecoration(labelText: 'Name'),
                ),
                TextField(
                  key: const Key('app-addresses'),
                  controller: addresses,
                  autocorrect: false,
                  maxLines: 5,
                  minLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Return addresses, one per line',
                    helperText: 'Where the app is sent back after sign-in '
                        '(its redirect URI). An address on this device '
                        '(127.0.0.1, localhost) may use any port.',
                    helperMaxLines: 4,
                  ),
                ),
                TextField(
                  key: const Key('app-device'),
                  controller: device,
                  autocorrect: false,
                  maxLines: 6,
                  minLines: 2,
                  decoration: const InputDecoration(
                    labelText: "A device's registration",
                    helperText: 'For a phone sending its access log here: '
                        'paste what its Access log tab copies. Its client id '
                        'is taken from it, and no return address is needed.',
                    helperMaxLines: 4,
                  ),
                ),
                CheckboxListTile(
                  key: const Key('app-keeps-records'),
                  value: keepsRecords,
                  onChanged: (v) => setDialog(() => keepsRecords = v ?? false),
                  contentPadding: EdgeInsets.zero,
                  title: const Text("Keeps this server's records"),
                  subtitle: const Text(
                    'For a server below this one that holds a copy of every '
                    'record and syncs with this server: it may read and '
                    'write every record. It can never back up, restore or '
                    'export this server. A phone does not need this: each '
                    'person on it syncs as themselves.',
                  ),
                ),
                CheckboxListTile(
                  key: const Key('app-audit-forwarder'),
                  value: passesOnLogs,
                  onChanged: (v) => setDialog(() => passesOnLogs = v ?? false),
                  contentPadding: EdgeInsets.zero,
                  title: const Text("Passes on its phones' access logs"),
                  subtitle: const Text(
                    'For the server on the ground, registered here at the '
                    "cloud server: it may send its phones' access logs as "
                    "well as its own, never this server's own.",
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('app-ok'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final session = widget.session.session;
    if (session == null) return;
    var id = clientId.text.trim();
    final uris = addresses.text
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    Map<String, dynamic>? jwks;
    var scopes = const <String>[];
    var isDevice = false;
    if (device.text.trim().isNotEmpty) {
      final pasted = _deviceRegistration(device.text);
      if (pasted == null) {
        showMessage(
          context,
          "That is not a device's registration. Copy it again from the "
          "device's Access log tab.",
        );
        return;
      }
      if (existing != null && pasted.clientId != existing.clientId) {
        showMessage(context, 'That registration is for another device.');
        return;
      }
      // A device's registration grants adding its access-log records, and,
      // when the administrator ticks it here, keeping this server's records.
      // What the pasted text asks for is the device's word, not the
      // administrator's choice, so it grants nothing more; a wider grant
      // (system/*.* opens backup, restore and sync) was taken from the
      // paste unseen (review 2026-12-06). A device never has those
      // (`device`, fhirant_server SmartScopeEnforcer.isSystemAuthorized).
      const allowed = {auditForwardScope, deviceRecordsScope};
      if (!pasted.scopes.contains(auditForwardScope) ||
          !pasted.scopes.every(allowed.contains)) {
        showMessage(
          context,
          "A device's registration may ask only to add access-log records "
          "($auditForwardScope) and to keep this server's records "
          '($deviceRecordsScope). This one asks for '
          '${pasted.scopes.join(' ')}, so nothing was registered.',
        );
        return;
      }
      id = pasted.clientId;
      jwks = pasted.jwks;
      scopes = [auditForwardScope, if (keepsRecords) deviceRecordsScope];
      isDevice = true;
    } else if (keepsRecords || passesOnLogs) {
      showMessage(
        context,
        keepsRecords
            ? "Only a device keeps this server's records: paste its "
                'registration.'
            : "Only a server's registration passes on access logs: paste "
                'it.',
      );
      return;
    }
    await _act(
      (c) => c.putApp(
        session,
        id,
        name: name.text.trim(),
        redirectUris: uris,
        jwks: jwks,
        systemScopes: scopes,
        device: isDevice,
        auditForwarder: passesOnLogs,
      ),
      existing == null ? '$id registered.' : '$id changed.',
    );
  }
}

/// The QR code a phone scans to join this server, and how long it works.
class PhoneInvitationView extends StatelessWidget {
  const PhoneInvitationView({
    required this.invitation,
    required this.expires,
    super.key,
  });

  /// What the QR code carries.
  final DeviceInvitation invitation;

  /// When the code stops working.
  final DateTime expires;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox.square(
            dimension: 240,
            child: QrImageView(
              key: const Key('phone-invitation-qr'),
              data: invitation.toQr(),
              backgroundColor: Colors.white,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'It works once, until ${clock(expires)}. Anyone who '
            'scans it before then joins this server, so show it only to '
            'the phone being added.',
            key: const Key('phone-invitation-until'),
          ),
        ],
      );
}
