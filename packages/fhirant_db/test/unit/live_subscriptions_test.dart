import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

/// Schema 47: how many events each live-update Subscription has had.
/// Subscriptions R5 Backport STU 1.1.0 errors.html, "Handling Errors as a
/// Server" (read 2026-12-21, verbatim): "A server SHALL: Increment the
/// eventsSinceSubscriptionStart counter internally."
void main() {
  late FhirAntDb db;

  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });

  tearDown(() => db.close());

  test('a Subscription with no events has had none', () async {
    expect(await db.liveEventsOf('s1'), 0);
  });

  test('each event is numbered one more than the last, per Subscription',
      () async {
    expect(await db.countLiveEvent('s1'), 1);
    expect(await db.countLiveEvent('s1'), 2);
    expect(await db.countLiveEvent('s2'), 1);
    expect(await db.countLiveEvent('s1'), 3);
    expect(await db.liveEventsOf('s1'), 3);
    expect(await db.liveEventsOf('s2'), 1);
  });

  test('events counted together are numbered without a repeat', () async {
    final numbers = await Future.wait(
      [for (var i = 0; i < 20; i++) db.countLiveEvent('s')],
    );
    expect(numbers.toSet(), {for (var i = 1; i <= 20; i++) i});
  });

  test('the owner is kept beside the count, and the first owner stays',
      () async {
    expect(await db.liveOwnerOf('s1'), isNull);
    await db.setLiveOwner('s1', 'a');
    await db.countLiveEvent('s1');
    await db.setLiveOwner('s1', 'b');
    expect(await db.liveOwnerOf('s1'), 'a', reason: 'the first owner stays');
    expect(await db.liveEventsOf('s1'), 1);
  });

  test('forgetting a Subscription forgets its owner and count', () async {
    await db.setLiveOwner('s1', 'a');
    await db.countLiveEvent('s1');
    await db.forgetLiveSubscription('s1');
    expect(await db.liveEventsOf('s1'), 0);
    expect(await db.liveOwnerOf('s1'), isNull);
  });

  test('the count is server state, left out of a records-only restore', () {
    expect(FhirAntDb.serverStateTables, contains('live_subscriptions'));
  });

  // Schema 48: on a phone, the live-update Subscription it made for each
  // person at each main server, so signing in again binds the same one.
  test('a phone keeps one Subscription per person per main server', () async {
    expect(await db.liveHereOf('https://a/', 'p1'), isNull);
    await db.setLiveHere('https://a/', 'p1', 's1');
    await db.setLiveHere('https://a/', 'p2', 's2');
    await db.setLiveHere('https://b/', 'p1', 's3');
    expect(await db.liveHereOf('https://a/', 'p1'), 's1');
    expect(await db.liveHereOf('https://b/', 'p1'), 's3');
    await db.setLiveHere('https://a/', 'p1', 's4');
    expect(await db.liveHereOf('https://a/', 'p1'), 's4');
    await db.forgetLiveHere('p1', peer: 'https://a/');
    expect(await db.liveHereOf('https://a/', 'p1'), isNull);
    expect(await db.liveHereOf('https://b/', 'p1'), 's3');
    expect(await db.liveHereOf('https://a/', 'p2'), 's2');
    await db.forgetLiveHere('p1');
    expect(await db.liveHereOf('https://b/', 'p1'), isNull);
    expect(await db.liveHereOf('https://a/', 'p2'), 's2');
  });

  test("the Subscriptions an owner owns, and no one else's", () async {
    await db.setLiveOwner('s1', 'a');
    await db.setLiveOwner('s2', 'b');
    await db.setLiveOwner('s3', 'a');
    expect((await db.liveSubscriptionsOwnedBy('a'))..sort(), ['s1', 's3']);
    expect(await db.liveSubscriptionsOwnedBy('c'), isEmpty);
  });
}
