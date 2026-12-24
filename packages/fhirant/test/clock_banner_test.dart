import 'package:fhirant/src/widgets/clock_banner.dart';
import 'package:fhirant_server/fhirant_server.dart' show ClockCheck;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _sizes = <String, Size>{
  'small phone': Size(320, 568),
  'phone': Size(412, 915),
  'tablet': Size(834, 1112),
};

Future<void> _show(
  WidgetTester tester,
  ClockCheck? check, {
  Future<void> Function()? open,
  Size size = const Size(412, 915),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: ClockBanner(
            check: () async => check,
            openSettings: open ?? () async {},
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('says nothing with nothing to go on', (tester) async {
    await _show(tester, null);
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('says nothing within a minute', (tester) async {
    await _show(
      tester,
      (othersAhead: const Duration(seconds: 50), fromServer: true, phones: 0),
    );
    expect(find.byType(MaterialBanner), findsNothing);
  });

  testWidgets('a clock behind the cloud server', (tester) async {
    await _show(
      tester,
      (othersAhead: const Duration(minutes: 7), fromServer: true, phones: 0),
    );
    expect(
      find.textContaining("This server's clock is 7 minutes behind, "
          'against the cloud server'),
      findsOneWidget,
    );
    expect(find.text('Set date and time'), findsOneWidget);
  });

  testWidgets('a clock ahead of the phones', (tester) async {
    await _show(
      tester,
      (othersAhead: const Duration(minutes: -3), fromServer: false, phones: 4),
    );
    expect(
      find.textContaining('3 minutes ahead, against 4 phones that signed in'),
      findsOneWidget,
    );
  });

  testWidgets('the button opens the date settings', (tester) async {
    var opened = 0;
    await _show(
      tester,
      (othersAhead: const Duration(minutes: 7), fromServer: true, phones: 0),
      open: () async => opened++,
    );
    await tester.tap(find.text('Set date and time'));
    await tester.pump();
    expect(opened, 1);
  });

  testWidgets('a phone with no date screen is told where it is',
      (tester) async {
    await _show(
      tester,
      (othersAhead: const Duration(minutes: 7), fromServer: true, phones: 0),
      open: () async => throw PlatformException(code: 'noDateSettings'),
    );
    await tester.tap(find.text('Set date and time'));
    await tester.pump();
    expect(find.textContaining('under System, Date & time'), findsOneWidget);
  });

  testWidgets('it asks Android for the date settings', (tester) async {
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      settingsChannel,
      (call) async {
        calls.add(call.method);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(settingsChannel, null),
    );
    await openDateSettings();
    expect(calls, ['openDateSettings']);
  });

  for (final MapEntry(key: name, value: size) in _sizes.entries) {
    testWidgets('lays out on a $name', (tester) async {
      await _show(
        tester,
        (othersAhead: const Duration(minutes: 70), fromServer: true, phones: 0),
        size: size,
      );
      expect(find.byType(MaterialBanner), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
