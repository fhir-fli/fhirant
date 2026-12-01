import 'dart:convert';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:fhirant_crypto/src/bindings.dart';

/// A private key and the self-signed certificate for it, both PEM.
typedef TlsIdentity = ({String certificatePem, String privateKeyPem});

/// Generates an ECDSA P-256 key and a self-signed certificate for it, by
/// rcgen (rustls project) in `rust/src/lib.rs`.
///
/// [commonName] is the subject CN and the one DNS subject alternative name.
/// The certificate is valid from now for [validDays] days, key usage
/// digitalSignature, extended key usage serverAuth. The key is PKCS #8 PEM.
TlsIdentity generateTlsIdentity({
  String commonName = 'localhost',
  int validDays = 3650,
}) {
  final name = commonName.toNativeUtf8();
  try {
    final r = fhirantTlsIdentityGenerate(name, validDays);
    try {
      if (r.error.address != 0) {
        throw StateError(
          'TLS identity generation failed: '
          '${r.error.toDartString()}',
        );
      }
      return (
        certificatePem: r.certificatePem.toDartString(),
        privateKeyPem: r.privateKeyPem.toDartString(),
      );
    } finally {
      fhirantStringFree(r.certificatePem);
      fhirantStringFree(r.privateKeyPem);
      fhirantStringFree(r.error);
    }
  } finally {
    malloc.free(name);
  }
}

/// The DER bytes of the first certificate in [pem].
Uint8List certificateDer(String pem) {
  final match = RegExp(
    '-----BEGIN CERTIFICATE-----([^-]*)-----END CERTIFICATE-----',
  ).firstMatch(pem);
  if (match == null) throw const FormatException('no PEM certificate');
  return base64.decode(match.group(1)!.replaceAll(RegExp(r'\s'), ''));
}

/// How a certificate's key usage extension (RFC 5280 4.2.1.3, OID 2.5.29.15)
/// is encoded.
enum KeyUsageEncoding {
  /// The certificate has no key usage extension.
  absent,

  /// The BIT STRING is valid DER.
  der,

  /// The BIT STRING breaks DER. BoringSSL, which Dart's `SecureSocket` and
  /// `HttpClient` use, then refuses the certificate
  /// (`CANNOT_PARSE_LEAF_CERT`) before any `badCertificateCallback` runs.
  notDer,
}

/// Reads [der], a certificate, and says how its key usage is encoded.
///
/// Key usage is a BIT STRING with a named bit list, so DER (X.690) requires:
/// the first contents octet, the count of unused bits in the last octet, is
/// 0 to 7, and 0 when there are no further octets (8.6.2.2, 8.6.2.3); every
/// unused bit is zero (11.2.1); and there are no trailing zero bits, so the
/// last used bit is 1 (11.2.2). basic_utils 5.8.2 wrote
/// digitalSignature + keyEncipherment as `03 03 01 A0 01`, with its one unused
/// bit set; DER is `03 02 05 A0`.
///
/// Throws [FormatException] when [der] is not a certificate this can walk.
KeyUsageEncoding keyUsageEncoding(Uint8List der) {
  final certificate = _Tlv.read(der, 0);
  final tbs = _Tlv.read(der, certificate.contentStart);
  for (final field in tbs.children(der)) {
    if (field.tag != 0xA3) continue; // [3] EXPLICIT Extensions
    final extensions = _Tlv.read(der, field.contentStart);
    for (final extension in extensions.children(der)) {
      final parts = extension.children(der).toList();
      if (parts.isEmpty || parts.first.tag != 0x06) {
        throw const FormatException('extension without an OID');
      }
      if (!_bytesEqual(parts.first.content(der), _keyUsageOid)) continue;
      final value = parts.last; // extnValue OCTET STRING
      if (value.tag != 0x04) {
        throw const FormatException('extnValue is not an OCTET STRING');
      }
      final bits = _Tlv.read(der, value.contentStart);
      if (bits.tag != 0x03 || bits.end != value.end) {
        return KeyUsageEncoding.notDer;
      }
      return _bitStringIsDer(bits.content(der))
          ? KeyUsageEncoding.der
          : KeyUsageEncoding.notDer;
    }
  }
  return KeyUsageEncoding.absent;
}

/// 2.5.29.15, id-ce-keyUsage.
const _keyUsageOid = [0x55, 0x1D, 0x0F];

bool _bitStringIsDer(Uint8List contents) {
  if (contents.isEmpty) return false;
  final unused = contents[0];
  if (unused > 7) return false;
  if (contents.length == 1) return unused == 0;
  final last = contents.last;
  if (last & ((1 << unused) - 1) != 0) return false; // 11.2.1
  return (last >> unused) & 1 == 1; // 11.2.2
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// One DER tag-length-value, by its offsets in the whole buffer.
class _Tlv {
  _Tlv(this.tag, this.contentStart, this.end);

  /// Reads the TLV starting at [offset]. Single-octet tags only, which is
  /// every tag in an X.509 certificate.
  factory _Tlv.read(Uint8List b, int offset) {
    if (offset + 2 > b.length) throw const FormatException('truncated');
    final tag = b[offset];
    var length = b[offset + 1];
    var start = offset + 2;
    if (length & 0x80 != 0) {
      final count = length & 0x7F;
      if (count == 0 || count > 4 || start + count > b.length) {
        throw const FormatException('bad length');
      }
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | b[start + i];
      }
      start += count;
    }
    if (start + length > b.length) throw const FormatException('truncated');
    return _Tlv(tag, start, start + length);
  }

  final int tag;
  final int contentStart;
  final int end;

  Uint8List content(Uint8List b) => Uint8List.sublistView(b, contentStart, end);

  Iterable<_Tlv> children(Uint8List b) sync* {
    var at = contentStart;
    while (at < end) {
      final child = _Tlv.read(b, at);
      yield child;
      at = child.end;
    }
  }
}
