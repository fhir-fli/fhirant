import 'dart:async';

import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant/src/widgets/password_input.dart';
import 'package:material_ui/material_ui.dart';

/// The way in, in Secure mode: nothing of the records shows until an
/// administrator signs in ([StoreGate]).
class GateScreen extends StatelessWidget {
  const GateScreen({required this.gate, super.key});
  final StoreGate gate;

  @override
  Widget build(BuildContext context) {
    final body = switch (gate.state) {
      GateState.locked || GateState.signIn => _SignInForm(gate: gate),
      GateState.recovering => _RecoveryForm(gate: gate),
      GateState.needsAdministrator => _FirstAdministratorForm(gate: gate),
      GateState.unopenable => const _Unopenable(),
      GateState.open => const SizedBox.shrink(),
    };
    return Scaffold(
      appBar: AppBar(title: const Text('FHIR ANT'), centerTitle: true),
      body: SafeArea(child: body),
    );
  }
}

class _SignInForm extends StatefulWidget {
  const _SignInForm({required this.gate});
  final StoreGate gate;

  @override
  State<_SignInForm> createState() => _SignInFormState();
}

class _SignInFormState extends State<_SignInForm> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    setState(() => _busy = true);
    await widget.gate.signIn(_username.text.trim(), _password.text);
    if (!mounted) return;
    _password.clear();
    setState(() => _busy = false);
  }

  Future<void> _useRecoveryCode() async {
    final code = TextEditingController();
    final entered = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Open with the recovery code'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'For when no administrator can sign in. The code was shown '
              'once, when the records were first locked on this phone. '
              'Next you give an administrator a new password.',
            ),
            TextField(
              key: const Key('gate-recovery-code'),
              controller: code,
              decoration: const InputDecoration(labelText: 'Recovery code'),
              autocorrect: false,
              textCapitalization: TextCapitalization.characters,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('gate-recovery-ok'),
            onPressed: () => Navigator.of(context).pop(code.text),
            child: const Text('Open'),
          ),
        ],
      ),
    );
    code.dispose();
    if (entered == null || !mounted) return;
    setState(() => _busy = true);
    await widget.gate.recover(entered);
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final gate = widget.gate;
    final closed = gate.state == GateState.locked;
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        Text(
          closed
              ? 'The records on this phone are locked. An administrator '
                  'opens them with their password, then the code that '
                  'unlocks this phone.'
              : 'Sign in as an administrator to see this server.',
          key: const Key('gate-intro'),
        ),
        const SizedBox(height: 16),
        TextField(
          key: const Key('gate-username'),
          controller: _username,
          decoration: const InputDecoration(labelText: 'Username'),
          autocorrect: false,
        ),
        PasswordInput(
          key: const Key('gate-password'),
          controller: _password,
          label: 'Password',
          onSubmitted: (_) => _busy ? null : _signIn(),
        ),
        if (gate.message != null) ...[
          const SizedBox(height: 12),
          Text(
            gate.message!,
            key: const Key('gate-message'),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 16),
        FilledButton(
          key: const Key('gate-sign-in'),
          onPressed: _busy ? null : _signIn,
          child: const Text('Sign in'),
        ),
        if (closed && gate.locks.hasRecovery) ...[
          const SizedBox(height: 24),
          TextButton(
            key: const Key('gate-use-recovery'),
            onPressed: _busy ? null : _useRecoveryCode,
            child: const Text('No administrator can sign in'),
          ),
        ],
      ],
    );
  }
}

class _RecoveryForm extends StatefulWidget {
  const _RecoveryForm({required this.gate});
  final StoreGate gate;

  @override
  State<_RecoveryForm> createState() => _RecoveryFormState();
}

class _RecoveryFormState extends State<_RecoveryForm> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _again = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _again.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_password.text != _again.text) {
      setState(() => _error = 'The two passwords differ.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final refused =
        await widget.gate.finishRecovery(_username.text, _password.text);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = refused;
    });
  }

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const Text(
            'The recovery code opened the records. Give an administrator '
            'account a new password; it signs in at once, and a new '
            'recovery code replaces the one just used. This is recorded in '
            'the access log.',
          ),
          TextField(
            key: const Key('recovery-username'),
            controller: _username,
            decoration:
                const InputDecoration(labelText: "Administrator's username"),
            autocorrect: false,
          ),
          PasswordInput(
            key: const Key('recovery-password'),
            controller: _password,
            label: 'New password',
            helperText: 'At least 12 characters',
            newPassword: true,
          ),
          PasswordInput(
            key: const Key('recovery-again'),
            controller: _again,
            label: 'New password again',
            newPassword: true,
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              key: const Key('recovery-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('recovery-ok'),
            onPressed: _busy ? null : _submit,
            child: const Text('Set the password and sign in'),
          ),
        ],
      );
}

class _FirstAdministratorForm extends StatefulWidget {
  const _FirstAdministratorForm({required this.gate});
  final StoreGate gate;

  @override
  State<_FirstAdministratorForm> createState() =>
      _FirstAdministratorFormState();
}

class _FirstAdministratorFormState extends State<_FirstAdministratorForm> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _again = TextEditingController();
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _again.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_password.text != _again.text) {
      setState(() => _error = 'The two passwords differ.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final refused =
        await widget.gate.createAdministrator(_username.text, _password.text);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _error = refused ?? widget.gate.message;
    });
  }

  @override
  Widget build(BuildContext context) => ListView(
        padding: const EdgeInsets.all(24),
        children: [
          const Text(
            'Secure mode needs an administrator. Their password, with the '
            'code that unlocks this phone, opens the records.',
          ),
          TextField(
            key: const Key('first-admin-username'),
            controller: _username,
            decoration: const InputDecoration(labelText: 'Username'),
            autocorrect: false,
          ),
          PasswordInput(
            key: const Key('first-admin-password'),
            controller: _password,
            label: 'Password',
            helperText: 'At least 12 characters',
            newPassword: true,
          ),
          PasswordInput(
            key: const Key('first-admin-again'),
            controller: _again,
            label: 'Password again',
            newPassword: true,
          ),
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(
              _error!,
              key: const Key('first-admin-error'),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('first-admin-ok'),
            onPressed: _busy ? null : _submit,
            child: const Text('Create and sign in'),
          ),
        ],
      );
}

class _Unopenable extends StatelessWidget {
  const _Unopenable();

  @override
  Widget build(BuildContext context) => const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'The records on this phone cannot be opened: the key that '
            'opens them is gone, and there is no lock or recovery code for '
            'them. Restore a backup on a new install to read them again.',
            textAlign: TextAlign.center,
          ),
        ),
      );
}

/// Shows the recovery code once, until the person says it is written down.
Future<void> showRecoveryCode(BuildContext context, String code) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Write down the recovery code'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              RecoveryCode.format(code),
              key: const Key('recovery-code'),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 12),
            const Text(
              'If every administrator forgets their password, this code '
              'and the code that unlocks this phone are the only way to '
              'open the records. Whoever holds both can take over any '
              'administrator account, so give the paper, sealed, to '
              'someone who does not run this server day to day, and keep '
              'it away from the phone. Every use is recorded in the access '
              'log. It is not shown again.',
            ),
          ],
        ),
        actions: [
          FilledButton(
            key: const Key('recovery-code-written'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('I have written it down'),
          ),
        ],
      ),
    );
