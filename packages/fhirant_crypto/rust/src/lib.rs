//! Cryptography for fhirant, called from Dart through `dart:ffi`.
//!
//! Every string crossing the boundary is a NUL-terminated UTF-8 C string.
//! A string this library returns is owned by it; the caller hands it back to
//! [`fhirant_string_free`] once it has copied it. Bytes cross as a pointer
//! and a length; the caller owns every byte buffer.

mod aead;
mod password;

use std::ffi::{CStr, CString, c_char};
use std::ptr;

use rcgen::{
    CertificateParams, DistinguishedName, DnType, ExtendedKeyUsagePurpose, KeyPair,
    KeyUsagePurpose, PKCS_ECDSA_P256_SHA256, SerialNumber,
};
use ring::rand::{SecureRandom, SystemRandom};
use time::{Duration, OffsetDateTime};

/// A generated TLS identity, or the reason there is none.
///
/// Exactly one of the two outcomes is set: both PEM strings and no error, or
/// an error and two null pointers.
#[repr(C)]
pub struct FhirantTlsIdentity {
    /// The certificate, PEM ("CERTIFICATE").
    pub certificate_pem: *mut c_char,
    /// The private key, PKCS #8 PEM ("PRIVATE KEY").
    pub private_key_pem: *mut c_char,
    /// Why generation failed.
    pub error: *mut c_char,
}

/// Generates an ECDSA P-256 key and a self-signed certificate for it.
///
/// `common_name` is the subject CN and the one DNS subject alternative name.
/// The certificate is valid from now for `valid_days` days. Key usage is
/// digitalSignature alone: RFC 5480 section 3 lists the key usages an
/// id-ecPublicKey certificate may assert (digitalSignature, nonRepudiation,
/// keyAgreement, and the CA bits), and keyEncipherment is not one of them.
/// Extended key usage is serverAuth (RFC 5280 4.2.1.12).
///
/// # Safety
/// `common_name` must be a valid NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn fhirant_tls_identity_generate(
    common_name: *const c_char,
    valid_days: u32,
) -> FhirantTlsIdentity {
    let name = if common_name.is_null() {
        return failure("common_name is null");
    } else {
        // SAFETY: the caller promises a valid NUL-terminated string.
        match unsafe { CStr::from_ptr(common_name) }.to_str() {
            Ok(s) => s.to_owned(),
            Err(_) => return failure("common_name is not UTF-8"),
        }
    };
    match generate(&name, valid_days) {
        Ok((certificate, key)) => match (CString::new(certificate), CString::new(key)) {
            (Ok(c), Ok(k)) => FhirantTlsIdentity {
                certificate_pem: c.into_raw(),
                private_key_pem: k.into_raw(),
                error: ptr::null_mut(),
            },
            _ => failure("generated PEM contains a NUL byte"),
        },
        Err(e) => failure(&e),
    }
}

fn generate(name: &str, valid_days: u32) -> Result<(String, String), String> {
    let key = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).map_err(|e| e.to_string())?;
    let mut params = CertificateParams::new(vec![name.to_owned()]).map_err(|e| e.to_string())?;
    let mut dn = DistinguishedName::new();
    dn.push(DnType::CommonName, name);
    params.distinguished_name = dn;
    params.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    params.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    let now = OffsetDateTime::now_utc();
    params.not_before = now;
    params.not_after = now + Duration::days(i64::from(valid_days));
    // RFC 5280 4.1.2.2: a positive integer of at most 20 octets, unique per
    // issuer. 16 random octets with the top bit cleared keep it positive.
    let mut serial = [0u8; 16];
    SystemRandom::new()
        .fill(&mut serial)
        .map_err(|_| "no system randomness".to_owned())?;
    serial[0] &= 0x7f;
    params.serial_number = Some(SerialNumber::from_slice(&serial));
    let certificate = params.self_signed(&key).map_err(|e| e.to_string())?;
    Ok((certificate.pem(), key.serialize_pem()))
}

fn failure(message: &str) -> FhirantTlsIdentity {
    FhirantTlsIdentity {
        certificate_pem: ptr::null_mut(),
        private_key_pem: ptr::null_mut(),
        error: error_string(message),
    }
}

/// `message` as a string the caller frees with [`fhirant_string_free`].
pub(crate) fn error_string(message: &str) -> *mut c_char {
    CString::new(message.replace('\0', " "))
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

/// The `len` bytes at `p`; empty when `len` is 0, whatever `p` is. A null
/// `p` with a length is an error, never read as empty.
///
/// # Safety
/// When `len` is not 0, `p` must be valid for reading `len` bytes for the
/// lifetime the caller gives the slice.
pub(crate) unsafe fn bytes<'a>(p: *const u8, len: usize) -> Result<&'a [u8], &'static str> {
    if len == 0 {
        Ok(&[])
    } else if p.is_null() {
        Err("a null pointer was given a length")
    } else {
        // SAFETY: the caller promises `p` is valid for `len` bytes.
        Ok(unsafe { std::slice::from_raw_parts(p, len) })
    }
}

/// Frees a string this library returned. Null is ignored.
///
/// # Safety
/// `s` must be null or a pointer this library returned and has not freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn fhirant_string_free(s: *mut c_char) {
    if !s.is_null() {
        // SAFETY: the pointer came from CString::into_raw in this library.
        drop(unsafe { CString::from_raw(s) });
    }
}
