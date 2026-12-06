# fhir_db 0.16.5: the store's setup runs while it opens (2026-12-05)

The phone server hang (`tool/server_hang_2026-12-05`, PR #142) came from
fhir_db doing its setup on the first save or search. fhir_db 0.16.5
(fhir-fli/fhir_db #33, published, tag v0.16.5) does it while the
database opens, in `FhirDb.prepareStore`; fhirant_db's own `migration`
now wires `beforeOpen: prepareStore`.

## Tests that fail on 0.16.4 and pass on 0.16.5

| Test | 0.16.4 | 0.16.5 |
|---|---|---|
| fhir_db `test/setup_at_open_test.dart` (4) | 4 failed | 4 passed |
| fhirant_db `test/unit/setup_at_open_test.dart` (4) | 4 failed (`fhirant_db_new_test_on_0.16.4.log`) | passed |
| fhirant_server `test/integration/search_and_transaction_at_start_test.dart` (2) | 2 failed, "no answer" (`server_new_test_on_0.16.4.log`) | passed in 22 of 23 runs (`server_new_test_diag*.log`, 8 under the full suite's load) |

The one failed run of the 23 timed out at 30 s, with the full suite
running alongside. Where it stopped is unknown: it had no per-step
limits then. Each step now has its own limit. One further run hung in
"Running build hooks" before any test loaded.

## Suites on published 0.16.5

fhir_db 86; fhir_r4_db (dev branch) 511; fhirant_db 165; app 49;
fhirant_server 1,871 (`server_tests_0.16.5_run2.log`). format and
analyze clean in all three fhirant packages.

The first server run on 0.16.5 (`server_tests_0.16.5.log`) had one
failure, `store_open_test.dart` "a save waits for another connection's
write, and so does an open": BEGIN IMMEDIATE got "database is locked".
It ran while the APK built. Not reproduced: 6 runs alone, 4 under full
CPU load and 3 under heavy disk writes on 0.16.5, and the same 7 loaded
runs on 0.16.4 (fhirant main) all passed (`store_open_*.log`); the next
full run passed. Cause unknown.

## App test changed: `administration_screen_test.dart`

On 0.16.5 "register an app, change its addresses, remove it" hung every
run (`app_admin_fix.log`; 0.16.4 passed, `app_admin_0.16.4.log`).
Bisected (`bisect_*.log`): the change counter's table made at open was
enough. Statement log (`app_admin_until.log`): the screen's audit write,
started on the test's fake clock, ran a statement; the test body then
read the store in `runAsync` and waited forever. drift's lock comment
(drift 2.34.3 `utils/synchronized.dart`) describes this case: the lock is
released through a microtask in the zone that took it, and the fake
zone's microtasks run only when the test pumps. The test now reads the
store with `fromStore`, which pumps while it waits; its assertions are
unchanged. 3 of 3 runs passed (`app_admin_fix_run*.log`). The app itself
has no fake clock.

## Phone (OnePlus CPH2749, Experimentation mode)

`phone_race.py`, each try force-stops the app, opens it, taps Start,
then sends a transaction alone (control) or with a search
(`race.tsv`): race 8 of 8 answered 200 in 0.19-0.27 s with /health 200;
control 4 of 4. Before (a61ec43, fhir_db 0.16.4): race 5 of 5 froze. A
restart per try checked by the app's process id (29374, then 29817;
`restart_check.log`).

`void_second_phone/`: a first set run after a Pixel 7 was plugged in.
The script's plain `adb` calls could not pick a phone, and the app may
not have restarted between tries. Not counted. `phone_race.py` and
`device_checks/restart_server.sh` now name the OnePlus.

Left: Patient/race-1 deleted (410), server stopped, app force-stopped,
adb forward removed, this build installed (`fhir_db_0.16.5.apk` in
`~/.cache/claude-tmp/fhirant-apks/`).
