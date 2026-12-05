# Argon2id and AES-256-GCM move from pointycastle to fhirant_crypto (2026-12-03)

Base = main 863d7f8 (pointycastle 4.0.0). New = branch `rust-argon2-aes-gcm`
(fhirant_crypto: RustCrypto `argon2` 0.6.0, ring 0.17.14 AES-256-GCM; Rust
1.100.1). Laptop, x86_64.

## Same answers

- RFC 9106 section 5.3 Argon2id vector: matches (Rust test and Dart test).
- NIST CAVP gcmEncryptExtIV256.rsp + gcmDecrypt256.rsp, every case with a
  96-bit IV and 128-bit tag: 750 cases, 559 seal to the listed ciphertext
  and tag, all 750 open as listed (191 refused as marked FAIL).
  `packages/fhirant_crypto/tool/nist_gcm_vectors.py`.
- What pointycastle made on 863d7f8 (`make_fixtures.dart`, committed
  before the change): 8 stored password hashes (4 parameter sets incl.
  p=2 and p=4) all verify, and the production-parameter ones are
  re-made byte for byte; a backup envelope restores; 4 export files
  (0, 1,000, 65,536, 132,072 bytes) decrypt, and encrypting again writes
  the same bytes.
- Mutations caught: Argon2 version 0x10 (2 tests), seal ignoring
  associated data (3), hasher ignoring lanes (2 fixtures).

## Speed (`bench.dart`, AOT `dart build cli`, runs base, new, new, base; `bench.tsv`)

| Job | Base median ms (min-max) | New median ms (min-max) | Runs each |
|---|---|---|---|
| Password hash, m=19456 t=2 p=1 | 153.7 (130.3-189.0) | 20.4 (16.7-32.3) | 40 |
| Backup 8 MiB, encrypt + decrypt (includes PBKDF2 210,000 x2, unchanged) | 13,799.6 (12,161.6-14,003.8) | 1,256.7 (1,240.7-1,271.4) | 10 |
| Export file 64 MiB, encrypt + decrypt, 64 KiB frames | 97,330.9 (87,880.6-117,838.4) | 280.1 (266.7-304.7) | 10 |

On the OnePlus (2026-12-04, `tool/device_checks/RESULTS.md`), median
over HTTPS: sign-in 0.271 -> 0.118 s, a 16.2 MB backup envelope 18.0 ->
5.4 s, a Patient export 11.6 -> 0.55 s and its 10.1 MB download 12.5 ->
0.30 s; /health, with no crypto, 0.051 and 0.053 s. Sign-in, backup
restore and export files made before the change all read after it.

## Docker image (`docker_build.sh`, `--no-cache`, `docker.tsv`)

| Build | Seconds | Image bytes |
|---|---|---|
| base1 | 208.9 | 1,531,561,800 |
| new1 | 289.5 | 1,533,963,016 |
| new2 | 254.6 | 1,533,963,011 |
| base2 | 191.1 | 1,531,561,808 |

Build +46 to +98 s (+22 to +50%). Per step, from the `--progress=plain`
logs: most of it is in `dart build cli` (base 142.0 and 159.4 s, new
192.9 and 225.2 s); the apt step, which now also installs curl, took
32.7 and 34.3 s against 24.9 and 26.2; installing rustup is under 3 s. Inside
that step, timed alone in dart:stable (`docker_split/split.sh`, 2026-12-04):
rustup 5.1 s; the toolchain rust-toolchain.toml pins, 28.5 s and 1.9 GB,
because it fetches all ten targets; `cargo build --release` of the crate
(74 crates in the lock) 15.1 s. The image needs only x86_64 Linux: that
target alone is 12.9 s and 600 MB (`docker_split/host_only.sh`), so the
nine others cost about 16 s of each build, and nothing in the image.
Image +2.4 MB (`lib/libfhirant_crypto.so`, 794,840 bytes).
`test_docker.sh` against the new image: 56 passed, 0 failed
(`test_docker.new.log`).

## Not moved

`dart_jsonwebtoken` 3.4.1 signs and checks the server's HS256 tokens with
pointycastle's HMAC (`lib/src/algorithms.dart`, `pc.Mac('SHA-256/HMAC')`),
so pointycastle is still in the server's dependencies through it.
Kept, by Grey's decision 2026-12-05: HS256 there costs about 20 us a
token more than package:crypto (`packages/fhirant_server/tool/jwt_bench_2026-12-05`).
