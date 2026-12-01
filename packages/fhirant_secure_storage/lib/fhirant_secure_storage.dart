import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:fhirant_crypto/fhirant_crypto.dart';
import 'package:fhirant_logging/fhirant_logging.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Secure Storage Service
class SecureStorageService {
  /// Private key for secure storage
  static const privateKeyKey = 'fhirant_private_key';

  /// Certificate key for secure storage
  static const certificateKey = 'fhirant_certificate_key';

  /// FlutterSecureStorage instance
  final FlutterSecureStorage secureStorage = const FlutterSecureStorage();

  /// Save the private key securely
  Future<void> savePrivateKey(String key) async {
    try {
      await secureStorage.write(key: privateKeyKey, value: key);
      FhirantLogging().logInfo('Private key saved securely.');
    } catch (e) {
      FhirantLogging().logError('Error saving private key: $e');
      rethrow;
    }
  }

  /// Save the certificate securely
  Future<void> saveCertificate(String certificate) async {
    try {
      await secureStorage.write(key: certificateKey, value: certificate);
      FhirantLogging().logInfo('Certificate saved securely.');
    } catch (e) {
      FhirantLogging().logError('Error saving certificate: $e');
      rethrow;
    }
  }

  /// Retrieve the private key securely
  Future<String?> getPrivateKey() async {
    try {
      final key = await secureStorage.read(key: privateKeyKey);
      if (key == null) {
        FhirantLogging().logInfo('No private key found in storage.');
      }
      return key;
    } catch (e) {
      FhirantLogging().logError('Error retrieving private key: $e');
      rethrow;
    }
  }

  /// Retrieve the certificate securely
  Future<String?> getCertificate() async {
    try {
      final cert = await secureStorage.read(key: certificateKey);
      if (cert == null) {
        FhirantLogging().logInfo('No certificate found in storage.');
      }
      return cert;
    } catch (e) {
      FhirantLogging().logError('Error retrieving certificate: $e');
      rethrow;
    }
  }

  /// The server's TLS identity, generated once and reused thereafter.
  ///
  /// Returns the stored key and certificate if there is a complete pair a
  /// Dart client can read, and generates one otherwise. Reuse matters:
  /// clients cannot validate a self-signed certificate by name (it is issued
  /// for `localhost` while the server is reached at whatever address the
  /// phone has on this network), so they pin its fingerprint instead.
  /// Regenerating on every start would change the fingerprint and break
  /// every device that had already been paired.
  ///
  /// A certificate made before 2026-11-30 (basic_utils 5.8.2) encodes its key
  /// usage outside DER, and a Dart client refuses it before any
  /// `badCertificateCallback` runs (`CANNOT_PARSE_LEAF_CERT`), so the app's
  /// own check for a server already answering could never succeed. Such a
  /// certificate is replaced once, here; its fingerprint changes, and paired
  /// clients pin the new one.
  Future<({String privateKey, String certificate})>
      loadOrCreateTlsIdentity() async {
    final existingKey = await getPrivateKey();
    final existingCert = await getCertificate();
    if (existingKey != null &&
        existingKey.isNotEmpty &&
        existingCert != null &&
        existingCert.isNotEmpty) {
      if (!_keyUsageBreaksDer(existingCert)) {
        return (privateKey: existingKey, certificate: existingCert);
      }
      FhirantLogging().logWarning(
        'Stored TLS certificate encodes key usage outside DER, which Dart '
        'clients refuse; generating a new one. Paired clients must pin the '
        'new fingerprint.',
      );
    }

    final generated = await generateSelfSignedCertificate();
    return (
      privateKey: generated['privateKey']!,
      certificate: generated['certificate']!,
    );
  }

  static bool _keyUsageBreaksDer(String certificatePem) {
    try {
      return keyUsageEncoding(certificateDer(certificatePem)) ==
          KeyUsageEncoding.notDer;
    } on FormatException {
      // Not a certificate this can read: a TLS stack cannot either.
      return true;
    }
  }

  /// The SHA-256 fingerprint of [certificatePem], lowercase hex, colon
  /// separated — the form a person can compare by eye and a client can pin.
  ///
  /// Computed over the DER bytes, which is what every other tool means by a
  /// certificate fingerprint; taking it over the PEM text would produce a
  /// number that matches nothing else.
  static String certificateFingerprint(String certificatePem) {
    final der = base64.decode(
      certificatePem
          .replaceAll('-----BEGIN CERTIFICATE-----', '')
          .replaceAll('-----END CERTIFICATE-----', '')
          .replaceAll(RegExp(r'\s'), ''),
    );
    final digest = sha256.convert(der);
    return digest.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join(':');
  }

  /// Generates a key and self-signed certificate (fhirant_crypto: ECDSA
  /// P-256, CN and DNS name `localhost`, serverAuth) and stores both.
  ///
  /// Ten years. Paired clients pin this certificate's fingerprint, so a new
  /// certificate is a re-pair of every client; a one-year certificate forced
  /// that yearly and was never rotated in the app anyway (REVIEW-2026-09-06
  /// section 6). Ten years outlives the device.
  Future<Map<String, String>> generateSelfSignedCertificate() async {
    try {
      FhirantLogging().logInfo('Generating TLS key and certificate...');
      final identity = generateTlsIdentity();
      await savePrivateKey(identity.privateKeyPem);
      await saveCertificate(identity.certificatePem);
      FhirantLogging().logInfo(
        'Self-signed certificate generated successfully.',
      );
      return {
        'privateKey': identity.privateKeyPem,
        'certificate': identity.certificatePem,
      };
    } catch (e) {
      FhirantLogging().logError(
        'Error generating self-signed certificate: $e',
      );
      rethrow;
    }
  }

  /// Generate a secure 256-bit encryption key
  static String generateEncryptionKey() {
    final random = Random.secure();
    final key = List<int>.generate(32, (i) => random.nextInt(256));
    return base64Url.encode(key);
  }
}
