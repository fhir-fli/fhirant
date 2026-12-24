import 'package:fhirant_db/fhirant_db.dart';

/// What kind of clock a reading in `clock_readings` is of.
abstract final class ClockKind {
  /// The level above, from the `Date` of its answers to a sync.
  static const server = 'server';

  /// A device that signed in here (a phone), from the `iat` of its signed
  /// sign-in (RFC 7519 §4.1.6: "the time at which the JWT was issued").
  static const client = 'client';
}

/// How far this device's clock may be from the others' before someone is
/// told. A phone's signed sign-in lives four minutes and this server
/// allows one minute of difference (client_credentials.dart,
/// `assertionClockSkew`): past about two minutes behind its phones, every
/// phone's sign-in here is refused.
const clockOffLimit = Duration(minutes: 1);

/// How old a reading may be and still count.
const clockReadingsWithin = Duration(hours: 1);

/// How many phones must have signed in when there is no recent reading
/// of the level above. With two, both must read this clock off (the
/// middle taken is the nearer of the two): one phone set wrong by hand is
/// not this clock wrong.
const clockPhonesNeeded = 2;

/// What this device knows of its clock: how far the others read
/// ([othersAhead], ahead of it when positive, so this clock is behind),
/// and from what: the level above's clock ([fromServer]) or the middle of
/// [phones] phones' clocks.
typedef ClockCheck = ({Duration othersAhead, bool fromServer, int phones});

/// This device's clock against the others', from the readings of the
/// last [clockReadingsWithin] by [now]: the level above's reading when
/// there is one (a cloud server's clock is set over the internet), else
/// the middle of the phones' readings when at least [clockPhonesNeeded]
/// phones signed in (a phone's clock is set by its mobile network); null
/// when neither. CommCare checks a phone's clock the same way, against its
/// server's (commcare-core CommCareNetworkServiceGenerator, read
/// 2026-12-23).
Future<ClockCheck?> clockCheck(FhirAntDb db, {DateTime? now}) async {
  final at = (now ?? DateTime.now()).toUtc();
  final readings = await db.clockReadingsSince(
    at.subtract(clockReadingsWithin),
    until: at,
  );
  final servers = [
    for (final r in readings)
      if (r.kind == ClockKind.server) r,
  ]..sort((a, b) => b.readAt.compareTo(a.readAt));
  if (servers.isNotEmpty) {
    return (othersAhead: servers.first.ahead, fromServer: true, phones: 0);
  }
  final phones = [
    for (final r in readings)
      if (r.kind == ClockKind.client) r.ahead,
  ]..sort();
  if (phones.length < clockPhonesNeeded) return null;
  // With an even count, of the two middle readings the one nearer this
  // clock: two phones that disagree are not this clock wrong, and one
  // phone, set wrong or signing what it likes, cannot move the verdict by
  // itself (review 2026-12-23: the mean of the two raised the warning for
  // one phone set two hours off).
  final half = phones.length ~/ 2;
  final middle = phones.length.isOdd
      ? phones[half]
      : (phones[half - 1].abs() <= phones[half].abs()
          ? phones[half - 1]
          : phones[half]);
  return (othersAhead: middle, fromServer: false, phones: phones.length);
}

/// Whether [check] shows this clock off by more than [clockOffLimit].
bool clockIsOff(ClockCheck? check) =>
    check != null && check.othersAhead.abs() > clockOffLimit;
