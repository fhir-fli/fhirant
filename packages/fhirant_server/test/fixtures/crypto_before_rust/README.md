# What the pointycastle code made

Made on main 863d7f8 (2026-12-03), before password hashing and AES-GCM moved
to fhirant_crypto (Rust), by `tool/rust_crypto_2026-12-03/make_fixtures.dart`
(its output: `tool/rust_crypto_2026-12-03/make_fixtures.log`). Inputs are in
`plaintexts.dart`.

- `password_hashes.json`: stored hash strings (Argon2id, pointycastle 4.0.0).
  Every one must still verify.
- `backup_envelope.json`: a `$backup` envelope (PBKDF2 + AES-256-GCM, random
  salt and nonce). It must still decrypt to `backupPlaintext`.
- `export_<size>.fhxp`: export files under `exportKey`, file number 7. The
  key and nonces are inputs, so the new code must write these same bytes.

Do not regenerate: these are the old code's answers.
