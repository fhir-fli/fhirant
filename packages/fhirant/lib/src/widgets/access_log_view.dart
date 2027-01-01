import 'dart:async';

import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant/src/widgets/accounts_view.dart' show clock;
import 'package:fhirant_server/fhirant_server.dart'
    show
        AuditForwardingState,
        ConsoleResult,
        DeviceConsole,
        PendingReceiverChange;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Where this device's access log goes. Every record of who opened what is
/// kept here first and sent on whenever the other server can be reached,
/// so a lost phone does not take its log with it and the log can be
/// reviewed (HIPAA 164.308(a)(1)(ii)(D); IHE ITI-20 store and forward).
/// Each action is one of the server's own routes (`DeviceConsole`):
/// `admin/audit-forwarding`.
///
/// One server on the ground, its phones, one cloud server (Grey
/// 2026-12-09). A phone sends to the main server, the server on the
/// ground. The main server, with phones registered at it, sends its own
/// log and its phones' to the cloud server
/// ([AuditForwardingState.passesOnPhoneLogs]), and the screen names the
/// one it sends to. The other server must register this one first, with
/// what "Copy" copies here (its id, its public key, the one permission it
/// needs: to add access-log records, and for the main server that it
/// passes on its phones' logs).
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
  final _receiver = TextEditingController();
  final _certificate = TextEditingController();

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _receiver.dispose();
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
        _receiver.text = result.value!.receiver ?? '';
        _certificate.text = result.value!.receiverCertificate ?? '';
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

  Future<void> _saveReceiver() async {
    final session = widget.session.session;
    if (session == null) return;
    final receiver = _receiver.text.trim();
    final certificate = _certificate.text.trim();
    await _act(
      (c) => c.setAuditForwardingReceiver(
        session,
        receiver,
        certificate: certificate.isEmpty ? null : certificate,
      ),
    );
  }

  /// The server this one sends to: the cloud server from the main
  /// server, the main server from a phone.
  String get _other =>
      _state?.passesOnPhoneLogs ?? false ? 'cloud server' : 'main server';

  Future<void> _stop() async {
    if (!await confirmAction(
      context,
      'Stop sending the access log?',
      'Records stay here. Nothing is sent until the $_other is set again, '
          'and the retention sweep may then remove old records the '
          '$_other never received.',
    )) {
      return;
    }
    final session = widget.session.session;
    if (session == null) return;
    await _act((c) => c.setAuditForwardingReceiver(session, null));
  }

  /// Approves the change of the $_other that waits, as shown here.
  Future<void> _approve(PendingReceiverChange change) async {
    final session = widget.session.session;
    if (session == null) return;
    await _act((c) => c.approveReceiverChange(session, change));
  }

  Future<void> _cancelChange() async {
    final session = widget.session.session;
    if (session == null) return;
    await _act((c) => c.cancelReceiverChange(session));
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
      s.passesOnPhoneLogs
          ? "Copied. The cloud server's administrator registers it there as "
              "an app that passes on its phones' access logs "
              '(audit_forwarder).'
          : "Copied. On the main server's Apps screen: Register an app, then "
              'paste it into "A device\'s registration".',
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
          Text(
            s.passesOnPhoneLogs ? 'This server' : 'This phone',
            style: theme.textTheme.titleMedium,
          ),
          SelectableText(s.clientId, key: const Key('access-log-client-id')),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const Key('access-log-copy'),
              onPressed: () => _copy(s),
              icon: const Icon(Icons.copy),
              label: Text('Copy for the $_other'),
            ),
          ),
          const SizedBox(height: 24),
          Text(
            s.passesOnPhoneLogs ? 'Cloud server' : 'Main server',
            style: theme.textTheme.titleMedium,
          ),
          TextField(
            key: const Key('access-log-receiver'),
            controller: _receiver,
            autocorrect: false,
            keyboardType: TextInputType.url,
            decoration: InputDecoration(
              labelText: 'Address',
              hintText: s.passesOnPhoneLogs
                  ? 'https://cloud.example.org'
                  : 'https://192.168.1.20:8443',
              helperText: s.passesOnPhoneLogs
                  ? "Where this server sends its access log and its phones'"
                  : 'Where this phone sends its access log',
              helperMaxLines: 2,
            ),
          ),
          TextField(
            key: const Key('access-log-certificate'),
            controller: _certificate,
            autocorrect: false,
            decoration: const InputDecoration(
              labelText: 'Certificate fingerprint (SHA-256)',
              helperText: 'For a server on a phone: as its Network card '
                  'shows it',
              helperMaxLines: 2,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              FilledButton(
                key: const Key('access-log-save'),
                onPressed: _saveReceiver,
                child: const Text('Save'),
              ),
              if (s.receiver != null)
                TextButton(
                  key: const Key('access-log-stop'),
                  onPressed: _stop,
                  child: const Text('Stop sending'),
                ),
            ],
          ),
          // Once a server is set, one administrator asks for a change and
          // another approves it (Grey 2026-12-30): this server sends that
          // server every record and takes what it sends as the level
          // above's.
          if (s.receiver != null && s.pendingChange == null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Changing or stopping this needs another administrator to '
                'approve it here.',
                key: const Key('access-log-change-rule'),
                style: theme.textTheme.bodySmall,
              ),
            ),
          if (s.pendingChange case final change?) ...[
            const SizedBox(height: 16),
            Text('Change waiting', style: theme.textTheme.titleMedium),
            Text(
              [
                _askedFor(change, _other),
                if (change.receiverCertificate != null)
                  ' (certificate ${change.receiverCertificate})',
                if (change.requestedAt != null)
                  ', ${clock(change.requestedAt!)}',
                '. Nothing has changed. Another administrator approves it.',
              ].join(),
              key: const Key('access-log-pending'),
            ),
            Wrap(
              spacing: 8,
              children: [
                FilledButton(
                  key: const Key('access-log-approve'),
                  onPressed: () => _approve(change),
                  child: const Text('Approve'),
                ),
                TextButton(
                  key: const Key('access-log-cancel-change'),
                  onPressed: _cancelChange,
                  child: const Text('Cancel the change'),
                ),
              ],
            ),
          ],
          if (s.receiver != null) ...[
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
            Text(
              'While the server runs, waiting records are sent every five '
              'minutes. Records stay here until the $_other has them.',
            ),
          ],
        ],
      ),
    );
  }
}

/// Who asked for [change], and what; [other] names the receiving server.
String _askedFor(PendingReceiverChange change, String other) =>
    change.receiver == null
        ? '${change.requestedBy} asked to stop sending'
        : '${change.requestedBy} asked to change the $other to '
            '${change.receiver}';
