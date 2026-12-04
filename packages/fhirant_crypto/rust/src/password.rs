//! Argon2id (RFC 9106), by the RustCrypto `argon2` crate.

use std::ffi::c_char;

use argon2::{Algorithm, Argon2, AssociatedData, ParamsBuilder, Version};

use crate::{bytes, error_string};

/// Derives `out_len` bytes into `out` by Argon2id, version 0x13 (RFC 9106
/// section 3.1: `memory_kib` kibibytes, `iterations` passes, `lanes`
/// degree of parallelism). `secret` and `data` are RFC 9106's optional
/// secret K and associated data X; fhirant's password hashes use neither
/// (length 0), and the RFC's test vector uses both.
///
/// Returns null on success, or the reason as a string the caller frees
/// with `fhirant_string_free`; `out` is then untouched or zeroed.
///
/// # Safety
/// Each pointer must be valid for its length (a null pointer is allowed
/// with length 0), and `out` writable for `out_len` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn fhirant_argon2id(
    password: *const u8,
    password_len: usize,
    salt: *const u8,
    salt_len: usize,
    secret: *const u8,
    secret_len: usize,
    data: *const u8,
    data_len: usize,
    memory_kib: u32,
    iterations: u32,
    lanes: u32,
    out: *mut u8,
    out_len: usize,
) -> *mut c_char {
    // SAFETY: the caller promises each pointer is valid for its length.
    let inputs = unsafe {
        (|| {
            Ok::<_, &str>((
                bytes(password, password_len)?,
                bytes(salt, salt_len)?,
                bytes(secret, secret_len)?,
                bytes(data, data_len)?,
            ))
        })()
    };
    let (password, salt, secret, data) = match inputs {
        Ok(i) => i,
        Err(e) => return error_string(e),
    };
    if out.is_null() {
        return error_string("out is null");
    }
    // SAFETY: the caller promises `out` is writable for `out_len` bytes.
    let out = unsafe { std::slice::from_raw_parts_mut(out, out_len) };
    match derive(
        password, salt, secret, data, memory_kib, iterations, lanes, out,
    ) {
        Ok(()) => std::ptr::null_mut(),
        Err(e) => {
            out.fill(0);
            error_string(&e)
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn derive(
    password: &[u8],
    salt: &[u8],
    secret: &[u8],
    data: &[u8],
    memory_kib: u32,
    iterations: u32,
    lanes: u32,
    out: &mut [u8],
) -> Result<(), String> {
    let mut builder = ParamsBuilder::new();
    builder
        .m_cost(memory_kib)
        .t_cost(iterations)
        .p_cost(lanes)
        .output_len(out.len());
    if !data.is_empty() {
        builder.data(AssociatedData::new(data).map_err(|e| e.to_string())?);
    }
    let params = builder.build().map_err(|e| e.to_string())?;
    let argon2 = if secret.is_empty() {
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
    } else {
        Argon2::new_with_secret(secret, Algorithm::Argon2id, Version::V0x13, params)
            .map_err(|e| e.to_string())?
    };
    argon2
        .hash_password_into(password, salt, out)
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::derive;

    /// RFC 9106 section 5.3, the Argon2id test vector (rfc-editor.org text,
    /// read 2026-12-03).
    #[test]
    fn rfc_9106_argon2id_vector() {
        let mut out = [0u8; 32];
        derive(&[1; 32], &[2; 16], &[3; 8], &[4; 12], 32, 3, 4, &mut out).unwrap();
        assert_eq!(
            out,
            [
                0x0d, 0x64, 0x0d, 0xf5, 0x8d, 0x78, 0x76, 0x6c, 0x08, 0xc0, 0x37, 0xa3, 0x4a, 0x8b,
                0x53, 0xc9, 0xd0, 0x1e, 0xf0, 0x45, 0x2d, 0x75, 0xb6, 0x5e, 0xb5, 0x25, 0x20, 0xe9,
                0x6b, 0x01, 0xe6, 0x59,
            ]
        );
    }
}
