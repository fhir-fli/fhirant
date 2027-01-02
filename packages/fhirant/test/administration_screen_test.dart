import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:drift/native.dart';
import 'package:fhir_r4/fhir_r4.dart' as fhir;
import 'package:fhirant/src/screens/administration_screen.dart';
import 'package:fhirant/src/widgets/apps_view.dart';
import 'package:fhirant/src/widgets/search_index_view.dart';
import 'package:fhirant_crypto/fhirant_crypto.dart'
    show certificateDer, generateTlsIdentity;
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/fhirant_server.dart';
import 'package:fhirant_server/src/auth/device_identity.dart';
import 'package:fhirant_server/src/utils/smart_scopes.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;

/// The Administration section on the phone, against a real store and the
/// server's own routes (`DeviceConsole`): what an administrator used to need
/// the command line for (Grey 2026-11-21).
void main() {
  const adminName = 'admin-one';
  const adminPassword = 'Admin-own-pass-7q';
  const nursePassword = 'Nurse-own-pass-7q';

  late FhirAntDb db;
  late SyncJobs syncJobs;
  // A sync peer is https (HIPAA R16): the other server here serves this
  // self-signed identity, and the console trusts it alone.
  final peerTls = generateTlsIdentity();
  final peerPin =
      sha256.convert(certificateDer(peerTls.certificatePem)).toString();

  Future<DeviceConsole> open() async => DeviceConsole(
        db,
        jwtSecret: 'app-test-secret',
        syncJobs: syncJobs,
        breachedPasswords: null,
      );

  /// Real work (the store, Argon2) runs outside the test's fake clock; this
  /// lets it run and pumps until [found] appears.
  Future<void> until(WidgetTester tester, Finder found) async {
    for (var i = 0; i < 400; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      // Fake time moves too: the audit queue's tick and the messages'
      // timers run on it.
      await tester.pump(const Duration(milliseconds: 25));
      if (found.evaluate().isNotEmpty) return;
    }
    fail('never appeared: $found');
  }

  /// Opens the Administration tab [key]. Five tabs scroll sideways on a
  /// phone's width, so the tab is brought into view first.
  Future<void> openTab(WidgetTester tester, String key) async {
    await tester.ensureVisible(find.byKey(Key(key)));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key(key)));
  }

  /// Reads the store from the test body. The screen's own store work
  /// (its audit queue runs on the fake clock) runs in the test's fake zone,
  /// and drift releases its lock through a microtask in the zone that took
  /// it (drift 2.34.3 `utils/synchronized.dart`, whose comment names this
  /// case), so a read awaited in one `runAsync` waited forever behind a
  /// statement the screen had started (measured 2026-12-05, fhir_db 0.16.5:
  /// the app-registration test, every run). The read runs outside the
  /// fake zone, and the fake zone is pumped while it waits.
  Future<T> fromStore<T>(WidgetTester tester, Future<T> Function() read) async {
    late final Future<T> pending;
    var done = false;
    await tester.runAsync(() async {
      pending = read()..whenComplete(() => done = true).ignore();
    });
    for (var i = 0; i < 400 && !done; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 25));
    }
    if (!done) fail('the store did not answer within 400 rounds');
    return (await tester.runAsync(() => pending)) as T;
  }

  /// Closes the screen (it signs out) and lets what it queued finish,
  /// before the store closes.
  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  Future<void> pumpScreen(
    WidgetTester tester, {
    Duration idleLimit = const Duration(hours: 1),
    ServerAddress? Function()? ownAddress,
  }) async {
    await tester.binding.setSurfaceSize(const Size(412, 915));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: AdministrationScreen(
          openConsole: open,
          idleLimit: idleLimit,
          ownAddress: ownAddress,
        ),
      ),
    );
  }

  Future<void> signIn(WidgetTester tester, String name, String pw) async {
    await tester.enterText(find.byKey(const Key('sign-in-username')), name);
    await tester.enterText(find.byKey(const Key('sign-in-password')), pw);
    await tester.tap(find.byKey(const Key('sign-in')));
  }

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
    await AdminProvisioning.createInitialAdmin(db, adminName, adminPassword);
    syncJobs = SyncJobs();
  });

  tearDown(() => db.close());

  /// A second administrator who counts, `admin-two`.
  Future<void> secondAdministrator() => db.createUser(
        username: 'admin-two',
        passwordHash: 'x',
        salt: 'y',
        role: 'admin',
      );

  testWidgets('an administrator signs in and sees the accounts',
      (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('account-$adminName')));
    expect(find.text('Administrator'), findsOneWidget);
    await finish(tester);
  });

  testWidgets(
      "a phone's person waits on the Accounts tab; approving makes their "
      'account, refusing does not, and a refusal can be undone',
      (tester) async {
    const amina = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-111111111111';
    const okot = 'urn:uuid:6f1c2c1e-0f0a-4c3b-9d0e-222222222222';
    const ward3 = 'urn:uuid:aaaaaaaa-0000-4000-8000-000000000001';
    const ward5 = 'urn:uuid:aaaaaaaa-0000-4000-8000-000000000005';
    await tester.runAsync(() async {
      for (final (id, name) in [(ward3, 'Ward 3 phone'), (ward5, 'Ward 5')]) {
        await db.putOAuthClient(
          id,
          name: name,
          redirectUris: const [],
          jwks: '{"keys":[]}',
          systemScopes: const [auditForwardScope],
          device: true,
        );
      }
      for (final (id, name) in [(amina, 'Amina Okello'), (okot, 'Okot Ojok')]) {
        await db.askPersonOnPhone(id, ward3, name);
      }
      // One person asking from two phones: two rows.
      await db.askPersonOnPhone(amina, ward5, 'Amina Okello');
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('phone-person-$amina-$ward3')));
    expect(find.text('On Ward 3 phone'), findsNWidgets(2));
    expect(find.byKey(const Key('phone-person-$amina-$ward5')), findsOne);

    await tester.tap(find.byKey(const Key('phone-person-$amina-$ward3')));
    await tester.pumpAndSettle();
    expect(find.text('Let Amina Okello sync from Ward 3 phone?'), findsOne);
    await tester.tap(find.byKey(const Key('phone-person-can-add-people')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('phone-person-approve')));
    await until(tester, find.byKey(const Key('account-Amina Okello')));
    expect(find.byKey(const Key('phone-person-$amina-$ward3')), findsNothing);

    await tester.tap(find.byKey(const Key('phone-person-$okot-$ward3')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('phone-person-refuse')));
    await until(tester, find.text('Okot Ojok was refused on Ward 3 phone.'));
    await until(tester, find.text('On Ward 3 phone. Refused.'));
    final made = await fromStore(tester, () => db.getUserByPersonId(amina));
    expect(made!.username, 'Amina Okello');
    expect(made.role, 'clinician');
    expect(made.canAddPeople, isTrue);
    expect(await fromStore(tester, () => db.getUserByPersonId(okot)), isNull);

    // A refusal is changed by approving.
    await tester.tap(find.byKey(const Key('phone-person-$okot-$ward3')));
    await tester.pumpAndSettle();
    expect(find.text('Keep refused'), findsOne);
    await tester.tap(find.byKey(const Key('phone-person-approve')));
    await until(tester, find.byKey(const Key('account-Okot Ojok')));
    expect(find.byKey(const Key('phone-person-$okot-$ward3')), findsNothing);
    expect(
      (await fromStore(tester, () => db.getUserByPersonId(okot)))!.canAddPeople,
      isFalse,
    );
    await finish(tester);
  });

  testWidgets('a wrong password is refused with the sign-in answer',
      (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, 'not-the-password');
    await until(tester, find.text('Invalid username or password'));
    expect(find.byKey(const Key('new-account')), findsNothing);
    await finish(tester);
  });

  testWidgets(
      'create an account, the owner sets a password, the administrator '
      'approves it by code', (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('new-account')));

    await tester.tap(find.byKey(const Key('new-account')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('new-username')), 'nurse-a');
    await tester.tap(find.byKey(const Key('new-ok')));
    await until(tester, find.byKey(const Key('account-nurse-a')));
    expect(find.textContaining('waiting for its owner until'), findsOneWidget);

    // The owner, on the same phone.
    await tester.tap(find.byTooltip('Sign out'));
    await until(tester, find.byKey(const Key('set-my-password')));
    await tester.tap(find.byKey(const Key('set-my-password')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('fields-username')), 'nurse-a');
    await tester.enterText(find.byKey(const Key('fields-new')), nursePassword);
    await tester.enterText(
      find.byKey(const Key('fields-again')),
      nursePassword,
    );
    await tester.tap(find.byKey(const Key('fields-ok')));
    await until(tester, find.byKey(const Key('claim-code')));
    final code =
        (tester.widget(find.byKey(const Key('claim-code'))) as SelectableText)
            .data!;
    expect(code, matches(RegExp(r'^[A-Z]{4}-?[A-Z]{4}$')));
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    // The administrator approves.
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.textContaining('waiting for your approval'));
    await tester.tap(find.byKey(const Key('account-nurse-a')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('action-approve')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('ask-field')), code);
    await tester.tap(find.byKey(const Key('ask-ok')));
    await until(tester, find.text('Approved. nurse-a can sign in.'));

    // nurse-a signs in: not an administrator.
    await tester.tap(find.byTooltip('Sign out'));
    await until(tester, find.byKey(const Key('sign-in')));
    await signIn(tester, 'nurse-a', nursePassword);
    await until(tester, find.textContaining('Only an administrator'));
    await finish(tester);
  });

  testWidgets('switching off asks first, and the list says so', (tester) async {
    final console = await tester.runAsync(open);
    await tester.runAsync(() async {
      final s = (await console!.signIn(adminName, adminPassword)).value!;
      await console.create(s, username: 'nurse-b', role: 'clinician');
      await console.close();
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('account-nurse-b')));
    await tester.tap(find.byKey(const Key('account-nurse-b')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('action-off')));
    await tester.pumpAndSettle();
    expect(find.text('Switch off nurse-b?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await until(tester, find.textContaining('switched off'));
    await finish(tester);
  });

  testWidgets(
      'letting someone add people asks first, the list says so, and it can '
      'be undone', (tester) async {
    final console = await tester.runAsync(open);
    await tester.runAsync(() async {
      final s = (await console!.signIn(adminName, adminPassword)).value!;
      await console.create(s, username: 'nurse-c', role: 'clinician');
      await console.close();
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('account-nurse-c')));
    expect(find.textContaining('can add people'), findsNothing);
    await tester.tap(find.byKey(const Key('account-nurse-c')));
    await tester.pumpAndSettle();
    expect(find.text('Let them add people'), findsOne);
    await tester.tap(find.byKey(const Key('action-addPeople')));
    await tester.pumpAndSettle();
    expect(find.text('Let nurse-c add people?'), findsOne);
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await until(tester, find.text('nurse-c can add people.'));
    await until(tester, find.textContaining('Clinician · can add people'));
    expect(
      (await fromStore(tester, () => db.getUserByUsername('nurse-c')))!
          .canAddPeople,
      isTrue,
    );
    await tester.tap(find.byKey(const Key('account-nurse-c')));
    await tester.pumpAndSettle();
    expect(find.text('Stop them adding people'), findsOne);
    await tester.tap(find.byKey(const Key('action-addPeople')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await until(tester, find.text('nurse-c can no longer add people.'));
    expect(
      (await fromStore(tester, () => db.getUserByUsername('nurse-c')))!
          .canAddPeople,
      isFalse,
    );
    await finish(tester);
  });

  // Grey 2026-12-31: with two administrators, making another is asked for
  // by one and approved by the other.
  testWidgets(
      'with two administrators, making a clinician an administrator waits '
      'under "Waiting for another administrator"; the one who asked sees no '
      'Approve; the other approves it', (tester) async {
    const secondName = 'admin-two';
    const secondPassword = 'Second-own-pass-7q';
    await fromStore(tester, () async {
      final salt = PasswordHasher.generateSalt();
      await db.createUser(
        username: secondName,
        passwordHash: await PasswordHasher.hashPassword(secondPassword, salt),
        salt: salt,
        role: 'admin',
        scopes: jsonEncode(SmartScopeEnforcer.defaultScopesForRole('admin')),
      );
      await db.createUser(
        username: 'nurse-d',
        passwordHash: 'x',
        salt: 'y',
      );
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('account-nurse-d')));
    await tester.tap(find.byKey(const Key('account-nurse-d')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('action-role')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('role-admin')));
    await until(tester, find.textContaining('Another administrator approves'));
    await until(tester, find.text('Waiting for another administrator'));
    expect(find.text('Make nurse-d an administrator'), findsOneWidget);
    expect(
      (await fromStore(tester, () => db.getUserByUsername('nurse-d')))!.role,
      'clinician',
    );
    await tester.tap(find.text('Make nurse-d an administrator'));
    await tester.pumpAndSettle();
    expect(find.textContaining('You asked for this'), findsOneWidget);
    expect(find.byKey(const Key('admin-change-approve')), findsNothing);
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    await finish(tester);

    await pumpScreen(tester);
    await signIn(tester, secondName, secondPassword);
    await until(tester, find.text('Make nurse-d an administrator'));
    await tester.tap(find.text('Make nurse-d an administrator'));
    await tester.pumpAndSettle();
    expect(find.textContaining('$adminName asked for this'), findsOneWidget);
    await tester.tap(find.byKey(const Key('admin-change-approve')));
    await until(tester, find.text('Approved: done.'));
    expect(
      (await fromStore(tester, () => db.getUserByUsername('nurse-d')))!.role,
      'admin',
    );
    await until(tester, find.textContaining('Administrator'));
    expect(find.text('Waiting for another administrator'), findsNothing);
    await finish(tester);
  });

  // HIPAA review 2027-01-01: a second phone for a clinician waits for
  // their own yes.
  for (final yes in [true, false]) {
    testWidgets(
        'a clinician sees another phone asking to sign in as them, and says '
        '${yes ? 'yes' : 'no'}', (tester) async {
      const person = 'urn:uuid:00000000-0000-4000-8000-00000000000a';
      await fromStore(tester, () async {
        final salt = PasswordHasher.generateSalt();
        await db.putOAuthClient(
          'phone-2',
          name: 'Ward phone',
          redirectUris: const [],
          device: true,
        );
        await db.askPersonOnPhone(person, 'phone-1', 'Nurse Dee');
        await db.approvePersonPhone(
          person,
          'phone-1',
          passwordHash: await PasswordHasher.hashPassword(nursePassword, salt),
          salt: salt,
        );
        await db.askPersonOnPhone(person, 'phone-2', 'Nurse Dee');
        await secondAdministrator();
      });
      await pumpScreen(tester);
      await signIn(tester, adminName, adminPassword);
      final ask = find.byKey(const Key('phone-person-$person-phone-2'));
      await until(tester, ask);
      await tester.tap(ask);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('phone-person-approve')));
      await until(tester, find.text('Waiting for another administrator'));
      expect(
        find.text('Let the phone "Ward phone" sync as Nurse Dee'),
        findsOneWidget,
      );
      await finish(tester);

      await pumpScreen(tester);
      await signIn(tester, 'Nurse Dee', nursePassword);
      await until(
        tester,
        find.text('Let the phone "Ward phone" sync as Nurse Dee?'),
      );
      expect(find.textContaining('Asked by $adminName'), findsOneWidget);
      await tester.tap(find.text(yes ? 'Yes, it is mine' : 'No, refuse it'));
      await until(
        tester,
        find.text(yes ? 'Approved: done.' : 'Refused. Nothing changed.'),
      );
      expect(
        (await fromStore(tester, () => db.personPhone(person, 'phone-2')))!
            .status,
        yes ? PersonPhoneStatus.approved : PersonPhoneStatus.waiting,
      );
      expect(await fromStore(tester, db.adminChanges), isEmpty);
      await finish(tester);
    });
  }

  testWidgets('a change about the administrator signed in has no Cancel',
      (tester) async {
    await fromStore(tester, () async {
      await secondAdministrator();
      final me = (await db.getUserByUsername(adminName))!;
      await db.askAdminChange(
        kind: AdminChangeKind.active,
        targetKey: me.accountKey,
        targetName: adminName,
        detail: const {'active': false},
        by: (await db.getUserByUsername('admin-two'))!.accountKey,
        byName: 'admin-two',
      );
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    final row = find.text('Switch off $adminName, an administrator');
    await until(tester, row);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('admin-change-cancel')), findsNothing);
    expect(find.textContaining('It is about you'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await finish(tester);
  });

  testWidgets('the last administrator cannot switch itself off',
      (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('account-$adminName')));
    await tester.tap(find.byKey(const Key('account-$adminName')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('action-reset')), findsNothing);
    await tester.tap(find.byKey(const Key('action-off')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await until(tester, find.byType(SnackBar));
    expect(find.textContaining('switched off.'), findsNothing);
    await finish(tester);
  });

  testWidgets(
      'Sync now syncs with the receiving server stored here, signed in '
      'there as this server; no address is typed', (tester) async {
    // The test binding answers every HTTP request with 400 and sends
    // nothing; the other server here is real, on the loopback address.
    final mocked = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = mocked);
    final peerDb = FhirAntDb(NativeDatabase.memory());
    final peer = FhirAntServer(
      peerDb,
      jwtSecret: 'peer-secret',
      breachedPasswords: null,
    );
    final socket = (await tester.runAsync(() async {
      await peerDb.initialize();
      // The other server keeps this one's records: its administrator
      // registered it so.
      final identity = await DeviceIdentity.load(db);
      await peerDb.putOAuthClient(
        identity.clientId,
        name: 'The ground server',
        redirectUris: const [],
        jwks: jsonEncode(identity.publicJwks),
        systemScopes: const [auditForwardScope, deviceRecordsScope],
        device: true,
      );
      await peerDb.saveResource(
        fhir.Patient.fromJson({'resourceType': 'Patient', 'id': 'there'}),
      );
      // Saved twice here: the cloud server gets both versions.
      await db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'here',
          'gender': 'male',
        }),
      );
      await db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'here',
          'gender': 'female',
        }),
      );
      return shelf_io.serve(
        peer.createHandler(peer.createRouter()),
        InternetAddress.loopbackIPv4,
        0,
        securityContext: SecurityContext()
          ..useCertificateChainBytes(utf8.encode(peerTls.certificatePem))
          ..usePrivateKeyBytes(utf8.encode(peerTls.privateKeyPem)),
      );
    }))!;
    final peerUrl = 'https://127.0.0.1:${socket.port}';
    peer.baseUrl = peerUrl;
    addTearDown(() async {
      await socket.close(force: true);
      await peer.stop();
      await peerDb.close();
    });

    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-sync')));
    await openTab(tester, 'tab-sync');
    await until(tester, find.byKey(const Key('sync-none')));
    await tester.pumpAndSettle();
    // No cloud server set on the Access log tab: no automatic upload, and
    // nothing to sync with. There is no address to type here.
    expect(find.byKey(const Key('upload-off')), findsOneWidget);
    expect(
      tester
          .widget<FloatingActionButton>(find.byKey(const Key('new-sync')))
          .onPressed,
      isNull,
    );
    expect(find.byKey(const Key('sync-address')), findsNothing);

    // Set on the Access log tab; the Sync tab then syncs with it.
    await openTab(tester, 'tab-access-log');
    await until(tester, find.byKey(const Key('access-log-client-id')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('access-log-receiver')),
      peerUrl,
    );
    await tester.enterText(
      find.byKey(const Key('access-log-certificate')),
      peerPin,
    );
    await tester.tap(find.byKey(const Key('access-log-save')));
    await until(tester, find.byKey(const Key('access-log-waiting')));
    await openTab(tester, 'tab-sync');
    await until(tester, find.textContaining('records go to $peerUrl'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-sync')));
    await tester.pump();
    expect(find.byKey(const Key('sync-address')), findsNothing);
    await until(tester, find.byKey(const Key('sync-done')));
    expect(
      find.text('1 written to the other server, 1 written here.'),
      findsOneWidget,
    );
    expect(find.byKey(Key('peer-$peerUrl')), findsOneWidget);
    final both = await fromStore(
      tester,
      () async => [
        await db.getResource(fhir.R4ResourceType.Patient, 'there'),
        await peerDb.getResource(fhir.R4ResourceType.Patient, 'here'),
      ],
    );
    expect(both, everyElement(isNotNull));
    // The ground server's every version reaches the cloud server.
    final upThere = await fromStore(
      tester,
      () async => [
        for (final v in await peerDb.getResourceHistory(
          fhir.R4ResourceType.Patient,
          'here',
        ))
          v.toJson()['gender'],
      ],
    );
    expect(upThere.reversed, ['male', 'female']);
    await finish(tester);
  });

  testWidgets(
      'the Sync tab says where the automatic upload goes and why its last '
      'try did not get through (HIPAA R3)', (tester) async {
    const cloud = 'https://cloud.example.org';
    const why = 'Could not reach https://cloud.example.org (no network, or '
        'the server is down)';
    await fromStore(tester, () async {
      await db.setAuditForwardingReceiver(cloud);
      await db.recordRecordsUpload(cloud);
      await db.recordRecordsUpload(cloud, error: why);
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-sync')));
    await openTab(tester, 'tab-sync');
    await until(tester, find.byKey(const Key('upload-failed')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('records go to $cloud as soon as they change'),
      findsOneWidget,
    );
    expect(find.textContaining(why), findsOneWidget);
    expect(find.byKey(const Key('upload-through')), findsOneWidget);
    expect(find.byKey(const Key('upload-off')), findsNothing);
    await finish(tester);
  });

  testWidgets(
      'the Sync tab lists each value that lost to a later save, with both '
      'values, who and when; marking one reviewed takes it off',
      (tester) async {
    // Grey 2026-12-18: the main server lists each lost value for an
    // administrator to review, as ODK Central flags a parallel update.
    final ids = await fromStore(
      tester,
      () => db.addSyncClashes(
        [
          (
            key: 'Patient/p1',
            field: 'birthDate',
            keptFromBelow: false,
            below: '"1991-01-01"',
            above: '"1992-02-02"',
            belowAt: DateTime(2026, 12, 18, 9, 5).millisecondsSinceEpoch,
            aboveAt: DateTime(2026, 12, 18, 9, 7).millisecondsSinceEpoch,
            belowBy: 'Amina Okello',
            aboveBy: 'Okot Ojok',
            settledAt: null,
            sentBy: 'Ward 3 phone',
          ),
          (
            key: 'Condition/c1',
            field: 'clinicalStatus',
            keptFromBelow: true,
            below: '{"text":"resolved"}',
            above: '{"text":"remission"}',
            belowAt: null,
            aboveAt: null,
            belowBy: 'Person on A',
            aboveBy: null,
            settledAt: 'https://cloud.example.org',
            sentBy: null,
          ),
        ],
        at: DateTime.utc(2026, 12, 18, 10),
      ),
    );
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-sync')));
    await openTab(tester, 'tab-sync');
    await until(tester, find.byKey(const Key('sync-clashes')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('2 values lost to a later save'),
      findsOneWidget,
    );
    final p = find.byKey(Key('clash-${ids.first}'));
    await tester.ensureVisible(p);
    expect(
      find.descendant(of: p, matching: find.textContaining('Patient/p1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: p, matching: find.textContaining('birthDate')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: p,
        matching: find.textContaining('Kept: 1992-02-02, saved by Okot Ojok'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: p,
        matching:
            find.textContaining('Lost: 1991-01-01, saved by Amina Okello'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: p, matching: find.textContaining('Ward 3 phone')),
      findsOneWidget,
    );
    final c = find.byKey(Key('clash-${ids.last}'));
    await tester.ensureVisible(c);
    expect(
      find.descendant(
        of: c,
        matching: find.textContaining('Settled on https://cloud.example.org'),
      ),
      findsOneWidget,
    );
    // Who saved the value above is not recorded: it says so.
    expect(
      find.descendant(of: c, matching: find.textContaining('not recorded')),
      findsOneWidget,
    );

    await tester.ensureVisible(find.byKey(Key('clash-reviewed-${ids.first}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('clash-reviewed-${ids.first}')));
    await until(tester, find.textContaining('1 value lost to a later save'));
    expect(find.byKey(Key('clash-${ids.first}')), findsNothing);
    final reviewed = await fromStore(
      tester,
      () => db.syncClashes(reviewed: true),
    );
    expect(reviewed.single.id, ids.first);
    expect(reviewed.single.reviewedBy, adminName);
    await finish(tester);
  });

  testWidgets('with no lost value, the Sync tab says none waits for review',
      (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-sync')));
    await openTab(tester, 'tab-sync');
    await until(tester, find.byKey(const Key('sync-clashes')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('clashes-none')), findsOneWidget);
    await finish(tester);
  });

  testWidgets(
      'register an app, change its addresses, remove it '
      '(ASVS 5.0.0 V10.4.1)', (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-apps')));
    await openTab(tester, 'tab-apps');
    await until(tester, find.byKey(const Key('no-apps')));
    // The tab slides in; both tabs are built while it moves.
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('new-app')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('app-client-id')), 'scarab');
    await tester.enterText(find.byKey(const Key('app-name')), 'Scarab');
    await tester.enterText(
      find.byKey(const Key('app-addresses')),
      'https://scarab.example/cb\nhttp://127.0.0.1/cb',
    );
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.byKey(const Key('app-scarab')));
    var app = await fromStore<OAuthClient?>(
      tester,
      () => db.getOAuthClient('scarab'),
    );
    expect(app!.redirectUris, [
      'http://127.0.0.1/cb',
      'https://scarab.example/cb',
    ]);

    // A refused address is said, and nothing changes.
    await tester.tap(find.byKey(const Key('app-scarab')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('app-change')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('app-addresses')),
      'javascript:alert(1)',
    );
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.textContaining('is not allowed'));
    app = await fromStore<OAuthClient?>(
      tester,
      () => db.getOAuthClient('scarab'),
    );
    expect(app!.redirectUris, hasLength(2));

    await tester.tap(find.byKey(const Key('app-scarab')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('app-change')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('app-addresses')),
      'https://scarab.example/cb',
    );
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.text('scarab changed.'));
    app = await fromStore<OAuthClient?>(
      tester,
      () => db.getOAuthClient('scarab'),
    );
    expect(app!.redirectUris, ['https://scarab.example/cb']);

    await tester.tap(find.byKey(const Key('app-scarab')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('app-remove')));
    await tester.pumpAndSettle();
    expect(find.text('Remove Scarab?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-ok')));
    await until(tester, find.byKey(const Key('no-apps')));
    expect(
      await fromStore<OAuthClient?>(tester, () => db.getOAuthClient('scarab')),
      isNull,
    );
    await finish(tester);
  });

  testWidgets(
      "the Access log tab shows this phone's id and sets the receiving "
      'server (HIPAA 164.308(a)(1)(ii)(D))', (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-access-log')));
    await openTab(tester, 'tab-access-log');
    await until(tester, find.byKey(const Key('access-log-client-id')));
    await tester.pumpAndSettle();
    final shown = tester
        .widget<SelectableText>(find.byKey(const Key('access-log-client-id')))
        .data!;
    expect(shown, startsWith('urn:uuid:'));
    // No receiving server yet: nothing is sent and there is nothing to stop.
    expect(find.byKey(const Key('access-log-send')), findsNothing);

    await tester.enterText(
      find.byKey(const Key('access-log-receiver')),
      'https://main-server.example:8443',
    );
    await tester.enterText(
      find.byKey(const Key('access-log-certificate')),
      'AB:' * 31 + 'AB',
    );
    await tester.tap(find.byKey(const Key('access-log-save')));
    await until(tester, find.byKey(const Key('access-log-waiting')));
    final state = await fromStore<AuditForwarding?>(
      tester,
      () => db.auditForwarding(),
    );
    expect(state!.receiver, 'https://main-server.example:8443');
    expect(state.receiverCertificate, 'ab:' * 31 + 'ab');
    await finish(tester);
  });

  // Grey 2026-12-30: the receiving server is stored once; a change is one
  // administrator's ask and another's approval.
  testWidgets(
      'once a receiving server is set, Save asks for the change and '
      'changes nothing; the one who asked cannot approve it; another '
      'administrator does', (tester) async {
    const first = 'https://cloud.example.org';
    const next = 'https://other.example.org';
    const secondName = 'admin-two';
    const secondPassword = 'Second-own-pass-7q';
    await fromStore(tester, () async {
      await db.setAuditForwardingReceiver(first);
      // A second administrator, with a password of their own.
      final salt = PasswordHasher.generateSalt();
      await db.createUser(
        username: secondName,
        passwordHash: await PasswordHasher.hashPassword(secondPassword, salt),
        salt: salt,
        role: 'admin',
        scopes: jsonEncode(SmartScopeEnforcer.defaultScopesForRole('admin')),
      );
    });
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-access-log')));
    await openTab(tester, 'tab-access-log');
    await until(tester, find.byKey(const Key('access-log-change-rule')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('access-log-pending')), findsNothing);

    await tester.enterText(find.byKey(const Key('access-log-receiver')), next);
    await tester.tap(find.byKey(const Key('access-log-save')));
    await until(tester, find.byKey(const Key('access-log-pending')));
    expect(
      find.textContaining('$adminName asked to change the main server to '
          '$next'),
      findsOneWidget,
    );
    expect(
      (await fromStore(tester, () => db.auditForwarding()))!.receiver,
      first,
    );

    // The one who asked presses Approve: refused, nothing changed.
    await tester.ensureVisible(find.byKey(const Key('access-log-approve')));
    await tester.tap(find.byKey(const Key('access-log-approve')));
    await until(tester, find.textContaining('not the one who asked'));
    expect(
      (await fromStore(tester, () => db.auditForwarding()))!.receiver,
      first,
    );
    await finish(tester);

    // The other administrator signs in and approves what is shown.
    await pumpScreen(tester);
    await signIn(tester, secondName, secondPassword);
    await until(tester, find.byKey(const Key('tab-access-log')));
    await openTab(tester, 'tab-access-log');
    await until(tester, find.byKey(const Key('access-log-pending')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('access-log-approve')));
    await tester.tap(find.byKey(const Key('access-log-approve')));
    await until(tester, find.byKey(const Key('access-log-change-rule')));
    expect(find.byKey(const Key('access-log-pending')), findsNothing);
    expect(
      (await fromStore(tester, () => db.auditForwarding()))!.receiver,
      next,
    );
    await finish(tester);
  });

  testWidgets(
      'on the main server, with a phone registered, the Access log tab '
      "sends to the cloud server and copies that it passes on its phones' "
      'logs', (tester) async {
    await fromStore(
      tester,
      () => db.putOAuthClient(
        'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d',
        name: 'Ward 3 phone',
        redirectUris: const [],
        jwks: '{"keys":[]}',
        systemScopes: const ['system/AuditEvent.c'],
        device: true,
      ),
    );
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-access-log')));
    await openTab(tester, 'tab-access-log');
    await until(tester, find.byKey(const Key('access-log-client-id')));
    await tester.pumpAndSettle();
    expect(find.text('Cloud server'), findsOneWidget);
    expect(find.text('Copy for the cloud server'), findsOneWidget);
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    await tester.tap(find.byKey(const Key('access-log-copy')));
    await tester.pumpAndSettle();
    expect(jsonDecode(copied!)['audit_forwarder'], isTrue);
    await finish(tester);
  });

  testWidgets("a device's registration pasted on the Apps tab registers it",
      (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-apps')));
    await openTab(tester, 'tab-apps');
    await until(tester, find.byKey(const Key('no-apps')));
    await tester.pumpAndSettle();

    const phone = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
    await tester.tap(find.byKey(const Key('new-app')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('app-name')), 'Ward 3 phone');
    await tester.enterText(
      find.byKey(const Key('app-device')),
      '{"client_id":"$phone","jwks":{"keys":[{"kty":"EC","crv":"P-384",'
      '"x":"AAAA","y":"BBBB","kid":"k1"}]},'
      '"system_scopes":["system/AuditEvent.c"]}',
    );
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.byKey(const Key('app-$phone')));
    final app = await fromStore<OAuthClient?>(
      tester,
      () => db.getOAuthClient(phone),
    );
    expect(app!.signsInAsItself, isTrue);
    expect(app.systemScopes, ['system/AuditEvent.c']);
    expect(app.redirectUris, isEmpty);
    await finish(tester);
  });

  for (final ticked in [true, false]) {
    testWidgets(
        "a device asking to keep this server's records gets it only when the "
        'box is ticked (ticked: $ticked)', (tester) async {
      await pumpScreen(tester);
      await signIn(tester, adminName, adminPassword);
      await until(tester, find.byKey(const Key('tab-apps')));
      await openTab(tester, 'tab-apps');
      await until(tester, find.byKey(const Key('no-apps')));
      await tester.pumpAndSettle();

      const phone = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
      await tester.tap(find.byKey(const Key('new-app')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('app-name')), 'Ward 3 phone');
      await tester.enterText(
        find.byKey(const Key('app-device')),
        '{"client_id":"$phone","jwks":{"keys":[{"kty":"EC","crv":"P-384",'
        '"x":"AAAA","y":"BBBB","kid":"k1"}]},'
        '"system_scopes":["system/AuditEvent.c","system/*.cruds"]}',
      );
      if (ticked) {
        await tester.ensureVisible(find.byKey(const Key('app-keeps-records')));
        await tester.tap(find.byKey(const Key('app-keeps-records')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const Key('app-ok')));
      await until(tester, find.byKey(const Key('app-$phone')));
      final app = await fromStore<OAuthClient?>(
        tester,
        () => db.getOAuthClient(phone),
      );
      expect(app!.device, isTrue);
      expect(
        app.systemScopes,
        ticked
            ? ['system/AuditEvent.c', 'system/*.cruds']
            : ['system/AuditEvent.c'],
      );
      await finish(tester);
    });
  }

  testWidgets(
      "on the cloud server, the ground server's registration with the box "
      "ticked passes on its phones' logs, and a change keeps it",
      (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-apps')));
    await openTab(tester, 'tab-apps');
    await until(tester, find.byKey(const Key('no-apps')));
    await tester.pumpAndSettle();

    const ground = 'urn:uuid:0b6c7c38-7d55-4a43-9a51-6a1f0b8c2d11';
    await tester.tap(find.byKey(const Key('new-app')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('app-name')), 'Ground server');
    await tester.enterText(
      find.byKey(const Key('app-device')),
      '{"client_id":"$ground","jwks":{"keys":[{"kty":"EC","crv":"P-384",'
      '"x":"AAAA","y":"BBBB","kid":"k1"}]},'
      '"system_scopes":["system/AuditEvent.c"],"audit_forwarder":true}',
    );
    await tester.ensureVisible(find.byKey(const Key('app-audit-forwarder')));
    await tester.tap(find.byKey(const Key('app-audit-forwarder')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.byKey(const Key('app-$ground')));
    Future<OAuthClient?> held() =>
        fromStore<OAuthClient?>(tester, () => db.getOAuthClient(ground));
    expect((await held())!.auditForwarder, isTrue);

    // Renamed: the grant stays.
    await tester.tap(find.byKey(const Key('app-$ground')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('app-change')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('app-name')), 'Ground');
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.textContaining('$ground changed.'));
    final changed = await held();
    expect(changed!.name, 'Ground');
    expect(changed.auditForwarder, isTrue);
    await finish(tester);
  });

  testWidgets(
      "a pasted device's registration asking for more than the access log "
      'registers nothing', (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-apps')));
    await openTab(tester, 'tab-apps');
    await until(tester, find.byKey(const Key('no-apps')));
    await tester.pumpAndSettle();

    const phone = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
    await tester.tap(find.byKey(const Key('new-app')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('app-name')), 'Ward 3 phone');
    await tester.enterText(
      find.byKey(const Key('app-device')),
      '{"client_id":"$phone","jwks":{"keys":[{"kty":"EC","crv":"P-384",'
      '"x":"AAAA","y":"BBBB","kid":"k1"}]},'
      '"system_scopes":["system/*.*"]}',
    );
    await tester.tap(find.byKey(const Key('app-ok')));
    await until(tester, find.textContaining('nothing was registered'));
    expect(
      await fromStore<OAuthClient?>(tester, () => db.getOAuthClient(phone)),
      isNull,
    );
    await finish(tester);
  });

  testWidgets(
      'Add a phone shows a QR code a phone joins with, once, as a device '
      "keeping this server's records", (tester) async {
    const fingerprint = 'ab:cd';
    await pumpScreen(
      tester,
      ownAddress: () =>
          (url: 'https://10.0.0.5:8443', certificate: fingerprint),
    );
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-apps')));
    await openTab(tester, 'tab-apps');
    await until(tester, find.byKey(const Key('no-apps')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('add-phone')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('phone-name')), 'Ward 3 phone');
    await tester.tap(find.byKey(const Key('phone-name-ok')));
    await until(tester, find.byKey(const Key('phone-invitation-qr')));

    final shown = tester
        .widget<PhoneInvitationView>(find.byType(PhoneInvitationView))
        .invitation;
    final scanned = DeviceInvitation.tryParse(shown.toQr())!;
    expect(scanned.mainServer, 'https://10.0.0.5:8443');
    expect(scanned.certificate, fingerprint);

    // The phone registers with the scanned code, through the server's own
    // route.
    const phone = 'urn:uuid:7d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d';
    final body = {
      'client_id': phone,
      'jwks': {
        'keys': [
          {'kty': 'EC', 'crv': 'P-384', 'x': 'AAAA', 'y': 'BBBB', 'kid': 'k1'},
        ],
      },
    };
    Future<int> register() => fromStore(tester, () async {
          final c = await open();
          final r = await c.send(
            'POST',
            '/auth/register-device',
            token: scanned.code,
            body: body,
          );
          await c.close();
          return r.status;
        });
    expect(await register(), 201);
    expect(await register(), 401, reason: 'the code works once');

    await tester.tap(find.byKey(const Key('phone-invitation-done')));
    await until(tester, find.byKey(const Key('app-$phone')));
    expect(
      find.descendant(
        of: find.byKey(const Key('app-$phone')),
        matching: find.text('Ward 3 phone'),
      ),
      findsOneWidget,
    );
    final app = await fromStore<OAuthClient?>(
      tester,
      () => db.getOAuthClient(phone),
    );
    expect(app!.device, isTrue);
    expect(app.systemScopes, deviceJoinScopes);
    await finish(tester);
  });

  testWidgets('Add a phone with the server stopped says to start it',
      (tester) async {
    await pumpScreen(tester, ownAddress: () => null);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-apps')));
    await openTab(tester, 'tab-apps');
    await until(tester, find.byKey(const Key('no-apps')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('add-phone')));
    await tester.pump();
    expect(find.textContaining('Start the server first'), findsOneWidget);
    expect(find.byKey(const Key('phone-name')), findsNothing);
    await finish(tester);
  });

  testWidgets('leaving the app signs out', (tester) async {
    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('new-account')));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await until(tester, find.byKey(const Key('ended-because')));
    expect(find.byKey(const Key('new-account')), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await finish(tester);
  });

  testWidgets('an idle session ends', (tester) async {
    await pumpScreen(tester, idleLimit: const Duration(milliseconds: 400));
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('ended-because')));
    expect(
      find.text('Signed out after an hour without use.'),
      findsOneWidget,
    );
    await finish(tester);
  });

  testWidgets(
      'the Search index tab lists each uploaded parameter and how its '
      'indexing stands', (tester) async {
    const raceUrl =
        'http://hl7.org/fhir/us/core/StructureDefinition/us-core-race';
    Map<String, dynamic> parameter(
      String id, {
      String type = 'token',
      String status = 'active',
      String expression =
          "Patient.extension.where(url = '$raceUrl').extension.value.code",
    }) =>
        {
          'resourceType': 'SearchParameter',
          'id': id,
          'url': 'http://example.org/SearchParameter/$id',
          'name': id,
          'status': status,
          'description': 'test',
          'code': id,
          'base': ['Patient'],
          'type': type,
          'expression': expression,
        };
    await tester.runAsync(() async {
      await db.saveResource(
        fhir.Patient.fromJson({
          'resourceType': 'Patient',
          'id': 'two',
          'name': [
            {'family': 'Shaw'},
            {'family': 'Okello'},
          ],
        }),
      );
      await db.saveResource(fhir.SearchParameter.fromJson(parameter('race')));
      // `single()` over two family names fails (fhir_r4_db
      // search_parameter_change_test).
      await db.saveResource(
        fhir.SearchParameter.fromJson(
          parameter(
            'family-one',
            type: 'string',
            expression: 'Patient.name.family.single()',
          ),
        ),
      );
      await db.saveResource(
        fhir.SearchParameter.fromJson(parameter('draft', status: 'draft')),
      );
      await db.searchParameterIndexing.idle;
    });

    await pumpScreen(tester);
    await signIn(tester, adminName, adminPassword);
    await until(tester, find.byKey(const Key('tab-search-index')));
    await openTab(tester, 'tab-search-index');
    await until(tester, find.byKey(const Key('search-parameter-race')));
    await tester.pumpAndSettle();

    String subtitle(String id) {
      final tile = tester.widget<ListTile>(
        find.byKey(Key('search-parameter-$id')),
      );
      return (tile.subtitle! as Text).data!;
    }

    expect(subtitle('race'), contains('token on Patient'));
    expect(subtitle('race'), contains('Indexed: read 1 records, finished '));
    expect(subtitle('family-one'), contains('Indexing failed at '));
    expect(
      subtitle('draft'),
      'Not used: its status is draft, not active.',
    );
    // 24-hour clock: a time is HH:MM with no AM/PM.
    expect(subtitle('race'), matches(RegExp(r'\d{4}-\d\d-\d\d \d\d:\d\d$')));
    expect(
      subtitle('race'),
      isNot(matches(RegExp('[AP]M', caseSensitive: false))),
    );
    await finish(tester);
  });

  testWidgets('a parameter waiting, running or cut off says so',
      (tester) async {
    final at = DateTime(2026, 11, 28, 14, 5);
    StoredSearchParameter p(String state, {bool interrupted = false}) =>
        StoredSearchParameter(
          id: state,
          code: state,
          use: 'indexed',
          type: 'token',
          bases: const ['Patient'],
          expression: 'Patient.gender',
          indexing: IndexingRecord(
            state: state,
            interrupted: interrupted,
            queued: at,
            runningSince: state == 'running' || interrupted ? at : null,
          ),
        );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: [
              SearchParameterTile(parameter: p('waiting')),
              SearchParameterTile(parameter: p('running')),
              SearchParameterTile(
                parameter: p('waiting', interrupted: true),
                key: const Key('cut'),
              ),
              const SearchParameterTile(
                parameter: StoredSearchParameter(
                  id: 'old',
                  code: 'old',
                  use: 'rejected',
                  reason:
                      'SearchParameter.base NotAType is not a resource type',
                ),
              ),
            ],
          ),
        ),
      ),
    );
    expect(
      find.textContaining('Waiting to be indexed, since 2026-11-28 14:05'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Indexing now, since 2026-11-28 14:05'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Indexing that began 2026-11-28 14:05 stopped before it finished; '
        'it starts again by itself',
      ),
      findsOneWidget,
    );
    expect(
      find.text(
        'Not used: SearchParameter.base NotAType is not a resource type',
      ),
      findsOneWidget,
    );
  });
}
