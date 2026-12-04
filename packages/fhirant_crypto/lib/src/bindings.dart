// The C functions of the Rust crate in `rust/src/lib.rs`. The asset id is
// this library's URI, which is the name `hook/build.dart` gives the built
// library.
import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// `FhirantTlsIdentity` in `rust/src/lib.rs`.
final class NativeTlsIdentity extends Struct {
  external Pointer<Utf8> certificatePem;
  external Pointer<Utf8> privateKeyPem;
  external Pointer<Utf8> error;
}

@Native<NativeTlsIdentity Function(Pointer<Utf8>, Uint32)>(
  symbol: 'fhirant_tls_identity_generate',
)
external NativeTlsIdentity fhirantTlsIdentityGenerate(
  Pointer<Utf8> commonName,
  int validDays,
);

@Native<Void Function(Pointer<Utf8>)>(symbol: 'fhirant_string_free')
external void fhirantStringFree(Pointer<Utf8> s);

@Native<
  Pointer<Utf8> Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Uint32,
    Uint32,
    Uint32,
    Pointer<Uint8>,
    Size,
  )
>(symbol: 'fhirant_argon2id')
external Pointer<Utf8> fhirantArgon2id(
  Pointer<Uint8> password,
  int passwordLen,
  Pointer<Uint8> salt,
  int saltLen,
  Pointer<Uint8> secret,
  int secretLen,
  Pointer<Uint8> data,
  int dataLen,
  int memoryKib,
  int iterations,
  int lanes,
  Pointer<Uint8> out,
  int outLen,
);

@Native<
  Pointer<Utf8> Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
  )
>(symbol: 'fhirant_aes256gcm_seal')
external Pointer<Utf8> fhirantAes256GcmSeal(
  Pointer<Uint8> key,
  int keyLen,
  Pointer<Uint8> nonce,
  int nonceLen,
  Pointer<Uint8> aad,
  int aadLen,
  Pointer<Uint8> plaintext,
  int plaintextLen,
  Pointer<Uint8> out,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
  )
>(symbol: 'fhirant_aes256gcm_open')
external int fhirantAes256GcmOpen(
  Pointer<Uint8> key,
  int keyLen,
  Pointer<Uint8> nonce,
  int nonceLen,
  Pointer<Uint8> aad,
  int aadLen,
  Pointer<Uint8> ciphertext,
  int ciphertextLen,
  Pointer<Uint8> out,
);
