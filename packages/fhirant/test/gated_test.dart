import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:fhirant/src/screens/gated.dart';
import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import 'support/fake_vault.dart';

class _MemoryStash implements PlainKeyStash {
  String? key;

  @override
  Future<String?> read() async => key;

  @override
  Future<void> write(String k) async => key = k;

  @override
  Future<void> delete() async => key = null;
}

/// In Secure mode nothing of the records shows before an administrator
/// signs in, and nothing stays showing after the sign-in ends.
void main() {
  const admin = 'admin-one';
  const adminPassword = 'Admin-own-pass-7q';

  late Directory docs;
  late StoreGate gate;

  /// Real work (the store, Argon2) runs outside the test's fake clock; this
  /// lets it run and pumps until [found] appears.
  Future<void> until(WidgetTester tester, Finder found) async {
    for (var i = 0; i < 400; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 25));
      if (found.evaluate().isNotEmpty) return;
    }
    fail('never appeared: $found');
  }

  testWidgets(
      'the records show only after an administrator signs in, and go when '
      'the sign-in ends', (tester) async {
    await tester.runAsync(() async {
      docs = await Directory.systemTemp.createTemp('gated');
      final stash = _MemoryStash();
      QueryExecutor opener(File file, String key) => NativeDatabase(file);
      final seed = DatabaseService(
        stash: stash,
        documents: () async => docs,
        opener: opener,
      );
      await seed.initialize();
      await AdminProvisioning.createInitialAdmin(seed.db, admin, adminPassword);
      await seed.close();
      gate = StoreGate(
        database: DatabaseService(
          stash: stash,
          documents: () async => docs,
          opener: opener,
        ),
        locks: StoreLocks(Directory('${docs.path}/locks'), FakeVault()),
        secure: true,
        breachedPasswords: null,
        openConsole: (gate) async => DeviceConsole(
          gate.database.db,
          jwtSecret: 'app-test-secret',
          breachedPasswords: null,
          passwordWatch: gate,
        ),
      );
      await gate.start();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: ChangeNotifierProvider.value(
          value: gate,
          child: Gated(
            app: (context) => Scaffold(
              body: FilledButton(
                key: const Key('open-records'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => const Scaffold(body: Text('a record')),
                  ),
                ),
                child: const Text('Records'),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byKey(const Key('gate-sign-in')), findsOneWidget);
    expect(find.byKey(const Key('open-records')), findsNothing);

    await tester.enterText(find.byKey(const Key('gate-username')), admin);
    await tester.enterText(
      find.byKey(const Key('gate-password')),
      adminPassword,
    );
    // The password is hidden as typed, and can be shown (NIST SP
    // 800-63B-4 §3.1.1.2).
    final box = find.descendant(
      of: find.byKey(const Key('gate-password')),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(box).obscureText, isTrue);
    await tester.tap(
      find.descendant(
        of: find.byKey(const Key('gate-password')),
        matching: find.byKey(const Key('password-show')),
      ),
    );
    await tester.pump();
    expect(tester.widget<EditableText>(box).obscureText, isFalse);
    await tester.tap(find.byKey(const Key('gate-sign-in')));
    // The first sign-in locks the store and shows its recovery code once.
    await until(tester, find.byKey(const Key('recovery-code')));
    // One code, kept by someone who does not run the server day to day
    // (Microsoft Entra emergency access guidance: keep it away from any one
    // administrator; every use raises an alert).
    expect(
      find.textContaining('someone who does not run this server'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Every use is recorded in the access log'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('recovery-code-written')));
    await tester.pumpAndSettle();
    expect(gate.recoveryCodeToShow, isNull);

    await tester.tap(find.byKey(const Key('open-records')));
    await tester.pumpAndSettle();
    expect(find.text('a record'), findsOneWidget);

    await tester.runAsync(
      () => gate.session!.end('Signed out when the app left the screen.'),
    );
    await tester.pumpAndSettle();
    expect(find.text('a record'), findsNothing);
    expect(find.byKey(const Key('open-records')), findsNothing);
    expect(find.byKey(const Key('gate-sign-in')), findsOneWidget);
    expect(
      find.text('Signed out when the app left the screen.'),
      findsOneWidget,
    );

    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.runAsync(() async {
      await gate.database.close();
      gate.dispose();
      await docs.delete(recursive: true);
    });
  });
}
