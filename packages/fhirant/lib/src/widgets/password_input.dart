import 'package:material_ui/material_ui.dart';

/// A password box with Show and Hide.
///
/// NIST SP 800-63B-4 §3.1.1.2 (as scarab's PasswordField cites it, read
/// 2026-11-29 at pages.nist.gov/800-63-4/sp800-63b/authenticators/):
/// verifiers "SHOULD offer an option to display the password" while it is
/// typed, and "SHALL allow the use of password managers and autofill", so
/// the box carries an autofill hint and allows paste. Hidden at first.
class PasswordInput extends StatefulWidget {
  const PasswordInput({
    required this.controller,
    required this.label,
    this.helperText,
    this.helperMaxLines,
    this.newPassword = false,
    this.autofocus = false,
    this.onSubmitted,
    super.key,
  });

  final TextEditingController controller;
  final String label;
  final String? helperText;
  final int? helperMaxLines;

  /// A password being chosen, not one being typed to sign in: tells the
  /// password manager which to offer.
  final bool newPassword;
  final bool autofocus;
  final ValueChanged<String>? onSubmitted;

  @override
  State<PasswordInput> createState() => _PasswordInputState();
}

class _PasswordInputState extends State<PasswordInput> {
  bool _show = false;

  @override
  Widget build(BuildContext context) => TextField(
        controller: widget.controller,
        obscureText: !_show,
        autocorrect: false,
        enableSuggestions: false,
        autofocus: widget.autofocus,
        keyboardType: TextInputType.visiblePassword,
        autofillHints: [
          if (widget.newPassword)
            AutofillHints.newPassword
          else
            AutofillHints.password,
        ],
        onSubmitted: widget.onSubmitted,
        decoration: InputDecoration(
          labelText: widget.label,
          helperText: widget.helperText,
          helperMaxLines: widget.helperMaxLines,
          suffixIcon: IconButton(
            key: const Key('password-show'),
            icon: Icon(_show ? Icons.visibility_off : Icons.visibility),
            tooltip: _show ? 'Hide' : 'Show',
            onPressed: () => setState(() => _show = !_show),
          ),
        ),
      );
}
