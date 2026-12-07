fn main() {
    use std::{env, fs, path::PathBuf};
    println!("cargo:rerun-if-changed=../VERSION");
    println!("cargo:rerun-if-env-changed=KEYARC_WINDOWS_UPDATE_PUBKEY");
    println!("cargo:rerun-if-env-changed=KEYARC_RUST_NOTICES");
    let version = include_str!("../VERSION");
    let mut values = version.split_whitespace();
    println!(
        "cargo:rustc-env=KEYARC_VERSION={}",
        values.next().expect("VERSION release")
    );
    println!(
        "cargo:rustc-env=KEYARC_BUILD={}",
        values.next().expect("VERSION build")
    );
    let public = env::var("KEYARC_WINDOWS_UPDATE_PUBKEY").unwrap_or_default();
    assert!(
        public.is_empty() || public.len() == 64 && public.bytes().all(|b| b.is_ascii_hexdigit()),
        "KEYARC_WINDOWS_UPDATE_PUBKEY must be raw Ed25519 hex"
    );
    println!("cargo:rustc-env=KEYARC_UPDATE_KEY={public}");
    let notices = env::var_os("KEYARC_RUST_NOTICES").map_or_else(Vec::new, |path| {
        println!("cargo:rerun-if-changed={}", PathBuf::from(&path).display());
        fs::read(path).expect("Read checked Rust notices")
    });
    fs::write(
        PathBuf::from(env::var_os("OUT_DIR").expect("Cargo output")).join("rust-notices.txt"),
        notices,
    )
    .expect("Embed Rust notices");
    println!("cargo:rerun-if-changed=KeyArc.manifest");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let manifest = std::path::PathBuf::from(
        std::env::var_os("CARGO_MANIFEST_DIR").expect("Cargo sets CARGO_MANIFEST_DIR"),
    )
    .join("KeyArc.manifest");
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
        println!("cargo:rustc-link-arg-bin=KeyArc=/MANIFEST:EMBED");
        println!("cargo:rustc-link-arg-bin=KeyArc=/MANIFESTUAC:NO");
        println!(
            "cargo:rustc-link-arg-bin=KeyArc=/MANIFESTINPUT:{}",
            manifest.display()
        );
    }
}
