fn main() {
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
