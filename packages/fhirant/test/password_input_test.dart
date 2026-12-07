import 'package:fhirant/src/widgets/password_input.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// NIST SP 800-63B-4 §3.1.1.2: a password box offers to show what is
/// typed, and lets a password manager fill it.
void main() {
  Future<TextEditingController> pumpBox(
    WidgetTester tester, {
    bool newPassword = false,
  }) async {
    final controller = TextEditingController(text: 'secret-pass-12');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PasswordInput(
            controller: controller,
            label: 'Password',
            newPassword: newPassword,
          ),
        ),
      ),
    );
    return controller;
  }

  EditableText field(WidgetTester tester) =>
      tester.widget<EditableText>(find.byType(EditableText));

  testWidgets('hidden at first; Show shows it, Hide hides it again',
      (tester) async {
    await pumpBox(tester);
    expect(field(tester).obscureText, isTrue);
    expect(find.byTooltip('Show'), findsOneWidget);

    await tester.tap(find.byKey(const Key('password-show')));
    await tester.pump();
    expect(field(tester).obscureText, isFalse);
    expect(find.byTooltip('Hide'), findsOneWidget);

    await tester.tap(find.byKey(const Key('password-show')));
    await tester.pump();
    expect(field(tester).obscureText, isTrue);
  });

  testWidgets('a password manager is told which password it is',
      (tester) async {
    await pumpBox(tester);
    expect(field(tester).autofillHints, [AutofillHints.password]);
    await pumpBox(tester, newPassword: true);
    expect(field(tester).autofillHints, [AutofillHints.newPassword]);
  });

  testWidgets('no spelling help: the keyboard learns nothing from it',
      (tester) async {
    await pumpBox(tester);
    expect(field(tester).autocorrect, isFalse);
    expect(field(tester).enableSuggestions, isFalse);
  });
}
