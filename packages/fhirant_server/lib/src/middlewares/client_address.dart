import 'dart:io';
import 'dart:typed_data';

/// The reverse proxies whose `X-Forwarded-For` entries are believed: each an
/// address or a range in CIDR form (`10.0.0.5`, `172.30.80.0/29`,
/// `fd00::/8`).
///
/// Empty (the default) believes no proxy: the client is the address the
/// connection came from, and a caller cannot choose its own rate-limit
/// bucket or its own address in the access log by writing the header
/// (the fix of 2026-07-20). A phone or main server, which clients reach
/// directly, keeps it empty. A server behind a reverse proxy names that
/// proxy, or its rate limiter sees one caller and its access log one
/// address (hipaa-program 02-risk-analysis.md, risk plan item 3).
class TrustedProxies {
  TrustedProxies._(this._ranges);

  /// Parses [entries]; throws [FormatException] naming the entry that is
  /// neither an address nor a range.
  factory TrustedProxies.parse(Iterable<String> entries) => TrustedProxies._([
        for (final entry in entries)
          if (entry.trim().isNotEmpty) _Range.parse(entry.trim()),
      ]);

  static final none = TrustedProxies._(const []);

  final List<_Range> _ranges;

  bool get isEmpty => _ranges.isEmpty;

  bool contains(InternetAddress address) {
    final raw = _plain(address).rawAddress;
    return _ranges.any((r) => r.contains(raw));
  }

  @override
  String toString() => _ranges.join(', ');
}

/// The client's address for logging and rate limiting (OWASP ASVS 5.0.0
/// V15.3.4: "the user's original IP address", from "trusted data fields
/// that cannot be manipulated by the end user"; V4.1.3: a header set by an
/// intermediary "cannot be overridden by the end-user").
///
/// [peer] is the address the connection came from. When it is not a
/// trusted proxy, it is the answer and [forwardedFor] is ignored. When it
/// is, the `X-Forwarded-For` list (every occurrence of the header joined,
/// as shelf joins them, with commas) is searched from the right, skipping
/// trusted proxies; the first address that is not one is the client. This
/// is MDN's "trusted proxy list" method (MDN X-Forwarded-For, "Selecting an
/// IP address", read 2026-12-07): only entries a trusted proxy appended are
/// read, so what the caller wrote to the left of them never counts.
///
/// An entry that is not an address stops the search: the client is then
/// the last trusted proxy that passed it on, since nothing beyond it can be
/// believed. The standard `Forwarded` header (RFC 7239) is not read: a proxy
/// that sets only `X-Forwarded-For`, as Caddy, nginx's usual configuration
/// and the cloud load balancers do, passes a caller's `Forwarded` through
/// unchanged.
String clientAddress(
  InternetAddress peer,
  String? forwardedFor,
  TrustedProxies proxies,
) {
  var hop = _plain(peer);
  if (!proxies.contains(hop)) return hop.address;
  final entries = (forwardedFor ?? '')
      .split(',')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  for (final entry in entries.reversed) {
    final address = _parseEntry(entry);
    if (address == null) return hop.address;
    if (!proxies.contains(address)) return address.address;
    hop = address;
  }
  // Every hop was a trusted proxy: the leftmost is as far as anything is
  // known.
  return hop.address;
}

/// An address as a proxy writes it: bare, IPv6 in brackets, or either with
/// a port (Azure's load balancers add one).
InternetAddress? _parseEntry(String entry) {
  var text = entry;
  if (text.startsWith('[')) {
    final close = text.indexOf(']');
    if (close < 0) return null;
    text = text.substring(1, close);
  } else if (text.indexOf(':') == text.lastIndexOf(':') && text.contains(':')) {
    // One colon: IPv4 with a port. (IPv6 has at least two.)
    text = text.substring(0, text.indexOf(':'));
  }
  final address = InternetAddress.tryParse(text);
  return address == null ? null : _plain(address);
}

/// An IPv4 address carried in IPv6 (`::ffff:203.0.113.7`, as a dual-stack
/// socket reports it) as the IPv4 address, so `203.0.113.7` matches it.
InternetAddress _plain(InternetAddress address) {
  final raw = address.rawAddress;
  if (raw.length == 16 &&
      raw.sublist(0, 10).every((b) => b == 0) &&
      raw[10] == 0xff &&
      raw[11] == 0xff) {
    return InternetAddress.fromRawAddress(Uint8List.fromList(raw.sublist(12)));
  }
  return address;
}

class _Range {
  _Range(this._base, this._bits, this._text);

  factory _Range.parse(String text) {
    final slash = text.indexOf('/');
    final addressText = slash < 0 ? text : text.substring(0, slash);
    final parsed = InternetAddress.tryParse(addressText);
    if (parsed == null) {
      throw FormatException('not an address or an address range: "$text"');
    }
    final base = _plain(parsed).rawAddress;
    final max = base.length * 8;
    final bits = slash < 0 ? max : int.tryParse(text.substring(slash + 1));
    if (bits == null || bits < 0 || bits > max) {
      throw FormatException('the prefix length must be 0 to $max: "$text"');
    }
    return _Range(base, bits, text);
  }

  final Uint8List _base;
  final int _bits;
  final String _text;

  bool contains(Uint8List raw) {
    if (raw.length != _base.length) return false;
    var left = _bits;
    for (var i = 0; left > 0; i++, left -= 8) {
      final mask = left >= 8 ? 0xff : (0xff << (8 - left)) & 0xff;
      if ((raw[i] & mask) != (_base[i] & mask)) return false;
    }
    return true;
  }

  @override
  String toString() => _text;
}
