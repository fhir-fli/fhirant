import 'dart:async';

import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant/src/widgets/accounts_view.dart' show clock;
import 'package:fhirant_server/fhirant_server.dart'
    show AuditForwardingState, ConsoleResult, DeviceConsole;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Where this phone's access log goes. Every record of who opened what is
/// kept on the phone first and sent to the site server whenever the site
/// can be reached, so a lost phone does not take its log with it and the
/// site can review it (HIPAA 164.308(a)(1)(ii)(D); IHE ITI-20 store and
/// forward). Each action is one of the server's own routes
/// (`DeviceConsole`): `admin/audit-forwarding`.
///
/// The site must register this phone first: its administrator registers
/// an app on the site's Apps screen with what "Copy for the site" copies
/// here (this phone's id, its public key and the one permission it needs:
/// to add access-log records).
class AccessLogView extends StatefulWidget {
  const AccessLogView({required this.session, super.key});
  final AdminSession session;

  @override
  State<AccessLogView> createState() => _AccessLogViewState();
}

class _AccessLogViewState extends State<AccessLogView> {
  AuditForwardingState? _state;
  String? _error;
  bool _sending = false;
  final _site = TextEditingController();
  final _certificate = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _site.dispose();
    _certificate.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    await _show(await console.auditForwarding(session));
  }

  Future<void> _show(ConsoleResult<AuditForwardingState> result) async {
    if (!mounted) return;
    if (result.ok) {
      setState(() {
        _state = result.value;
        _site.text = result.value!.site ?? '';
        _certificate.text = result.value!.siteCertificate ?? '';
        _error = null;
      });
    } else if (result.refusal!.status == 401) {
      await handleRefusal(context, widget.session, result);
    } else {
      setState(() => _error = result.refusal!.message);
    }
  }

  Future<void> _act(
    Future<ConsoleResult<AuditForwardingState>> Function(
      DeviceConsole console,
    ) action,
  ) async {
    widget.session.touch();
    final console = await widget.session.console();
    final result = await action(console);
    if (!mounted) return;
    if (!result.ok && result.refusal!.status != 401) {
      showMessage(context, result.refusal!.message);
      return;
    }
    await _show(result);
  }

  Future<void> _saveSite() async {
    final session = widget.session.session;
    if (session == null) return;
    final site = _site.text.trim();
    final certificate = _certificate.text.trim();
    await _act(
      (c) => c.setAuditForwardingSite(
        session,
        site,
        certificate: certificate.isEmpty ? null : certificate,
      ),
    );
  }

  Future<void> _stop() async {
    if (!await confirmAction(
      context,
      'Stop sending the access log?',
      'Records stay on this phone. Nothing is sent until a main server is set '
          'again, and the retention sweep may then remove old records '
          'the main server never received.',
    )) {
      return;
    }
    final session = widget.session.session;
    if (session == null) return;
    await _act((c) => c.setAuditForwardingSite(session, null));
  }

  Future<void> _send() async {
    final session = widget.session.session;
    if (session == null) return;
    setState(() => _sending = true);
    try {
      await _act((c) => c.sendAuditLog(session));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _copy(AuditForwardingState s) async {
    await Clipboard.setData(ClipboardData(text: s.registration));
    if (!mounted) return;
    showMessage(
      context,
      "Copied. On the main server's Apps screen: Register an app, then paste it "
      'into "A device\'s registration".',
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = _state;
    if (_error != null) return Center(child: Text(_error!));
    if (s == null) return const Center(child: CircularProgressIndicator());
    final theme = Theme.of(context);
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('This phone', style: theme.textTheme.titleMedium),
          SelectableText(s.clientId, key: const Key('access-log-client-id')),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const Key('access-log-copy'),
              onPressed: () => _copy(s),
              icon: const Icon(Icons.copy),
              label: const Text('Copy for the main server'),
            ),
          ),
          const SizedBox(height: 24),
          Text('Main server', style: theme.textTheme.titleMedium),
          TextField(
            key: const Key('access-log-site'),
            controller: _site,
            autocorrect: false,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Address',
              hintText: 'https://server.example:8443',
              helperText: 'Where this phone sends its access log',
            ),
          ),
          TextField(
            key: const Key('access-log-certificate'),
            controller: _certificate,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: 'Certificate fingerprint (SHA-256)',
              helperText:
                  'For a main server on a phone: as its Network card shows '
                  'it',
              helperMaxLines: 2,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                key: const Key('access-log-save'),
                onPressed: _saveSite,
                child: const Text('Save'),
              ),
              if (s.site != null)
                TextButton(
                  key: const Key('access-log-stop'),
                  onPressed: _stop,
                  child: const Text('Stop sending'),
                ),
            ],
          ),
          if (s.site != null) ...[
            const SizedBox(height: 24),
            Text('Sending', style: theme.textTheme.titleMedium),
            Text(
              '${s.waiting ?? 0} record(s) waiting',
              key: const Key('access-log-waiting'),
            ),
            if (s.lastSuccess != null)
              Text('Last got through ${clock(s.lastSuccess!)}'),
            if (s.lastAttempt != null && s.lastSuccess != s.lastAttempt)
              Text('Last tried ${clock(s.lastAttempt!)}'),
            if (s.lastError != null)
              Text(
                'Stopped: ${s.lastError}',
                key: const Key('access-log-error'),
                style: TextStyle(color: theme.colorScheme.error),
              ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                key: const Key('access-log-send'),
                onPressed: _sending ? null : _send,
                icon: _sending
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.upload),
                label: Text(_sending ? 'Sending…' : 'Send now'),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'While the server runs, waiting records are sent every five '
              'minutes. Records stay on this phone until the main server has '
              'them.',
            ),
          ],
        ],
      ),
    );
  }
}
