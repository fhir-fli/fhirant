import 'package:fhirant/src/screens/gate_screen.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

/// The gate's screen until the records may be shown ([StoreGate]), then
/// [app], which is built only then.
///
/// When the gate closes again (the sign-in ended), every screen pushed over
/// the app (the records, Administration) is taken off the navigator: those
/// sit above this one, and would otherwise stay showing over the sign-in.
/// A recovery code the gate holds is shown once over the app.
class Gated extends StatefulWidget {
  const Gated({required this.app, super.key});
  final WidgetBuilder app;

  @override
  State<Gated> createState() => _GatedState();
}

class _GatedState extends State<Gated> {
  bool _wasOpen = false;
  bool _showingCode = false;
  bool _showingProblem = false;

  @override
  Widget build(BuildContext context) {
    final gate = context.watch<StoreGate>();
    if (gate.state != GateState.open) {
      if (_wasOpen) {
        _wasOpen = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
        });
      }
      return GateScreen(gate: gate);
    }
    _wasOpen = true;
    final code = gate.recoveryCodeToShow;
    if (code != null && !_showingCode) {
      _showingCode = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await showRecoveryCode(context, code);
        _showingCode = false;
        gate.recoveryCodeShown();
      });
    }
    final problem = gate.lockProblem;
    if (problem != null && !_showingProblem) {
      _showingProblem = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Not locked'),
            content: Text(problem),
            actions: [
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('OK'),
              ),
            ],
          ),
        );
        _showingProblem = false;
        gate.lockProblemShown();
      });
    }
    return widget.app(context);
  }
}
