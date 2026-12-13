import 'dart:convert';

/// The passphrase of test/fixtures/restore_scan_backup.json. A test value,
/// guarding nothing.
const restoreScanFixturePassphrase = 'restore-scan-fixture';

/// The EICAR anti-virus test file, base64 (as test_docker.sh has it).
const _eicarB64 = 'WDVPIVAlQEFQWzRcUFpYNTQoUF4pN0NDKTd9JEVJQ0FSLVNUQU5EQVJELUFO'
    'VElWSVJVUy1URVNULUZJTEUhJEgrSCo=';

/// What the fixture holds: Binary/restored-bad (EICAR) and
/// Binary/restored-ok ("a clean file").
final String restoreScanFixtureBundle = jsonEncode({
  'resourceType': 'Bundle',
  'type': 'collection',
  'entry': [
    {
      'resource': {
        'resourceType': 'Binary',
        'id': 'restored-bad',
        'contentType': 'text/plain',
        'data': _eicarB64,
      },
    },
    {
      'resource': {
        'resourceType': 'Binary',
        'id': 'restored-ok',
        'contentType': 'text/plain',
        'data': 'YSBjbGVhbiBmaWxl',
      },
    },
  ],
});
