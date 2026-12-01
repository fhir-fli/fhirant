# Rust trial: the phone server's TLS certificate from rcgen (2026-12-01)

The certificate moved from basic_utils 5.8.2 (Dart; no commit since
2025-02) to rcgen 0.14.10 (Rust, rustls project, on ring) in the new package
`packages/fhirant_crypto`, built by a Dart build hook (native_toolchain_rust
1.1.1) and called through `dart:ffi`. Rust 1.100.1, installed user-local
with rustup (`~/.cargo/bin`, PATH not modified).

Base = main e0a198b. New = be514db (the app and server code are identical:
`git diff e0a198b be514db -- packages/fhirant/lib packages/fhirant_server/lib`
is empty; only the certificate's maker changed).

## The certificate

| | basic_utils (before) | rcgen (after) |
|---|---|---|
| Key | RSA 2048 | ECDSA P-256 (ring cannot make RSA keys; RFC 5480 key) |
| Key usage | digitalSignature, keyEncipherment | digitalSignature (RFC 5480 section 3: no keyEncipherment on an EC key) |
| Key usage bytes | `03 03 01 A0 01` (unused bit set; X.690 11.2.1) | `03 02 07 80`, what OpenSSL 3.5.5 writes for the same request |
| Dart `HttpClient` | `CANNOT_PARSE_LEAF_CERT` | connects |

Tests: `packages/fhirant_crypto/test/tls_identity_test.dart` (12, read back
through OpenSSL; a Dart client against each certificate) and
`packages/fhirant_secure_storage/test/tls_identity_test.dart` (4: a stored
basic_utils certificate is replaced once, a readable one is kept). The
replace tests failed with the replacement switched off.

## Build cost

`measure_build.sh`: release APK, three Android ABIs, each build from a fresh
`git worktree`, both orders (`runs/2026-12-01/builds.tsv`).

| Build | Seconds | APK bytes |
|---|---|---|
| base, first | 340.6 | 258,292,834 |
| new, second | 317.7 | 259,554,705 |
| new, first | 322.0 | 259,554,705 |
| base, second | 323.1 | 258,292,834 |

No build-time difference shows: the two base builds differ by 17.5 s, more
than base and new do. CI's `build` job: 628 s on this branch against 491,
495 and 496 s for the last three runs on main (one run; it includes rustup
downloading the toolchain and its ten targets, and building the crate for
three packages' tests).

APK +1,261,871 bytes. Per phone, arm64: `libfhirant_crypto.so` 630,288
bytes, and the Dart code (`libapp.so`) 131,072 bytes smaller without
basic_utils (`runs/2026-12-01/*.libs.txt`, uncompressed sizes).

## Argon2id speed, for the next step

`argon2_speed/`: m=19456 KiB, t=2, p=1, 32 bytes (fhirant_server's
`PasswordHasher`), 20 hashes each on this laptop, same password and salt
(`runs/2026-12-01/argon2_speed.tsv`). Both gave the same digest.

| | median ms | min | max |
|---|---|---|---|
| Dart, pointycastle, AOT-compiled | 148.6 | 136.1 | 169.5 |
| Rust, RustCrypto `argon2` 0.6.0 | 22.8 | 21.6 | 35.1 |

On a phone: unmeasured.

## OnePlus CPH2749, Android 16

Raw files: `runs/2026-12-01/oneplus/`.

1. Old build (5a0a96c, installed 2026-11-29), Secure mode, server started:
   key usage `03 03 01 A0 01`; `dart_client_probe.dart` through
   `adb forward`: `CANNOT_PARSE_LEAF_CERT`.
2. New build installed over it (data kept), opened: the server started with
   a new certificate, ECDSA P-256, key usage `03 02 07 80` (critical);
   fingerprint 64:29:ec:…, the same on the app's screen; the probe: 200.
3. Opening the app with the foreground service already serving
   (`adopt_trial.sh`, the 2026-11-29 handover procedure; `summarize_adopt.py`):

| Trial | Build | Certificate | Result |
|---|---|---|---|
| adopt1, adopt5, adopt6 | new | rcgen | adopted 3/3: uptime kept counting, no failed poll |
| base-newcert1 | base | rcgen (kept from the new build) | adopted |
| base-oldcert1, base-oldcert2 | base, fresh install, Experimentation mode | basic_utils | taken over 2/2: uptime back to 0 within 1.5 s of the open, no failed poll |

So the app's "is a server already answering" check failed because of the
certificate: same code, the old certificate is taken over, the new one
adopted. On 2026-11-29 the Play build (old certificate) was taken over 2/2
(`tool/background_survival/RESULTS.md`).

Void trials, kept: `void-adopt2/3/4`. Crashing the app a minute apart made
Android stop restarting the service (dumpsys: crashCount=3, next restart in
55 min), so nothing was serving to adopt. Later trials let the app serve
300 s first.

The base build's fresh install was then upgraded to the new build again
(data kept): key usage `03 02 07 80`, probe 200.

Left on the phone: the new build, Experimentation mode, server stopped, no
service, adb forward and reverse removed. Reinstalling fresh for the control
removed the Secure-mode store of 2026-11-29 and its `admin` account (the
OnePlus refuses `pm clear` from adb, so it was an uninstall).
