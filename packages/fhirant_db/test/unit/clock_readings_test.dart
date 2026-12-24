import 'package:drift/native.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:test/test.dart';

void main() {
  late FhirAntDb db;
  setUp(() async {
    db = FhirAntDb(NativeDatabase.memory());
    await db.initialize();
  });
  tearDown(() => db.close());

  test('keeps the latest reading of each clock', () async {
    final t0 = DateTime.utc(2026, 12, 23, 10);
    await db.recordClockReading(
      source: 'https://cloud.example/',
      kind: 'server',
      ahead: const Duration(minutes: 7),
      readAt: t0,
    );
    await db.recordClockReading(
      source: 'https://cloud.example/',
      kind: 'server',
      ahead: const Duration(seconds: -3),
      readAt: t0.add(const Duration(minutes: 1)),
    );
    await db.recordClockReading(
      source: 'phone-1',
      kind: 'phone',
      ahead: const Duration(seconds: 90),
      readAt: t0.subtract(const Duration(hours: 2)),
    );
    final recent = await db.clockReadingsSince(t0,
        until: t0.add(const Duration(hours: 1)));
    expect(recent, hasLength(1));
    expect(recent.single.ahead, const Duration(seconds: -3));
    expect(recent.single.kind, 'server');
    expect(
      await db.clockReadingsSince(
        t0.subtract(const Duration(days: 1)),
        until: t0.add(const Duration(hours: 1)),
      ),
      hasLength(2),
    );
  });

  test('a backup does not carry them', () {
    expect(FhirAntDb.deviceOnlyTables, contains('clock_readings'));
  });

  test('one stamped after now was taken while this clock was ahead', () async {
    final t0 = DateTime.utc(2026, 12, 23, 10);
    await db.recordClockReading(
      source: 'phone-1',
      kind: 'phone',
      ahead: const Duration(hours: -12),
      readAt: t0.add(const Duration(hours: 12)),
    );
    expect(
      await db.clockReadingsSince(
        t0.subtract(const Duration(hours: 1)),
        until: t0,
      ),
      isEmpty,
    );
  });
}
