import 'dart:async';
import 'dart:convert';

import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant/src/widgets/accounts_view.dart' show clock;
import 'package:fhirant/src/widgets/password_input.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show
        AuditForwardingState,
        SyncClashRow,
        SyncState,
        SyncStatus,
        SyncedPeer,
        kRecordsUploadEvery;
import 'package:material_ui/material_ui.dart';

/// Sync with the server above this one (the cloud server, for the ground
/// server): the servers synced with before, a sync running now, and what
/// the last one did. What was saved here goes up, the server above settles
/// any clash, and its current records come down; nobody decides a clash by
/// hand (Grey 2026-12-15; fhirant_server sync_job.dart). Each value that
/// lost to a later save is listed here for review (Grey 2026-12-18).
///
/// The administrator signs in at the other fhirant server with an account
/// there; that sign-in is ended when the sync does. The server above must
/// be fhirant: it settles what is sent up (`$sync-up`), which a server
/// that is not fhirant does not offer. Each action is one of the server's
/// own routes (`DeviceConsole`): `$sync`, `$sync-status` and
/// `admin/sync-peers`. A sync goes on after this screen is signed out of
/// or closed, and only one runs on the phone at a time.
///
/// At the top, the automatic upload: while the server runs, its records
/// go to the server its access log goes to (fhirant_server
/// sync/records_upload.dart), and this says when that last got through or
/// why it did not.
class SyncView extends StatefulWidget {
  const SyncView({
    required this.session,
    this.pollEvery = const Duration(seconds: 2),
    super.key,
  });
  final AdminSession session;

  /// How often a running sync's progress is asked for.
  final Duration pollEvery;

  @override
  State<SyncView> createState() => _SyncViewState();
}

class _SyncViewState extends State<SyncView> {
  List<SyncedPeer>? _peers;
  SyncStatus? _status;
  AuditForwardingState? _upload;
  List<SyncClashRow>? _clashes;
  String? _error;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final peers = await console.syncPeers(session);
    final status = await console.syncStatus(session);
    final upload = await console.auditForwarding(session);
    final clashes = await console.syncClashes(session);
    if (!mounted) return;
    for (final r in [peers, status, upload, clashes]) {
      if (!r.ok) {
        if (r.refusal!.status == 401) {
          await handleRefusal(context, widget.session, r);
        } else {
          setState(() => _error = r.refusal!.message);
        }
        return;
      }
    }
    setState(() {
      _peers = peers.value;
      _status = status.value;
      _upload = upload.value;
      _clashes = clashes.value;
      _error = null;
    });
    _poll?.cancel();
    if (_status!.state == SyncState.running) {
      _poll = Timer(widget.pollEvery, () => unawaited(_load()));
    }
  }

  @override
  Widget build(BuildContext context) {
    final peers = _peers;
    final status = _status;
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('new-sync'),
        onPressed: status?.state == SyncState.running ? null : _start,
        icon: const Icon(Icons.sync),
        label: const Text('Sync with a server'),
      ),
      body: _error != null
          ? Center(child: Text(_error!))
          : peers == null || status == null
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 88),
                    children: [
                      if (_upload != null) _UploadCard(state: _upload!),
                      _StatusCard(status: status),
                      if (_clashes != null)
                        _ClashesCard(
                          clashes: _clashes!,
                          onReviewed: _reviewed,
                        ),
                      if (peers.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                          child: Text(
                            'Synced with before',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                      for (final p in peers)
                        ListTile(
                          key: Key('peer-${p.peer}'),
                          leading: const Icon(Icons.dns),
                          title: Text(p.peer),
                          subtitle: Text(
                            p.lastRun == null
                                ? 'Never completed'
                                : 'Last completed ${clock(p.lastRun!)}',
                          ),
                          onTap: status.state == SyncState.running
                              ? null
                              : () => _start(peer: p.peer),
                        ),
                    ],
                  ),
                ),
    );
  }

  /// Marks the clash [id] reviewed, then lists again.
  Future<void> _reviewed(int id) async {
    widget.session.touch();
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final result = await console.markSyncClashReviewed(session, id);
    if (!mounted) return;
    if (!result.ok) await handleRefusal(context, widget.session, result);
    await _load();
  }

  Future<void> _start({String? peer}) async {
    widget.session.touch();
    final address = TextEditingController(text: peer);
    final username = TextEditingController();
    final password = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          title: const Text('Sync with a server'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const Key('sync-address'),
                  controller: address,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  onChanged: (_) => setDialog(() {}),
                  decoration: const InputDecoration(
                    labelText: "The other server's address",
                    hintText: 'https://fhir.example.org',
                  ),
                ),
                // OWASP ASVS 5.0.0 V12.3.1 (fhirant REVIEW-2026-10-17: a
                // FINDING, `$sync` over plain HTTP): said where it applies.
                // The server refuses it since HIPAA R16 (sync_handler.dart
                // syncPeerProblem); said here before a sign-in is tried.
                if (address.text.trim().toLowerCase().startsWith('http:'))
                  const Padding(
                    padding: EdgeInsets.only(top: 8),
                    child: Text(
                      'This address is not encrypted (http, not https), so '
                      'it is refused: your password there and the records '
                      'would go over the network readable by anyone on it.',
                      key: Key('sync-unencrypted'),
                    ),
                  ),
                TextField(
                  key: const Key('sync-username'),
                  controller: username,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'Your account there',
                  ),
                ),
                PasswordInput(
                  key: const Key('sync-password'),
                  controller: password,
                  label: 'Its password',
                  helperText: 'Used to sign in there for this sync only',
                  helperMaxLines: 2,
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
              key: const Key('sync-ok'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Sync'),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    // One fhirant server on the ground, its phones, one cloud server
    // (Grey 2026-12-09). This screen runs on the ground server, and the
    // server it syncs with is the one above it, the cloud, which settles
    // every clash and keeps every version (Grey 2026-12-15).
    final result = await console.startSync(
      session,
      address.text,
      username: username.text.trim(),
      password: password.text,
    );
    if (!mounted) return;
    if (result.ok) {
      showMessage(context, 'Sync started.');
    } else {
      await handleRefusal(context, widget.session, result);
    }
    await _load();
  }
}

/// What the sync is doing, or what the last one did.
/// The automatic upload of this server's records to its receiving server.
class _UploadCard extends StatelessWidget {
  const _UploadCard({required this.state});
  final AuditForwardingState state;

  @override
  Widget build(BuildContext context) {
    final receiver = state.receiver;
    final every = kRecordsUploadEvery.inMinutes;
    final lines = <Widget>[
      Text('Automatic upload', style: Theme.of(context).textTheme.titleSmall),
      const SizedBox(height: 8),
    ];
    if (receiver == null) {
      lines.add(
        Text(
          'Off: no cloud server is set. Set it on the Access log tab, and '
          "this server's records go there every $every minutes.",
          key: const Key('upload-off'),
        ),
      );
    } else {
      lines.add(
        Text(
          "This server's records go to $receiver every $every minutes "
          'while the server runs, and when it starts.',
        ),
      );
      final attempt = state.recordsLastAttempt;
      final success = state.recordsLastSuccess;
      final error = state.recordsLastError;
      if (attempt == null) {
        lines.add(const Text('Not tried yet.', key: Key('upload-not-yet')));
      }
      if (success != null) {
        lines.add(
          Text(
            'Last got through at ${clock(success)}.',
            key: const Key('upload-through'),
          ),
        );
      }
      if (error != null && attempt != null) {
        lines.add(
          SelectableText(
            'The last try, at ${clock(attempt)}, did not get through: '
            '$error',
            key: const Key('upload-failed'),
          ),
        );
      }
    }
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: lines,
        ),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.status});
  final SyncStatus status;

  /// The route's instants on the phone's 24-hour clock.
  static String _clocked(String text) => text.replaceAllMapped(
        RegExp(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z?'),
        (m) {
          final t = DateTime.tryParse(m[0]!);
          return t == null ? m[0]! : clock(t);
        },
      );

  @override
  Widget build(BuildContext context) {
    final lines = <Widget>[];
    String n(String key) => '${status.counts[key] ?? 0}';
    switch (status.state) {
      case SyncState.none:
        lines.add(
          const Text(
            'No sync has run since the app started.',
            key: Key('sync-none'),
          ),
        );
      case SyncState.running:
        lines.add(
          Row(
            children: [
              const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  _clocked(status.progress!),
                  key: const Key('sync-running'),
                ),
              ),
            ],
          ),
        );
      case SyncState.failed:
        lines
          ..add(
            const Text(
              'The last sync stopped early. The next sync starts from '
              'where the last complete one ended.',
              key: Key('sync-failed'),
            ),
          )
          ..add(Text(_clocked(status.error!)));
      case SyncState.done:
        lines.addAll([
          Text(
            'Last sync with ${status.peer ?? 'unknown'}',
            key: const Key('sync-done'),
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (status.started != null && status.finished != null)
            Text('${clock(status.started!)} to ${clock(status.finished!)}'),
          const SizedBox(height: 8),
          Text(
            '${n('considered')} changed on either side since the sync '
            'before; ${n('unchanged')} of them already the same.',
          ),
          Text(
            '${n('writtenToPeer')} written to the other server, '
            '${n('writtenHere')} written here.',
            key: const Key('sync-written'),
          ),
          Text(
            '${n('deletedOnPeer')} deleted on the other server, '
            '${n('deletedHere')} deleted here.',
          ),
        ]);
        if (status.conflicts.isNotEmpty) {
          lines.add(
            _Listed(
              key: const Key('sync-conflicts'),
              title: '${status.conflicts.length} changed on both sides: '
                  'the later save was kept',
              items: status.conflicts,
            ),
          );
        }
        if (status.retryLater.isNotEmpty) {
          lines.add(
            _Listed(
              title: '${status.retryLater.length} changed during the sync: '
                  'the next sync takes them up',
              items: status.retryLater,
            ),
          );
        }
        if (status.waiting.isNotEmpty) {
          lines.add(
            _Listed(
              key: const Key('sync-waiting'),
              title: '${status.waiting.length} waiting for the person who '
                  'saved them to be allowed to send them',
              items: status.waiting,
            ),
          );
        }
        if (status.failures.isNotEmpty) {
          lines.add(
            _Listed(
              key: const Key('sync-failures'),
              title: '${status.failures.length} not written: the next sync '
                  'tries them again',
              items: status.failures,
            ),
          );
        }
    }
    return Card(
      margin: const EdgeInsets.all(16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: lines,
        ),
      ),
    );
  }
}

/// The values that lost to a later save, each with the value kept, who
/// saved each and when, for an administrator to review (Grey 2026-12-18;
/// as ODK Central flags a parallel update for a project manager to review
/// and mark resolved). The record is put right in Scarab, not here.
class _ClashesCard extends StatelessWidget {
  const _ClashesCard({required this.clashes, required this.onReviewed});
  final List<SyncClashRow> clashes;
  final Future<void> Function(int id) onReviewed;

  /// A value as text: a string as it is, anything else as JSON.
  static String _shown(Object? v) => switch (v) {
        null => '(none)',
        final String s => s,
        _ => jsonEncode(v),
      };

  static String _who(String? by, DateTime? at) =>
      'saved by ${by ?? '(not recorded)'}'
      '${at == null ? '' : ' at ${clock(at.toLocal())}'}';

  @override
  Widget build(BuildContext context) {
    final n = clashes.length;
    return Card(
      key: const Key('sync-clashes'),
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              n == 0
                  ? 'No value lost to a later save waits for review.'
                  : '$n ${n == 1 ? 'value' : 'values'} lost to a later '
                      'save, waiting for review',
              key: n == 0 ? const Key('clashes-none') : null,
              style: Theme.of(context).textTheme.titleSmall,
            ),
            if (n > 0)
              const Text(
                'Two people changed the same thing; the later save was '
                "kept. The lost value is in the record's history. Put the "
                'record right in Scarab if it needs it, then mark it '
                'reviewed.',
              ),
            for (final c in clashes)
              Padding(
                key: Key('clash-${c.id}'),
                padding: const EdgeInsets.only(top: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${c.key}: ${c.field}',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                    SelectableText(
                      'Kept: ${_shown(c.keptValue)}, '
                      '${_who(c.keptBy, c.keptAt)}',
                    ),
                    SelectableText(
                      'Lost: ${_shown(c.lostValue)}, '
                      '${_who(c.lostBy, c.lostAt)}',
                    ),
                    Text(
                      [
                        if (c.settledAt == 'here')
                          'Settled on this server'
                        else
                          'Settled on ${c.settledAt}',
                        if (c.sentBy != null) 'sent by ${c.sentBy}',
                      ].join(', '),
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        key: Key('clash-reviewed-${c.id}'),
                        onPressed: () => onReviewed(c.id),
                        child: const Text('Mark reviewed'),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Listed extends StatelessWidget {
  const _Listed({required this.title, required this.items, super.key});
  final String title;
  final List<String> items;

  @override
  Widget build(BuildContext context) => ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: Text(title),
        children: [
          for (final item in items)
            Align(
              alignment: Alignment.centerLeft,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: SelectableText(_StatusCard._clocked(item)),
              ),
            ),
        ],
      );
}
