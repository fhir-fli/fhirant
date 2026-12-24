import 'dart:io' show HttpDate;

import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:fhirant_server/src/sync/clock_check.dart';
import 'package:fhirant_server/src/sync/sync_endpoint.dart';
import 'package:test/test.dart';

/// A level above whose clock reads [ahead] of this machine's, with an
/// empty history.
class _Skewed implements SyncEndpoint {
  _Skewed(this.ahead, {this.withDate = true});
  final Duration ahead;
  final bool withDate;
  Duration delay = Duration.zero;

  @override
  Uri get base => Uri.parse('https://cloud.example/');

  @override
  Future<SyncReply> send(
    String method,
    String pathAndQuery, {
    Map<String, String>? headers,
    String? body,
    Map<String, Object>? context,
  }) async {
    await Future<void>.delayed(delay);
    return (
      status: 200,
      headers: {
        if (withDate)
          'date': HttpDate.format(DateTime.now().toUtc().add(ahead)),
      },
      body: '{"resourceType":"Bundle","type":"history","entry":[]}',
    );
  }
}

void main() {
  late FhirAntDb db;
  final now = DateTime.utc(2026, 12, 23, 10);
  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });
  tearDown(() => db.close());

  Future<void> reading(
    String source,
    String kind,
    Duration ahead, {
    Duration ago = Duration.zero,
  }) =>
      db.recordClockReading(
        source: source,
        kind: kind,
        ahead: ahead,
        readAt: now.subtract(ago),
      );

  test('the level above reads how far its clock is ahead', () async {
    final scanned = await SyncClient(_Skewed(const Duration(minutes: -7)))
        .scan(null, (_, __) {});
    expect(scanned.ahead!.inSeconds, inInclusiveRange(-421, -419));
    final none = await SyncClient(_Skewed(Duration.zero, withDate: false))
        .scan(null, (_, __) {});
    expect(none.ahead, isNull);
  });

  test('nothing to go on is no verdict', () async {
    expect(await clockCheck(db, now: now), isNull);
    await reading('client:a', ClockKind.client, const Duration(minutes: 9));
    expect(await clockCheck(db, now: now), isNull, reason: 'one phone');
  });

  test("the level above's clock is believed first", () async {
    await reading('client:a', ClockKind.client, const Duration(minutes: 9));
    await reading('client:b', ClockKind.client, const Duration(minutes: 9));
    await reading('https://cloud/', ClockKind.server, Duration.zero);
    final check = await clockCheck(db, now: now);
    expect(check!.fromServer, isTrue);
    expect(check.othersAhead, Duration.zero);
    expect(clockIsOff(check), isFalse);
  });

  test('without it, the middle of the phones', () async {
    await reading('client:a', ClockKind.client, const Duration(minutes: 7));
    await reading('client:b', ClockKind.client, const Duration(minutes: 8));
    await reading('client:c', ClockKind.client, const Duration(hours: -3));
    final check = await clockCheck(db, now: now);
    expect(check!.fromServer, isFalse);
    expect(check.phones, 3);
    expect(check.othersAhead, const Duration(minutes: 7));
    expect(clockIsOff(check), isTrue);
  });

  test('two phones that disagree are not this clock wrong', () async {
    await reading('client:a', ClockKind.client, Duration.zero);
    await reading('client:b', ClockKind.client, const Duration(hours: 2));
    final check = await clockCheck(db, now: now);
    expect(check!.othersAhead, Duration.zero);
    expect(clockIsOff(check), isFalse);
    await reading('client:a', ClockKind.client, const Duration(hours: 2));
    expect(clockIsOff(await clockCheck(db, now: now)), isTrue);
  });

  test('a reading stamped after now does not count', () async {
    await reading(
      'https://cloud/',
      ClockKind.server,
      const Duration(hours: -12),
      ago: const Duration(hours: -12),
    );
    expect(await clockCheck(db, now: now), isNull);
  });

  test('a slow answer is no reading', () async {
    final slow = _Skewed(const Duration(minutes: 7))
      ..delay = clockReadingRoundTrip + const Duration(seconds: 1);
    final scanned = await SyncClient(slow).scan(null, (_, __) {});
    expect(scanned.ahead, isNull);
  });

  test('an old reading does not count', () async {
    await reading(
      'https://cloud/',
      ClockKind.server,
      const Duration(minutes: 9),
      ago: const Duration(hours: 2),
    );
    expect(await clockCheck(db, now: now), isNull);
  });

  test('off is more than a minute either way', () {
    ClockCheck c(Duration d) => (othersAhead: d, fromServer: true, phones: 0);
    expect(clockIsOff(c(const Duration(seconds: 60))), isFalse);
    expect(clockIsOff(c(const Duration(seconds: 61))), isTrue);
    expect(clockIsOff(c(const Duration(seconds: -61))), isTrue);
    expect(clockIsOff(null), isFalse);
  });
}
