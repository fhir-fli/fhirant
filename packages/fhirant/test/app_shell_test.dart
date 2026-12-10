import 'dart:io';

import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
import 'package:fhirant/src/screens/app_shell.dart';
import 'package:fhirant/src/screens/gated.dart';
import 'package:fhirant/src/services/database_service.dart';
import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/state/store_gate.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// The introduction shows once. The gate rebuilds the app at every
/// sign-in, so a finished introduction must not come back with it.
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
      'the introduction, once finished, does not show again at the next '
      'sign-in', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final showIntro = ValueNotifier<bool>(true);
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
            app: (context) => AppShell(
              showIntro: showIntro,
              dashboard: const Text('the dashboard'),
            ),
          ),
        ),
      ),
    );

    Future<void> signIn() async {
      await tester.enterText(find.byKey(const Key('gate-username')), admin);
      await tester.enterText(
        find.byKey(const Key('gate-password')),
        adminPassword,
      );
      await tester.tap(find.byKey(const Key('gate-sign-in')));
    }

    await signIn();
    await until(tester, find.byKey(const Key('recovery-code')));
    await tester.tap(find.byKey(const Key('recovery-code-written')));
    await tester.pumpAndSettle();

    // The introduction: two pages, then Get Started.
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Get Started'));
    await until(tester, find.text('the dashboard'));

    await tester.runAsync(() => gate.session!.end('Signed out.'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('gate-sign-in')), findsOneWidget);

    await signIn();
    await until(tester, find.byType(AppShell));
    await tester.pumpAndSettle();
    expect(find.text('Get Started'), findsNothing);
    expect(find.text('Next'), findsNothing);
    expect(find.text('the dashboard'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }
    await tester.runAsync(() async {
      // Still signed in: sign out while the store is open.
      await gate.session!.end();
      await gate.database.close();
      gate.dispose();
      await docs.delete(recursive: true);
    });
  });
}
