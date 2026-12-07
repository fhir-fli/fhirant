import 'dart:io';
import 'dart:typed_data';

import 'package:fhirant/src/services/store_locks.dart';
import 'package:fhirant/src/services/store_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

/// The phone's vault (android StoreVault.kt) on a real Android: it seals
/// with no one at the phone, and opens only after the screen lock is
/// confirmed. Run by tool/store_vault_check/run.sh, which sets a PIN on the
/// device and answers each prompt: the first and third with the PIN, the
/// second by backing out.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the vault seals without the screen lock and opens only with it',
      (tester) async {
    const vault = PlatformStoreVault();
    final status = await vault.status();
    // ignore: avoid_print
    print('VAULT_STATUS lock=${status.screenLockSet} '
        'level=${status.securityLevel} ${status.platform}');
    expect(status.screenLockSet, isTrue);

    final secret = Uint8List.fromList(List<int>.generate(76, (i) => i));
    final sealed = await vault.seal(secret);
    // RSA-2048: one 256-byte block.
    expect(sealed, hasLength(256));

    // Prompt 1: the PIN.
    expect(await vault.open(sealed), secret);

    // Prompt 2: backed out.
    await expectLater(
      vault.open(sealed),
      throwsA(
        isA<VaultException>()
            .having((e) => e.failure, 'failure', VaultFailure.cancelled),
      ),
    );

    // Prompt 3: the PIN, through the store lock as the app uses it.
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/vault_check');
    if (dir.existsSync()) await dir.delete(recursive: true);
    final locks = StoreLocks(dir, vault);
    await locks.lock('admin-one', 'Admin-own-pass-7q', 'the-store-key');
    final opened = await locks.unlock('admin-one', 'Admin-own-pass-7q');
    expect(
      opened,
      isA<Unlocked>().having((u) => u.storeKey, 'key', 'the-store-key'),
    );
    // ignore: avoid_print
    print('VAULT_CHECK_DONE');
  });
}
