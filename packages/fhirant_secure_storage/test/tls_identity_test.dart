import 'package:fhirant_crypto/fhirant_crypto.dart';
import 'package:fhirant_secure_storage/fhirant_secure_storage.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// The same fixtures fhirant_crypto's own tests connect a Dart client to.
import '../../fhirant_crypto/test/fixtures.dart';

/// The identity the phone's server serves: kept when a Dart client can read
/// it, replaced once when it is a basic_utils certificate a Dart client
/// refuses (fhirant_crypto `tls_identity_test.dart`).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<({String privateKey, String certificate})> load(
    Map<String, String> stored,
  ) {
    FlutterSecureStorage.setMockInitialValues(stored);
    return SecureStorageService().loadOrCreateTlsIdentity();
  }

  Map<String, String> pair(String certificate, String key) => {
        SecureStorageService.certificateKey: certificate,
        SecureStorageService.privateKeyKey: key,
      };

  test('an empty store gets a new identity, stored', () async {
    final identity = await load({});
    expect(
      keyUsageEncoding(certificateDer(identity.certificate)),
      KeyUsageEncoding.der,
    );
    final storage = SecureStorageService();
    expect(await storage.getCertificate(), identity.certificate);
    expect(await storage.getPrivateKey(), identity.privateKey);
    // A second start reuses it, so the fingerprint stays.
    final again = await storage.loadOrCreateTlsIdentity();
    expect(again.certificate, identity.certificate);
  });

  test('a basic_utils certificate is replaced and the store updated', () async {
    final identity =
        await load(pair(basicUtilsCertificatePem, basicUtilsPrivateKeyPem));
    expect(identity.certificate, isNot(basicUtilsCertificatePem));
    expect(identity.privateKey, isNot(basicUtilsPrivateKeyPem));
    expect(
      keyUsageEncoding(certificateDer(identity.certificate)),
      KeyUsageEncoding.der,
    );
    expect(await SecureStorageService().getCertificate(), identity.certificate);
  });

  test('a certificate a Dart client reads is kept, with its key', () async {
    for (final certificate in [
      basicUtilsNoKeyUsagePem,
      opensslRsaCertificatePem,
    ]) {
      final identity = await load(pair(certificate, basicUtilsPrivateKeyPem));
      expect(identity.certificate, certificate);
      expect(identity.privateKey, basicUtilsPrivateKeyPem);
    }
  });

  test('stored text that is no certificate is replaced', () async {
    final identity = await load(pair('not a certificate', 'not a key'));
    expect(
      keyUsageEncoding(certificateDer(identity.certificate)),
      KeyUsageEncoding.der,
    );
  });
}
