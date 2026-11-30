# Device checks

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
