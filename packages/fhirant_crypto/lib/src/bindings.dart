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
