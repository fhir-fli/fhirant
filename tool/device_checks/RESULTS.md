# Device checks

## Speed on the phone, before and after #136 (2026-12-04)

Same OnePlus, same store: release builds of 863d7f8 (pointycastle) and
a61ec43 (Rust) installed over each other in the order new, old, old,
new (`rust_crypto_speed_ab.sh`). Store: 2,000 Patients of about 4 KB
(`rust_crypto_speed.sh load`) plus 393 from the hang probes below.
Times are curl's total over `adb forward`, HTTPS. Every one of the 156
requests answered 200 (`runs/2026-12-04-speed/times.tsv`,
`summary.tsv`).

| Job | Old median s (min-max) | New median s (min-max) | Runs each |
|---|---|---|---|
| GET /health (no crypto: the floor) | 0.051 (0.009-0.074) | 0.053 (0.013-0.066) | 40 |
| Sign-in (Argon2id verify) | 0.271 (0.215-0.332) | 0.118 (0.104-0.270) | 16 |
| `$backup` envelope, 16.2 MB (PBKDF2 210,000, unchanged, then AES-GCM) | 17.975 (17.783-18.158) | 5.431 (4.420-6.366) | 10 |
| `Patient/$export`, kick-off to complete (writes AES-GCM frames) | 11.582 (11.232-14.879) | 0.546 (0.475-0.806) | 6 |
| Download of its 10.1 MB file (decrypts the frames) | 12.503 (11.377-15.025) | 0.297 (0.277-0.350) | 6 |

The credential routes allow 10 requests a minute, so a run signs in 8
times; the first attempt asked for 20 and was voided
(`times_void_ratelimited.tsv`).

### The server stopped answering twice (not reproduced)

Twice on a61ec43 the server stopped answering everything, over adb and
over Wi-Fi, with the process at 0% CPU and every thread asleep; Stop
then sat at "Stopping..." until the app was force-stopped. Both times
the request in flight was a transaction Bundle (POST /), sent within
about 10 s of starting the server from the Start button: first 200
Patients (855 KB, no answer in 600 s), then 1 Patient (4,316 bytes, no
answer in 60 s; `ladder.tsv` line 1). The phone had 346 MB of memory
free and 7 GB in swap. The same 200-Patient transaction took 1.47 s
on the laptop's CLI server. Not reproduced in 31 transactions after that:
20 in `ladder.tsv` (1 to 200 Patients; after a Stop and Start, after a
force-stop, and twice in the second hang's exact order: Stop,
force-stop, open, Start, close the "Keep fhirant running" dialog,
transaction), 1 in `probes.txt`, and the 10 of the load (200 each,
`load.log`). Found 2026-12-05: a deadlock in fhir_db 0.16.4, made
to happen every time by a search sent with the transaction, on 863d7f8
too (`tool/server_hang_2026-12-05/RESULTS.md`). The release
build logs nothing to logcat (`logcat_hang.txt`, 9 lines, none from
the server).

Left: every test Patient deleted, checked by reading each id back (0 of
2,393 answer 200; `deletes.tsv`), server stopped, Experimentation mode,
adb forward removed, a61ec43 installed. The account `devcheck` stays.

## Passwords and backups after Argon2id and AES-GCM moved to Rust (2026-12-04)

OnePlus CPH2749, Android 16. The app installed 2026-11-30 (before #136:
Argon2id and AES-256-GCM in pointycastle) was upgraded in place to a
release build of main a61ec43 (#136), same signing key, data kept. The
APK carries `libfhirant_crypto.so` for arm64-v8a (679,416 bytes),
armeabi-v7a and x86_64 (`runs/2026-12-04/apk_libs.txt`).

Before the upgrade, through the app: Secure mode, account `devcheck`
created (its password hashed by pointycastle on the phone). Then over
HTTPS through `adb forward` (`rust_crypto_check.sh before`): sign-in,
Patients devcheck-b1..b3, a `$backup` in the Bundle envelope, a
`Patient/$export` and its file downloaded. After the upgrade
(`rust_crypto_check.sh after`), 25 of 25 steps passed
(`runs/2026-12-04/after/steps.tsv`):

| Check | Result |
|---|---|
| Sign in with the password pointycastle hashed | 200; wrong password 401 |
| The export file pointycastle wrote, downloaded again (Rust decrypts) | 200, same bytes as before the upgrade |
| Restore the envelope pointycastle wrote, Patients deleted first | 18 saved, the 3 Patients back |
| Same envelope, wrong passphrase | 400 "wrong passphrase, or the file has been altered", nothing restored |
| New envelope (Rust) restored | 3 Patients back |
| New export (Rust) | file served, holds devcheck-b1 |
| Change password (Rust hash), sign in with the new one | 200; the old one 401 |

In the app itself, after the upgrade: Administration sign-in with the
old password opened the Accounts tab; a wrong password showed "Invalid
username or password". Restore from the pointycastle envelope picked in
the file picker, Patients deleted first: "Restored 18 records.", and the
3 Patients answered 200 again (`runs/2026-12-04/ui_restore/`).

Not checked: speed on the phone; the app's own Export button, which
writes an SQLCipher file and does not use the code that moved.

Driving: `ui.py` (uiautomator). Gboard dropped characters from a string
sent with one `input text` (24 sent, 3 to 9 arrived), so `ui.py type`
sends one character per call. Tokens removed from the saved responses.

Left: test Patients and both export jobs deleted, the pushed file
removed, server stopped, Experimentation mode as before, adb forward
removed. The account `devcheck` stays in the store.

## A write the Administration screen makes reaches the server's subscribers (2026-11-29)

OnePlus CPH2749, Android 16. Release build of main 5a0a96c (#133), signed
with our key, installed after removing the Play Store copy (Grey: "I don't
need the data"). Fresh store, Secure mode, server started from the screen.
Laptop: `subscriber_listen.py` over `adb forward tcp:18080 tcp:8080`
(Subscription `devtest`, websocket, `Patient?family=Okello`); a peer
fhirant (CLI, http, port 18090, reached by the phone through
`adb reverse`) holding Patient `devtest-p1`, family Okello.

| Step | Result |
|---|---|
| Control: PUT Patient/devtest-p0 (Okello) from the laptop through the phone's server | ping at 02:27:48.37 |
| Administration → Sync → peer `http://127.0.0.1:18090`, signed in there as its admin | Patient/devtest-p1 saved on the phone 02:29:56.300 (AuditEvent agent `admin`); ping at 02:29:56.559 |

Raw: `runs/2026-11-29/listen.tsv`. Before #133 a sync from this screen
wrote through the console's own router, whose subscription service holds
no websocket (`console_write_reaches_subscribers_test.dart`).

Found on the way, not fixed:

- **A Dart client cannot connect to the phone's server over HTTPS.** A
  Dart `HttpClient` whose `badCertificateCallback` returns true fails the
  handshake with `CANNOT_PARSE_LEAF_CERT(ssl_cert.cc:392)` (on the laptop,
  this repo's Dart SDK). The certificate (fhirant_secure_storage, through
  basic_utils 5.8.2) encodes Key Usage as BIT STRING `03 03 01 A0 01`:
  one unused bit, and it is set, which DER forbids (X.690 11.2.1); for
  digitalSignature + keyEncipherment DER is `03 02 05 A0`. OpenSSL (curl,
  Python) accepts it; BoringSSL refuses it. The app's own "is a server
  already answering" check (`ServerState._serverAnswers`) is a Dart
  `HttpClient` call of the same kind, so it would answer false every time;
  not confirmed on the phone (the release build logs nothing).
- **A sync sends the specification's own SearchParameters to the peer.**
  The app loads the base specification into the store as resources (4,224
  on a fresh install). The sync wrote 2,805 to the peer; the peer refused
  1,414 SearchParameters (1,360 "defined by the specification; an upload
  cannot redefine it", 46 composite, 8 with no expression), shown as "not
  written: the next sync tries them again". The peer had no specification
  loaded (no `--spec-path`). Counts: `runs/2026-11-29/sync_failures.txt`
  from `summarize_sync_failures.py runs/2026-11-29/sync_status.json`.

Left: test records deleted (Subscription/devtest, Patient/devtest-p0,
devtest-p1), server stopped, no service, adb forward and reverse removed.
The app stays installed, Secure mode, one account `admin`.

## Secure mode locks the store: upgrade on a real phone (2026-12-07)

OnePlus CPH2749, Android 16, screen lock a password. The app from
2026-12-05 (Secure mode, account `devcheck`) was upgraded in place to a
release build of main 6eef55c (#147), same signing key, data kept. Driven
over USB with `ui.py`; the phone's own prompt read from uiautomator and
logcat (`BiometricService/AuthSession`, `LockSettingsService`).

| Step | Result |
|---|---|
| First open after the upgrade | sign-in screen (store opened with the old key kept in the clear, not yet locked) |
| Sign in `devcheck` | in; recovery code shown once (the store is now locked; the plain key deleted) |
| App closed (force-stop) and opened | "The records on this phone are locked…", with "No administrator can sign in" |
| Sign in, phone prompt, right password (Grey, 13:34) | prompt dismissed reason 7 (confirmed); app opened |
| Sign in, phone prompt, wrong password | prompt says "Wrong password", stays up; records closed |
| Back out of the prompt | dismissed reason 3, error 10 (user cancelled); app shows "The phone's screen lock was not confirmed." |

The OnePlus shows its own title ("Enter Lock screen password") in place
of ours ("Open FHIR ANT"); our subtitle shows. Not checked here: the five
wrong app-password tries and 15-minute wait (unit tests cover it), the
recovery code on the phone.
