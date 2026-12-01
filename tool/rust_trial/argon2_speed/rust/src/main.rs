//! Argon2id at fhirant's parameters (m=19456 KiB, t=2, p=1, 32-byte output),
//! the RustCrypto `argon2` crate. Prints one line per hash, flushed: run,
//! milliseconds, hex digest.
use std::io::Write;
use std::time::Instant;

use argon2::{Algorithm, Argon2, Params, Version};

fn main() {
    let runs: usize = std::env::args().nth(1).map_or(10, |s| s.parse().unwrap());
    let params = Params::new(19456, 2, 1, Some(32)).unwrap();
    let a = Argon2::new(Algorithm::Argon2id, Version::V0x13, params);
    let mut out = std::io::stdout();
    for i in 0..runs {
        let mut dk = [0u8; 32];
        let t = Instant::now();
        a.hash_password_into(b"correct horse battery staple", b"fhirant-speed-salt", &mut dk)
            .unwrap();
        let ms = t.elapsed().as_secs_f64() * 1000.0;
        let hex: String = dk.iter().map(|b| format!("{b:02x}")).collect();
        writeln!(out, "rust\t{i}\t{ms:.1}\t{hex}").unwrap();
        out.flush().unwrap();
    }
}
