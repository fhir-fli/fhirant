// The inputs of the fixtures in this folder. The outputs were made by the
// pointycastle code on main 863d7f8 (2026-12-03) with
// tool/rust_crypto_2026-12-03/make_fixtures.dart; see README.md.
import 'dart:typed_data';

/// Passwords hashed at the production parameters. Salts are
/// `PasswordHasher.generateSalt()`'s shape (44 characters) except where a
/// case says otherwise.
const List<({String password, String salt})> passwordCases = [
  (
    password: 'correct horse battery staple',
    salt: 'q1xQhH5mDqJ3c6vY0cS6xg3oN2l4mR9tVb8sUe7wZkA=',
  ),
  (password: '', salt: 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8='),
  (
    password: 'Contraseña-segura-Ñandú-中文-🔐',
    salt: 'nV0q3yJpX8bKcT2wR5aZ1dH6fL9mE4gS7uQ0iO3kW2U=',
  ),
  (
    password:
        'a-long-passphrase-of-many-words-repeated-a-long-passphrase-of-many-'
            'words-repeated-a-long-passphrase-of-many-words-repeated-'
            'to-pass-128',
    salt: 'Zm9vYmFyYmF6cXV4cXV1eGNvcmdlZ3JhdWx0Z2FycGw=',
  ),
  // Eight bytes: the shortest salt the RustCrypto argon2 crate takes
  // (MIN_SALT_LEN, after the reference implementation).
  (password: 'eight-byte salt', salt: '12345678'),
];

/// Other parameter sets a stored hash may name.
const List<({String password, String salt, int m, int t, int p})>
    otherParameters = [
  (
    password: 'lanes-and-passes',
    salt: 'cGFyYW1ldGVyLXNldC1vbmUtc2FsdC1mb3ItdGVzdHM=',
    m: 8192,
    t: 3,
    p: 2,
  ),
  (
    password: 'four lanes',
    salt: 'cGFyYW1ldGVyLXNldC10d28tc2FsdC1mb3ItdGVzdHM=',
    m: 19456,
    t: 2,
    p: 4,
  ),
  (
    password: 'small memory',
    salt: 'cGFyYW1ldGVyLXNldC10aHJlZS1zYWx0LWZvci10ZXN0',
    m: 64,
    t: 1,
    p: 1,
  ),
];

const backupPassphrase = 'a backup passphrase, 2026-12-03 ✓';

/// A small transaction Bundle with non-ASCII text.
const backupPlaintext =
    '{"resourceType":"Bundle","type":"transaction","entry":[{"resource":'
    '{"resourceType":"Patient","id":"p1","name":[{"family":"Okello",'
    '"given":["Akena"]},{"family":"Núñez","given":["José"]}]}}]}';

/// Sizes in bytes: none, part of a frame, exactly one frame, two frames
/// and part of a third.
const exportSizes = [0, 1000, 65536, 132072];

const exportFileNumber = 7;

final Uint8List exportKey = Uint8List.fromList(
  List<int>.generate(32, (i) => (i * 7 + 3) & 0xff),
);

/// Deterministic bytes: NDJSON-like lines.
Uint8List exportPlaintext(int size) {
  final line = '{"resourceType":"Observation","id":"o","valueQuantity":'
          '{"value":7.25,"unit":"mmol/L"}}\n'
      .codeUnits;
  return Uint8List.fromList(
    List<int>.generate(size, (i) => line[i % line.length] ^ (i ~/ 977 & 1)),
  );
}
