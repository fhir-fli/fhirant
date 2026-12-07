import 'package:integration_test/integration_test_driver.dart';

/// Runs an integration test on a device in profile mode
/// (tool/store_vault_check/run.sh): the debug build's 198 MB kernel did not
/// fit the emulator.
Future<void> main() => integrationDriver();
