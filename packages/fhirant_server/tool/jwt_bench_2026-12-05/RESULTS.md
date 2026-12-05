# HS256 token check: pointycastle or package:crypto (2026-12-05)

`bench.dart`, AOT, laptop x86_64, 20,000 checks per round, rounds pc,
crypto, crypto, pc, pc, crypto (`bench.tsv`).

- Same signature from both libraries for the same token: true.
- dart_jsonwebtoken `JWT.verify` (pointycastle HMAC): 25.25-26.20 us a token.
- package:crypto HMAC plus decoding the claims: 5.36-5.45 us.

About 20 us a request. A phone request with no crypto took 51 ms
(`tool/device_checks/RESULTS.md`, 2026-12-04), so this is under 0.1% of it.
Recommendation (2026-12-05, not yet decided by Grey): tokens stay on
dart_jsonwebtoken. Not
Rust: an FFI call to save 20 us gains nothing. Not our own code: speed
does not need it, and the library already compares signatures in
constant time, and JwtService pins HS256.
