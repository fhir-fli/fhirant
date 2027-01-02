import 'dart:async';

import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant/src/widgets/access_log_view.dart';
import 'package:fhirant/src/widgets/accounts_view.dart';
import 'package:fhirant/src/widgets/apps_view.dart';
import 'package:fhirant/src/widgets/password_input.dart';
import 'package:fhirant/src/widgets/search_index_view.dart';
import 'package:fhirant/src/widgets/sync_view.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show ConsoleResult, DeviceConsole, PendingAdminChange;
import 'package:material_ui/material_ui.dart';

/// The Administration section: everything an administrator does with accounts
/// and the apps allowed to sign people in, on the phone itself (Grey
/// 2026-11-21: "anything requiring the command line is wrong for this
/// app"). Shown in Secure mode only.
///
/// It opens on a sign-in. An administrator gets the accounts; anyone else
/// may change their own password here. The owner of a new or reset account
/// sets their password from here too, without signing in, and is shown the
/// code to give the administrator.
///
/// The app passes [session], the administrator's sign-in that opened the
/// records (`state/store_gate.dart`), so the section asks for none of its
/// own; signing out here signs out of the app. Without one it makes its
/// own sign-in through [openConsole].
///
/// [ownAddress] gives this server's address and certificate fingerprint
/// while it runs, for the QR code a phone scans to join it (Apps tab).
class AdministrationScreen extends StatefulWidget {
  const AdministrationScreen({
    this.openConsole,
    this.session,
    this.idleLimit = const Duration(hours: 1),
    this.ownAddress,
    super.key,
  }) : assert(
          openConsole != null || session != null,
          'a console to sign in through, or a sign-in',
        );

  final Future<DeviceConsole> Function()? openConsole;
  final AdminSession? session;
  final Duration idleLimit;
  final ServerAddress? Function()? ownAddress;

  @override
  State<AdministrationScreen> createState() => _AdministrationScreenState();
}

class _AdministrationScreenState extends State<AdministrationScreen> {
  late final AdminSession _session = widget.session ??
      AdminSession(widget.openConsole!, idleLimit: widget.idleLimit);

  @override
  void dispose() {
    // A sign-in the app passed in is the app's, and outlives this screen.
    if (widget.session == null) _session.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _session,
      builder: (context, _) {
        final session = _session.session;
        return Listener(
          // Any touch counts as use for the idle limit.
          onPointerDown: (_) => _session.touch(),
          child: Scaffold(
            appBar: AppBar(
              title: const Text('Administration'),
              actions: [
                if (session != null) ...[
                  IconButton(
                    tooltip: 'Change my password',
                    icon: const Icon(Icons.password),
                    onPressed: () => _changeOwnPassword(context),
                  ),
                  IconButton(
                    tooltip: 'Sign out',
                    icon: const Icon(Icons.logout),
                    onPressed: () => unawaited(_session.end()),
                  ),
                ],
              ],
            ),
            body: SafeArea(
              child: session == null
                  ? _SignIn(session: _session)
                  : session.isAdmin
                      ? _AdminTabs(
                          session: _session,
                          ownAddress: widget.ownAddress,
                        )
                      : _NotAdmin(session: _session),
            ),
          ),
        );
      },
    );
  }

  Future<void> _changeOwnPassword(BuildContext context) async {
    final session = _session.session;
    if (session == null) return;
    final fields = await showPasswordFields(
      context,
      title: 'Change my password',
      askCurrent: true,
    );
    if (fields == null || !mounted) return;
    final console = await _session.console();
    final result =
        await console.changeOwnPassword(session, fields.current, fields.next);
    if (!context.mounted) return;
    if (result.ok) {
      _session.replace(result.value!);
      showMessage(context, 'Password changed.');
    } else {
      await handleRefusal(context, _session, result);
    }
  }
}

/// What an administrator manages: the accounts, the apps allowed to sign
/// people in, syncing with another server, where this phone's access log
/// goes, and the search index.
class _AdminTabs extends StatelessWidget {
  const _AdminTabs({required this.session, this.ownAddress});
  final AdminSession session;
  final ServerAddress? Function()? ownAddress;

  @override
  Widget build(BuildContext context) => DefaultTabController(
        length: 5,
        child: Column(
          children: [
            const TabBar(
              // Five tabs do not fit a phone's width at their text size.
              isScrollable: true,
              tabs: [
                Tab(key: Key('tab-accounts'), text: 'Accounts'),
                Tab(key: Key('tab-apps'), text: 'Apps'),
                Tab(key: Key('tab-sync'), text: 'Sync'),
                Tab(key: Key('tab-access-log'), text: 'Access log'),
                Tab(key: Key('tab-search-index'), text: 'Search index'),
              ],
            ),
            Expanded(
              child: TabBarView(
                children: [
                  AccountsView(session: session),
                  AppsView(session: session, ownAddress: ownAddress),
                  SyncView(session: session),
                  AccessLogView(session: session),
                  SearchIndexView(session: session),
                ],
              ),
            ),
          ],
        ),
      );
}

/// What somebody who is not an administrator sees: the new ways to sign in
/// to their own account that wait for their yes.
class _NotAdmin extends StatefulWidget {
  const _NotAdmin({required this.session});
  final AdminSession session;

  @override
  State<_NotAdmin> createState() => _NotAdminState();
}

class _NotAdminState extends State<_NotAdmin> {
  List<PendingAdminChange> _changes = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final result = await console.ownChanges(session);
    if (!mounted) return;
    if (result.ok) {
      setState(() => _changes = result.value!);
    } else {
      await handleRefusal(context, widget.session, result);
    }
  }

  Future<void> _decide(
    PendingAdminChange c, {
    required bool approve,
  }) async {
    final session = widget.session.session;
    if (session == null) return;
    final console = await widget.session.console();
    final result = await console.decideOwnChange(
      session,
      c.id,
      approve: approve,
    );
    if (!mounted) return;
    if (result.ok) {
      showMessage(
        context,
        approve ? 'Approved: done.' : 'Refused. Nothing changed.',
      );
    } else {
      await handleRefusal(context, widget.session, result);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(
            'Signed in as ${widget.session.session?.username}.\n\nOnly an '
            'administrator can manage accounts. You can change your own '
            'password with the key button above.',
            textAlign: TextAlign.center,
          ),
          for (final c in _changes)
            Card(
              key: Key('own-change-${c.id}'),
              margin: const EdgeInsets.only(top: 24),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${c.describe}?',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Whoever holds it can sign in as you and sign notes in '
                      'your name. Say yes only if it is yours. '
                      '${askedLine(c)}.',
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      children: [
                        TextButton(
                          key: Key('own-change-no-${c.id}'),
                          onPressed: () => _decide(c, approve: false),
                          child: const Text('No, refuse it'),
                        ),
                        FilledButton(
                          key: Key('own-change-yes-${c.id}'),
                          onPressed: () => _decide(c, approve: true),
                          child: const Text('Yes, it is mine'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
        ],
      );
}

class _SignIn extends StatefulWidget {
  const _SignIn({required this.session});
  final AdminSession session;

  @override
  State<_SignIn> createState() => _SignInState();
}

class _SignInState extends State<_SignIn> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final result =
        await widget.session.signIn(_username.text.trim(), _password.text);
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (!result.ok) _error = result.refusal!.message;
    });
    _password.clear();
  }

  Future<void> _setMyPassword() async {
    final fields = await showPasswordFields(
      context,
      title: 'Set the password of my new account',
      askUsername: true,
    );
    if (fields == null || !mounted) return;
    final console = await widget.session.console();
    final result = await console.claim(fields.username, fields.next);
    if (!mounted) return;
    if (!result.ok) {
      showMessage(context, result.refusal!.message);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Show this code to your administrator'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SelectableText(
              result.value!,
              key: const Key('claim-code'),
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 12),
            const Text(
              'Your password works once they approve it with this code. '
              'Sending a password again replaces this one and gives a new '
              'code.',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ended = widget.session.endedBecause;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        if (ended != null) ...[
          Text(ended, key: const Key('ended-because')),
          const SizedBox(height: 16),
        ],
        TextField(
          key: const Key('sign-in-username'),
          controller: _username,
          decoration: const InputDecoration(labelText: 'Username'),
          autocorrect: false,
        ),
        PasswordInput(
          key: const Key('sign-in-password'),
          controller: _password,
          label: 'Password',
          onSubmitted: (_) => _busy ? null : _signIn(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('sign-in'),
          onPressed: _busy ? null : _signIn,
          child: const Text('Sign in'),
        ),
        const SizedBox(height: 24),
        TextButton(
          key: const Key('set-my-password'),
          onPressed: _setMyPassword,
          child: const Text('I have a new account: set my password'),
        ),
      ],
    );
  }
}

/// Shows [text] at the foot of the screen.
void showMessage(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

/// Shows a refusal; a 401 means the sign-in ended (it ran out, or the
/// account changed), so the person signs in again.
Future<void> handleRefusal(
  BuildContext context,
  AdminSession session,
  ConsoleResult<Object?> result,
) async {
  final refusal = result.refusal!;
  // A 401 from another server (the Sync tab's sign-in there) is that
  // server's answer, not the end of this sign-in.
  if (refusal.status == 401 && !refusal.fromPeer) {
    await session.end('Your sign-in has ended. Sign in again.');
    return;
  }
  if (context.mounted) showMessage(context, refusal.message);
}

/// Asks before an action that cannot be taken back with one tap.
Future<bool> confirmAction(
  BuildContext context,
  String title,
  String body,
) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('confirm-ok'),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Yes'),
          ),
        ],
      ),
    ) ??
    false;

/// What [showPasswordFields] collected.
class PasswordFields {
  const PasswordFields(this.username, this.current, this.next);
  final String username;
  final String current;
  final String next;
}

/// Asks for a new password twice, with the current one or a username when
/// asked. Null when cancelled.
Future<PasswordFields?> showPasswordFields(
  BuildContext context, {
  required String title,
  bool askCurrent = false,
  bool askUsername = false,
}) {
  final username = TextEditingController();
  final current = TextEditingController();
  final next = TextEditingController();
  final again = TextEditingController();
  return showDialog<PasswordFields>(
    context: context,
    builder: (context) {
      String? error;
      return StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (askUsername)
                  TextField(
                    key: const Key('fields-username'),
                    controller: username,
                    decoration: const InputDecoration(labelText: 'Username'),
                    autocorrect: false,
                  ),
                if (askCurrent)
                  PasswordInput(
                    key: const Key('fields-current'),
                    controller: current,
                    label: 'Current password',
                  ),
                PasswordInput(
                  key: const Key('fields-new'),
                  controller: next,
                  label: 'New password',
                  helperText: 'At least 12 characters',
                  newPassword: true,
                ),
                PasswordInput(
                  key: const Key('fields-again'),
                  controller: again,
                  label: 'New password again',
                  newPassword: true,
                ),
                if (error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    error!,
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              key: const Key('fields-ok'),
              onPressed: () {
                if (next.text != again.text) {
                  setState(() => error = 'The two new passwords differ.');
                  return;
                }
                Navigator.of(context).pop(
                  PasswordFields(username.text.trim(), current.text, next.text),
                );
              },
              child: const Text('OK'),
            ),
          ],
        ),
      );
    },
  );
}
