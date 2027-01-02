import 'dart:async';

import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/state/admin_session.dart';
import 'package:fhirant_server/fhirant_server.dart'
    show
        Account,
        AdminStep,
        ConsoleResult,
        DeviceConsole,
        PendingAdminChange,
        PhonePersonAsk;
import 'package:material_ui/material_ui.dart';

/// Every account, and what an administrator does with one: create it,
/// approve the password its owner sent, reset it, switch it off or on,
/// change its role or permissions, unlock it. Each action is one of the
/// server's own routes (`DeviceConsole`), so its rules apply: the last
/// administrator cannot be switched off or demoted, and every change is in
/// the audit trail.
///
/// Above them, the people phones ask to sync as, waiting for an
/// administrator to approve or refuse them (Grey 2026-12-16: a person is
/// made on the phone; the first approval makes their account here).
///
/// Above those, the changes to the administrators that wait for a second
/// administrator (Grey 2026-12-31): with two or more administrators, making
/// or removing one, switching one off or on, resetting one's password,
/// approving one's password, or letting a phone sync as one is asked here
/// by one and approved by another.
class AccountsView extends StatefulWidget {
  const AccountsView({required this.session, super.key});
  final AdminSession session;

  @override
  State<AccountsView> createState() => _AccountsViewState();
}

class _AccountsViewState extends State<AccountsView> {
  List<Account>? _accounts;
  List<PhonePersonAsk> _waiting = const [];
  List<PendingAdminChange> _changes = const [];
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
    final result = await console.accounts(session);
    final asks = await console.phonePeople(session);
    final changes = await console.adminChanges(session);
    if (!mounted) return;
    if (result.ok) {
      final list = result.value!
        ..sort((a, b) => a.username.compareTo(b.username));
      setState(() {
        _accounts = list;
        _waiting = [
          // A refusal can be changed: approving later is the way back.
          for (final a in asks.value ?? const <PhonePersonAsk>[])
            if (a.status != 'approved') a,
        ];
        _changes = changes.value ?? const [];
        _error = null;
      });
    } else if (result.refusal!.status == 401) {
      await handleRefusal(context, widget.session, result);
    } else {
      setState(() => _error = result.refusal!.message);
    }
  }

  /// Runs one action, says how it went, and reloads the list. An action
  /// kept for another administrator ([AdminStep.waits]) says so.
  Future<void> _act(
    Future<ConsoleResult<Object?>> Function(DeviceConsole console) action,
    String done,
  ) async {
    widget.session.touch();
    final console = await widget.session.console();
    final result = await action(console);
    if (!mounted) return;
    if (result.ok) {
      showMessage(
        context,
        result.value == AdminStep.waits ? _waitsForAnother : done,
      );
    } else {
      await handleRefusal(context, widget.session, result);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final accounts = _accounts;
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        key: const Key('new-account'),
        onPressed: _create,
        icon: const Icon(Icons.person_add),
        label: const Text('New account'),
      ),
      body: _error != null
          ? Center(child: Text(_error!))
          : accounts == null
              ? const Center(child: CircularProgressIndicator())
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView(
                    padding: const EdgeInsets.only(bottom: 88),
                    children: [
                      if (_changes.isNotEmpty) ...[
                        ListTile(
                          title: Text(
                            'Waiting for another administrator',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        for (final c in _changes)
                          ListTile(
                            key: Key('admin-change-${c.id}'),
                            leading: const Icon(Icons.how_to_reg),
                            title: Text(c.describe),
                            subtitle: Text(askedLine(c)),
                            onTap: () => _decideChange(c),
                          ),
                        const Divider(),
                      ],
                      if (_waiting.isNotEmpty) ...[
                        ListTile(
                          title: Text(
                            'People on phones: waiting for approval, or '
                            'refused',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        for (final w in _waiting)
                          ListTile(
                            // One person may ask from several phones.
                            key: Key(
                              'phone-person-${w.personId}-${w.clientId}',
                            ),
                            leading: const Icon(Icons.phone_android),
                            title: Text(w.name),
                            subtitle: Text(
                              w.status == 'refused'
                                  ? 'On ${w.phone}. Refused.'
                                  : 'On ${w.phone}',
                            ),
                            onTap: () => _decide(w),
                          ),
                        const Divider(),
                      ],
                      for (final a in accounts)
                        ListTile(
                          key: Key('account-${a.username}'),
                          title: Text(a.username),
                          subtitle: Text(_status(a)),
                          trailing: a.passwordSent && a.awaitingOwner
                              ? const Icon(Icons.mark_email_unread)
                              : null,
                          onTap: () => _open(a),
                        ),
                    ],
                  ),
                ),
    );
  }

  /// Approves or refuses [ask]: the first approval of a person makes
  /// their account, with the role chosen here and whether they may add
  /// people.
  Future<void> _decide(PhonePersonAsk ask) async {
    widget.session.touch();
    var role = 'clinician';
    var canAddPeople = false;
    final approve = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text('Let ${ask.name} sync from ${ask.phone}?'),
          // Scrolls on a small phone, or with large text.
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  ask.username == null
                      ? 'Approving makes their account here, named '
                          '"${ask.name}". They sync with their phone PIN; '
                          "to use this server's own screens they set a "
                          'password with a new-account code.'
                      : 'Their account here is "${ask.username}"; approving '
                          'lets this phone sync as them too. With another '
                          'administrator here, it then waits for their own '
                          "yes or that administrator's.",
                ),
                if (ask.username == null)
                  DropdownButtonFormField<String>(
                    key: const Key('phone-person-role'),
                    initialValue: role,
                    decoration: const InputDecoration(labelText: 'Role'),
                    items: [
                      for (final r in DeviceConsole.roles)
                        DropdownMenuItem(value: r, child: Text(_roleName(r))),
                    ],
                    onChanged: (r) => setState(() => role = r ?? role),
                  ),
                if (ask.username == null)
                  SwitchListTile(
                    key: const Key('phone-person-can-add-people'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text(_canAddPeople),
                    subtitle: const Text(_canAddPeopleMeans),
                    value: canAddPeople,
                    onChanged: (v) => setState(() => canAddPeople = v),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              key: const Key('phone-person-refuse'),
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(
                ask.status == 'refused' ? 'Keep refused' : 'Refuse',
              ),
            ),
            FilledButton(
              key: const Key('phone-person-approve'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Approve'),
            ),
          ],
        ),
      ),
    );
    if (approve == null) return;
    final session = widget.session.session;
    if (session == null) return;
    await _act(
      (c) => approve
          ? c.approvePhonePerson(
              session,
              ask.personId,
              ask.clientId,
              role: role,
              canAddPeople: canAddPeople,
            )
          : c.refusePhonePerson(session, ask.personId, ask.clientId),
      approve
          ? '${ask.name} may sync from ${ask.phone}.'
          : '${ask.name} was refused on ${ask.phone}.',
    );
  }

  /// Approves or cancels the change [c]: approving is for another
  /// administrator than the one who asked (the server refuses them too).
  Future<void> _decideChange(PendingAdminChange c) async {
    widget.session.touch();
    final session = widget.session.session;
    if (session == null) return;
    final mine = c.requestedBy == session.username;
    final approve = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(c.describe),
        content: Text(
          mine
              ? 'You asked for this. Another administrator approves it; '
                  'until then nothing changes. ${askedLine(c)}.'
              : '${c.requestedBy} asked for this; it is made when you '
                  'approve it. Approve it only if you know it is meant. '
                  '${c.isWayIn ? 'Ask ${c.target} first: it lets whoever '
                      'holds it sign in as them. ' : ''}'
                  '${c.mayCancel ? '' : 'It is about you, so you cannot '
                      'cancel it. '}'
                  '${askedLine(c)}.',
        ),
        actions: [
          if (c.mayCancel)
            TextButton(
              key: const Key('admin-change-cancel'),
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel the change'),
            )
          else
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'),
            ),
          if (!mine)
            FilledButton(
              key: const Key('admin-change-approve'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Approve'),
            ),
        ],
      ),
    );
    if (approve == null) return;
    await _act(
      (con) => approve
          ? con.approveAdminChange(session, c.id)
          : con.cancelAdminChange(session, c.id),
      approve ? 'Approved: done.' : 'Cancelled. Nothing changed.',
    );
  }

  Future<void> _create() async {
    final username = TextEditingController();
    final patient = TextEditingController();
    var role = 'clinician';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('New account'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  key: const Key('new-username'),
                  controller: username,
                  decoration: const InputDecoration(labelText: 'Username'),
                  autocorrect: false,
                ),
                DropdownButtonFormField<String>(
                  key: const Key('new-role'),
                  initialValue: role,
                  decoration: const InputDecoration(labelText: 'Role'),
                  items: [
                    for (final r in DeviceConsole.roles)
                      DropdownMenuItem(value: r, child: Text(_roleName(r))),
                  ],
                  onChanged: (r) => setState(() => role = r ?? role),
                ),
                TextField(
                  key: const Key('new-patient'),
                  controller: patient,
                  decoration: const InputDecoration(
                    labelText: 'Patient id (optional)',
                    helperText: "For a patient's own account",
                  ),
                  autocorrect: false,
                ),
                const SizedBox(height: 12),
                const Text(
                  'The account waits 12 hours for its owner. They set '
                  'their own password on this screen, with "I have a new '
                  'account", and show you a code to approve.',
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
              key: const Key('new-ok'),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Create'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final session = widget.session.session;
    if (session == null) return;
    await _act(
      (c) => c.create(
        session,
        username: username.text.trim(),
        role: role,
        patient: patient.text.trim(),
      ),
      'Account ${username.text.trim()} created. It waits for its owner.',
    );
  }

  Future<void> _open(Account a) async {
    final session = widget.session.session;
    if (session == null) return;
    final choice = await showModalBottomSheet<_Action>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(a.username),
              subtitle: Text(_status(a)),
            ),
            if (a.awaitingOwner && a.passwordSent)
              _actionTile(
                context,
                _Action.approve,
                Icons.verified,
                'Approve the password, with their code',
              ),
            if (a.username != session.username)
              _actionTile(
                context,
                _Action.reset,
                Icons.lock_reset,
                'Reset the password',
              ),
            if (a.locked)
              _actionTile(context, _Action.unlock, Icons.lock_open, 'Unlock'),
            _actionTile(
              context,
              a.active ? _Action.off : _Action.on,
              a.active ? Icons.person_off : Icons.person,
              a.active ? 'Switch off' : 'Switch on',
            ),
            _actionTile(context, _Action.role, Icons.badge, 'Change the role'),
            _actionTile(
              context,
              _Action.addPeople,
              Icons.group_add,
              a.canAddPeople
                  ? 'Stop them adding people'
                  : 'Let them add people',
            ),
            _actionTile(
              context,
              _Action.scopes,
              Icons.tune,
              'Change the permissions',
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    switch (choice) {
      case _Action.approve:
        final code = await _ask('Their code', 'The 8 letters they were shown');
        if (code == null) return;
        await _act(
          (c) => c.approve(session, a.id, code),
          'Approved. ${a.username} can sign in.',
        );
      case _Action.reset:
        if (!await confirmAction(
          context,
          'Reset the password of ${a.username}?',
          'Their password stops working and every session of theirs ends. '
              'They set a new one here and show you a code.',
        )) {
          return;
        }
        await _act(
          (c) => c.reset(session, a.id),
          'Reset. ${a.username} waits for its owner.',
        );
      case _Action.unlock:
        await _act((c) => c.unlock(session, a.id), '${a.username} unlocked.');
      case _Action.off:
        if (!await confirmAction(
          context,
          'Switch off ${a.username}?',
          'They cannot sign in, and every session of theirs ends.',
        )) {
          return;
        }
        await _act(
          (c) => c.setActive(session, a.id, active: false),
          '${a.username} switched off.',
        );
      case _Action.on:
        await _act(
          (c) => c.setActive(session, a.id, active: true),
          '${a.username} switched on.',
        );
      case _Action.role:
        final role = await _pickRole(a.role);
        if (role == null || role == a.role) return;
        await _act(
          (c) => c.setRole(session, a.id, role),
          '${a.username} is now ${_roleName(role)}.',
        );
      case _Action.addPeople:
        final allow = !a.canAddPeople;
        if (!await confirmAction(
          context,
          allow
              ? 'Let ${a.username} add people?'
              : 'Stop ${a.username} adding people?',
          '$_canAddPeopleMeans. Their sessions end; their phone signs in '
          'again by itself.',
        )) {
          return;
        }
        await _act(
          (c) => c.setCanAddPeople(session, a.id, canAddPeople: allow),
          allow
              ? '${a.username} can add people.'
              : '${a.username} can no longer add people.',
        );
      case _Action.scopes:
        await _editScopes(a);
    }
  }

  Widget _actionTile(
    BuildContext context,
    _Action action,
    IconData icon,
    String label,
  ) =>
      ListTile(
        key: Key('action-${action.name}'),
        leading: Icon(icon),
        title: Text(label),
        onTap: () => Navigator.of(context).pop(action),
      );

  Future<String?> _ask(String title, String hint) {
    final field = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextField(
          key: const Key('ask-field'),
          controller: field,
          autocorrect: false,
          textCapitalization: TextCapitalization.characters,
          decoration: InputDecoration(hintText: hint),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('ask-ok'),
            onPressed: () => Navigator.of(context).pop(field.text.trim()),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<String?> _pickRole(String current) => showDialog<String>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('Role'),
          children: [
            for (final r in DeviceConsole.roles)
              SimpleDialogOption(
                key: Key('role-$r'),
                onPressed: () => Navigator.of(context).pop(r),
                child: Text(
                  r == current ? '${_roleName(r)} (now)' : _roleName(r),
                ),
              ),
          ],
        ),
      );

  /// Permissions are SMART scopes, one per line; empty returns the account
  /// to its role's own.
  Future<void> _editScopes(Account a) async {
    final session = widget.session.session;
    if (session == null) return;
    final field = TextEditingController(text: a.scopes.join('\n'));
    final result = await showDialog<List<String>?>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Permissions of ${a.username}'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'One per line, as SMART scopes (for example '
                "user/Patient.rs). Leave empty for the role's own.",
              ),
              TextField(
                key: const Key('scopes-field'),
                controller: field,
                maxLines: 8,
                autocorrect: false,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('scopes-ok'),
            onPressed: () => Navigator.of(context).pop(
              field.text
                  .split('\n')
                  .map((s) => s.trim())
                  .where((s) => s.isNotEmpty)
                  .toList(),
            ),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (result == null) return;
    await _act(
      (c) => c.setScopes(session, a.id, result.isEmpty ? null : result),
      'Permissions of ${a.username} changed.',
    );
  }
}

enum _Action { approve, reset, unlock, off, on, role, addPeople, scopes }

/// What an action kept for another administrator says.
const _waitsForAnother =
    'Asked. Another administrator approves it before it is made; it waits '
    'under "Waiting for another administrator" for 24 hours.';

/// Who asked for [c], when, and when it ends unapproved.
String askedLine(PendingAdminChange c) {
  final at = c.requestedAt;
  final ends = c.endsAt;
  return [
    'Asked by ${c.requestedBy}',
    if (at != null) 'at ${clock(at)}',
    if (ends != null) 'ends ${clock(ends)}',
  ].join(' ');
}

/// The ability's name, as Scarab names it on the phone (Grey 2026-12-14:
/// "Can add people and set PINs"; PINs are the phone's own).
const _canAddPeople = 'Can add people';

/// What the ability lets them do here (Grey 2026-12-26).
const _canAddPeopleMeans =
    "Adds other people's staff records and changes their occupation and "
    'specialty, from their phone. It does not let them remove a staff '
    'record';

String _roleName(String role) => switch (role) {
      'admin' => 'Administrator',
      'clinician' => 'Clinician',
      'registration' => 'Registration',
      'readonly' => 'Read only',
      _ => role,
    };

/// One line: role, and anything that needs attention. Times in 24-hour form
/// on the phone's clock (clinical apps use the 24-hour clock everywhere).
String _status(Account a) {
  final parts = <String>[_roleName(a.role)];
  if (a.canAddPeople) parts.add('can add people');
  if (!a.active) parts.add('switched off');
  if (a.locked) parts.add('locked');
  if (a.awaitingOwner) {
    parts.add(
      a.passwordSent
          ? 'password sent, waiting for your approval'
          : 'waiting for its owner until ${clock(a.awaitingOwnerUntil!)}',
    );
  }
  if (a.patient != null) parts.add('patient ${a.patient}');
  return parts.join(' · ');
}

/// `yyyy-MM-dd HH:mm`, local time.
String clock(DateTime t) {
  final l = t.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${l.year}-${two(l.month)}-${two(l.day)} '
      '${two(l.hour)}:${two(l.minute)}';
}
