import 'package:fhirant/src/services/store_vault.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 2026-12-09: the OnePlus's StrongBox drops a decryption left open over
  // about 20 s, so the phone asks once more; the second prompt says why.
  test('opening sends the words for a second try', () async {
    Map<Object?, Object?>? sent;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fhirant/store_vault'),
            (call) async {
      sent = call.arguments as Map<Object?, Object?>;
      return Uint8List(1);
    });
    await const PlatformStoreVault().open(Uint8List(4));
    expect(sent?['retry'], 'That took too long. Please try again.');
  });
}
