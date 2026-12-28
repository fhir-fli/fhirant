import 'dart:async';
import 'dart:io';

import 'package:fhirant/src/screens/onboarding_screen.dart';
import 'package:fhirant/src/services/lost_picks.dart';
import 'package:fhirant/src/state/server_state.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

/// The app once the records may be shown: the introduction until it is
/// finished, then [dashboard].
///
/// [showIntro] is owned above the gate (main.dart keeps it with the
/// server's state): the gate takes this widget away whenever the sign-in
/// ends, and builds a new one at the next sign-in, so a flag kept here
/// would start over from its value at app start, and the introduction
/// would show again after the first Secure sign-in (OnePlus CPH2749,
/// 2026-12-09).
class AppShell extends StatefulWidget {
  const AppShell({
    required this.showIntro,
    required this.dashboard,
    super.key,
  });

  /// Whether the introduction still shows; set false when it is finished.
  final ValueNotifier<bool> showIntro;

  /// The screen after the introduction.
  final Widget dashboard;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A pick's result can reach a restarted app after the start-up sweep
    // (lost_picks.dart).
    if (state == AppLifecycleState.resumed) unawaited(discardLostPicksNow());
    if (Platform.isIOS && state == AppLifecycleState.paused) {
      unawaited(context.read<ServerState>().stopServer(byUser: false));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Both screens stay inside the ServerState provider (this subtree). On
    // completion we swap in place rather than pushing a new route, which would
    // land outside the provider scope.
    return ValueListenableBuilder<bool>(
      valueListenable: widget.showIntro,
      builder: (context, showIntro, _) {
        var home = showIntro
            ? OnboardingScreen(
                onComplete: () => widget.showIntro.value = false,
              )
            : widget.dashboard;
        if (Platform.isAndroid) {
          home = WithForegroundTask(child: home);
        }
        return home;
      },
    );
  }
}
