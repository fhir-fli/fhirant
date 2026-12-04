//! AES-256-GCM (NIST SP 800-38D) with a 96-bit nonce and a 128-bit tag,
//! by ring.

use std::ffi::c_char;

use ring::aead::{AES_256_GCM, Aad, LessSafeKey, NONCE_LEN, Nonce, UnboundKey};

use crate::{bytes, error_string};

/// The key length, in bytes.
const KEY_LEN: usize = 32;

/// The tag length, in bytes.
pub const TAG_LEN: usize = 16;

/// Encrypts `plaintext` under `key` and `nonce`, authenticating `aad` too,
/// into `out`: the ciphertext, then the 16-byte tag (`plaintext_len + 16`
/// bytes).
///
/// Returns null on success, or the reason as a string the caller frees
/// with `fhirant_string_free`.
///
/// # Safety
/// `key` must be valid for `key_len` bytes, `nonce` for `nonce_len`, `aad`
/// and `plaintext` for theirs (null allowed with length 0), and `out`
/// writable for `plaintext_len + 16` bytes and not overlap the inputs.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn fhirant_aes256gcm_seal(
    key: *const u8,
    key_len: usize,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    plaintext: *const u8,
    plaintext_len: usize,
    out: *mut u8,
) -> *mut c_char {
    // SAFETY: the caller promises each pointer is valid for its length.
    let inputs = unsafe {
        four(
            key,
            key_len,
            nonce,
            nonce_len,
            aad,
            aad_len,
            plaintext,
            plaintext_len,
        )
    };
    let (key, nonce, aad, plaintext) = match inputs {
        Ok(i) => i,
        Err(e) => return error_string(e),
    };
    let (key, nonce) = match key_and_nonce(key, nonce) {
        Ok(k) => k,
        Err(e) => return error_string(e),
    };
    if out.is_null() {
        return error_string("out is null");
    }
    // SAFETY: the caller promises `out` is writable for plaintext_len + 16.
    let out = unsafe { std::slice::from_raw_parts_mut(out, plaintext_len + TAG_LEN) };
    let (body, tag_out) = out.split_at_mut(plaintext_len);
    body.copy_from_slice(plaintext);
    match key.seal_in_place_separate_tag(nonce, Aad::from(aad), body) {
        Ok(tag) => {
            tag_out.copy_from_slice(tag.as_ref());
            std::ptr::null_mut()
        }
        Err(_) => {
            out.fill(0);
            error_string("AES-256-GCM seal failed")
        }
    }
}

/// Decrypts `ciphertext` (the encrypted bytes, then the 16-byte tag) under
/// `key` and `nonce`, checking the tag over it and `aad`, into `out`
/// (`ciphertext_len - 16` bytes).
///
/// Returns 0 when the tag holds and `out` has the plaintext; 1 when the tag
/// fails (wrong key, changed bytes, other `aad`), and `out` is untouched;
/// 2 when the inputs are malformed (key not 32 bytes, nonce not 12,
/// ciphertext shorter than a tag, a null `out`).
///
/// # Safety
/// As [`fhirant_aes256gcm_seal`], with `out` writable for
/// `ciphertext_len - 16` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn fhirant_aes256gcm_open(
    key: *const u8,
    key_len: usize,
    nonce: *const u8,
    nonce_len: usize,
    aad: *const u8,
    aad_len: usize,
    ciphertext: *const u8,
    ciphertext_len: usize,
    out: *mut u8,
) -> i32 {
    // SAFETY: the caller promises each pointer is valid for its length.
    let inputs = unsafe {
        four(
            key,
            key_len,
            nonce,
            nonce_len,
            aad,
            aad_len,
            ciphertext,
            ciphertext_len,
        )
    };
    let Ok((key, nonce, aad, ciphertext)) = inputs else {
        return 2;
    };
    let Ok((key, nonce)) = key_and_nonce(key, nonce) else {
        return 2;
    };
    if ciphertext.len() < TAG_LEN || out.is_null() {
        return 2;
    }
    // Opened in a copy, so `out` holds nothing unless the tag holds.
    let mut work = ciphertext.to_vec();
    let result = match key.open_in_place(nonce, Aad::from(aad), &mut work) {
        Ok(plain) => {
            // SAFETY: the caller promises `out` is writable for
            // ciphertext_len - 16 bytes, which is plain.len().
            let out = unsafe { std::slice::from_raw_parts_mut(out, plain.len()) };
            out.copy_from_slice(plain);
            0
        }
        Err(_) => 1,
    };
    work.fill(0);
    result
}

type Four<'a> = (&'a [u8], &'a [u8], &'a [u8], &'a [u8]);

/// The four inputs of a seal or an open, as slices.
///
/// # Safety
/// As [`bytes`], for each pointer and its length.
#[allow(clippy::too_many_arguments)]
unsafe fn four<'a>(
    a: *const u8,
    a_len: usize,
    b: *const u8,
    b_len: usize,
    c: *const u8,
    c_len: usize,
    d: *const u8,
    d_len: usize,
) -> Result<Four<'a>, &'static str> {
    // SAFETY: passed on from the caller.
    unsafe {
        Ok((
            bytes(a, a_len)?,
            bytes(b, b_len)?,
            bytes(c, c_len)?,
            bytes(d, d_len)?,
        ))
    }
}

fn key_and_nonce(key: &[u8], nonce: &[u8]) -> Result<(LessSafeKey, Nonce), &'static str> {
    if key.len() != KEY_LEN {
        return Err("the key is not 32 bytes");
    }
    let nonce: [u8; NONCE_LEN] = nonce.try_into().map_err(|_| "the nonce is not 12 bytes")?;
    let key = UnboundKey::new(&AES_256_GCM, key).map_err(|_| "the key is not 32 bytes")?;
    Ok((LessSafeKey::new(key), Nonce::assume_unique_for_key(nonce)))
}
