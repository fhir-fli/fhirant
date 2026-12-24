/// This device's identity as an app of a receiving server (the main server
/// for a phone, the cloud server for the main server): a client_id and an
/// ES384 key pair, made once and kept in the store (`device_identity`,
/// fhirant_db schema 34), never carried by a backup.
///
/// The client_id is a `urn:uuid:`, so it is also the identifier the device
/// writes as `AuditEvent.source.observer` on every record of its access log
/// (system `urn:ietf:rfc:3986`, [deviceIdSystem]): the receiving server's audit
/// feed keeps an entry only when the device that sends it is the one it names
/// (audit_feed.dart). The administrator of the receiving server registers the
/// device under this client_id with [publicJwks] and `system/AuditEvent.c`; the
/// device then signs in as itself (auth/client_credentials.dart on the
/// receiving server) with [signAssertion].
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dart_jsonwebtoken/dart_jsonwebtoken.dart';
import 'package:fhirant_db/fhirant_db.dart';
import 'package:pointycastle/export.dart' as pc;

/// The bytes of a P-384 coordinate or private scalar. RFC 7518 §6.2.1.2
/// (rfc-editor.org txt): the coordinate "MUST be the full size of a
/// coordinate for the curve specified in the "crv" parameter"; for P-384,
/// 48 octets.
const _p384Bytes = 48;

String _b64(BigInt n) {
  final out = Uint8List(_p384Bytes);
  var v = n;
  for (var i = _p384Bytes - 1; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v = v >> 8;
  }
  return base64Url.encode(out).replaceAll('=', '');
}

BigInt _int(String b64) {
  var n = BigInt.zero;
  for (final b in base64Url.decode(base64Url.normalize(b64))) {
    n = (n << 8) | BigInt.from(b);
  }
  return n;
}

/// A fresh random `urn:uuid:` (RFC 9562 version 4).
String _newDeviceId(Random random) {
  final b = List<int>.generate(16, (_) => random.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return 'urn:uuid:${h.substring(0, 8)}-${h.substring(8, 12)}-'
      '${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// This device's client_id and key.
class DeviceIdentity {
  DeviceIdentity._(this.clientId, this._jwk);

  /// The identity held in [db], made there the first time.
  static Future<DeviceIdentity> load(FhirAntDb db) async {
    final held = await db.deviceIdentity(_make);
    return DeviceIdentity._(
      held.clientId,
      jsonDecode(held.privateJwk) as Map<String, dynamic>,
    );
  }

  static ({String clientId, String privateJwk}) _make() {
    final random = Random.secure();
    final seed = pc.FortunaRandom()
      ..seed(
        pc.KeyParameter(
          Uint8List.fromList(List.generate(32, (_) => random.nextInt(256))),
        ),
      );
    final generator = pc.ECKeyGenerator()
      ..init(
        pc.ParametersWithRandom(
          pc.ECKeyGeneratorParameters(pc.ECCurve_secp384r1()),
          seed,
        ),
      );
    final pair = generator.generateKeyPair();
    final public = pair.publicKey;
    final private = pair.privateKey;
    final x = _b64(public.Q!.x!.toBigInteger()!);
    final y = _b64(public.Q!.y!.toBigInteger()!);
    final jwk = <String, dynamic>{
      'kty': 'EC',
      'crv': 'P-384',
      'x': x,
      'y': y,
      'd': _b64(private.d!),
    };
    jwk['kid'] = thumbprint(jwk);
    return (clientId: _newDeviceId(random), privateJwk: jsonEncode(jwk));
  }

  /// The JWK thumbprint of an EC key (RFC 7638 §3.2, rfc-editor.org txt):
  /// SHA-256 over the required members `crv`, `kty`, `x`, `y` in that
  /// order with no whitespace, base64url. Used as the `kid`: it names this
  /// key and no other.
  static String thumbprint(Map<String, dynamic> jwk) {
    final canonical = '{"crv":"${jwk['crv']}","kty":"${jwk['kty']}",'
        '"x":"${jwk['x']}","y":"${jwk['y']}"}';
    return base64Url
        .encode(sha256.convert(utf8.encode(canonical)).bytes)
        .replaceAll('=', '');
  }

  /// The client_id, a `urn:uuid:`.
  final String clientId;

  final Map<String, dynamic> _jwk;

  /// The key's id.
  String get kid => _jwk['kid'] as String;

  /// The public key set the receiving server's administrator registers for this
  /// device: one EC P-384 key, for ES384 signatures.
  Map<String, dynamic> get publicJwks => {
        'keys': [
          {
            'kty': 'EC',
            'crv': 'P-384',
            'x': _jwk['x'],
            'y': _jwk['y'],
            'kid': kid,
            'use': 'sig',
            'alg': 'ES384',
          },
        ],
      };

  /// A client assertion for the token endpoint [tokenUrl]
  /// (client-confidential-asymmetric.html, read 2026-12-06): header `alg`
  /// ES384, `kid`, `typ` JWT; claims `iss` and `sub` the client_id, `aud`
  /// the token URL, `exp` no more than five minutes ahead, a new `jti`.
  String signAssertion(String tokenUrl, {DateTime? now}) =>
      _sign(tokenUrl, clientId, const {}, now);

  /// An assertion for the token endpoint [tokenUrl] that this phone vouches
  /// for [person] on it, named [name] (auth/person_grant.dart on the main
  /// server): RFC 7523 §2.1, a JWT as an authorization grant, whose `sub`
  /// is "the principal that is the subject of the JWT" (§3 item 2A), here
  /// the person's one id on every phone, and `iss` this phone. `name`, the
  /// person's full name (the claim of that name in OpenID Connect Core 1.0
  /// §5.1), is what the main server makes the person's account under.
  /// Otherwise as [signAssertion].
  String signPersonAssertion(
    String tokenUrl, {
    required String person,
    required String? name,
    DateTime? now,
  }) =>
      _sign(tokenUrl, person, {if (name != null) 'name': name}, now);

  String _sign(
    String tokenUrl,
    String subject,
    Map<String, dynamic> extra,
    DateTime? now,
  ) {
    final at = (now ?? DateTime.now()).toUtc();
    final random = Random.secure();
    final jti = base64Url
        .encode(List<int>.generate(16, (_) => random.nextInt(256)))
        .replaceAll('=', '');
    final key = ECPrivateKey.raw(
      pc.ECPrivateKey(
        _int(_jwk['d'] as String),
        pc.ECDomainParameters('secp384r1'),
      ),
    );
    return JWT(
      {
        ...extra,
        'iss': clientId,
        'sub': subject,
        'aud': tokenUrl,
        'jti': jti,
        // The device's clock when it signed (RFC 7519 §4.1.6), which the
        // server checks its own clock against (clock_check.dart).
        'iat': at.millisecondsSinceEpoch ~/ 1000,
        'exp':
            at.add(const Duration(minutes: 4)).millisecondsSinceEpoch ~/ 1000,
      },
      header: {'kid': kid, 'typ': 'JWT'},
    ).sign(key, algorithm: JWTAlgorithm.ES384, noIssueAt: true);
  }
}
