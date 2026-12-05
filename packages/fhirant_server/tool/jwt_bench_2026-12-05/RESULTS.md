# HS256 token check: pointycastle or package:crypto (2026-12-05)

`bench.dart`, AOT, laptop x86_64, 20,000 checks per round, rounds pc,
crypto, crypto, pc, pc, crypto (`bench.tsv`).

- Same signature from both libraries for the same token: true.
- dart_jsonwebtoken `JWT.verify` (pointycastle HMAC): 35.19-36.05 us a token.
- package:crypto HMAC plus decoding the claims: 7.33-7.56 us.

A first run, before the script was formatted for the analyzer, gave
25.25-26.20 and 5.36-5.45 us; the laptop's load differed. About 20-28 us
a request either way. A phone request with no crypto took 51 ms
(`tool/device_checks/RESULTS.md`, 2026-12-04), so this is under 0.1% of it.
Decided by Grey 2026-12-05 ("We can keep it"): tokens stay on
dart_jsonwebtoken. Not
Rust: an FFI call to save 20 us gains nothing. Not our own code: speed
does not need it, and the library already compares signatures in
constant time, and JwtService pins HS256.

dart_jsonwebtoken 3.4.1 is the newest on pub.dev and still depends on
pointycastle ^4.0.0, so pointycastle stays in the app and server. No
advisory for either package in GitHub's advisory database (14 Pub
advisories in all) or OSV.dev, both of which list jose's
GHSA-vm9r-h74p-hg97 (checked 2026-12-05).
