# Device checks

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
