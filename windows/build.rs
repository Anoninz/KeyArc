fn main() {
    use std::{env, fs, path::PathBuf};
    println!("cargo:rerun-if-changed=../VERSION");
    println!("cargo:rerun-if-env-changed=KEYARC_WINDOWS_UPDATE_PUBKEY");
    println!("cargo:rerun-if-env-changed=KEYARC_RUST_NOTICES");
    println!("cargo:rerun-if-env-changed=KEYARC_DEVICE_SHARING");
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
    // Refresh even on branch changes and dirty builds with the same VERSION.
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    println!(
        "cargo:rerun-if-changed={}",
        out.join("always-rebuild").display()
    );
    let python = if cfg!(windows) { "python" } else { "python3" };
    let info = std::process::Command::new(python)
        .arg("../scripts/build_info.py")
        .output()
        .expect("Python 3 is required to generate KeyArc build information");
    assert!(
        info.status.success(),
        "{}",
        String::from_utf8_lossy(&info.stderr)
    );
    fs::write(out.join("build-info.json"), &info.stdout).expect("Embed build information");
    println!("cargo:rerun-if-changed=KeyArc.ico");
    let mut res = Vec::new();
    // Win32 .res records with ordinal type/name, neutral language and DWORD alignment.
    fn record(res: &mut Vec<u8>, kind: u16, id: u16, data: &[u8]) {
        res.extend((data.len() as u32).to_le_bytes());
        for word in [
            32,
            0,
            u16::MAX,
            kind,
            u16::MAX,
            id,
            0,
            0,
            if kind == 0 { 0 } else { 0x1030 },
            0,
            0,
            0,
            0,
            0,
        ] {
            res.extend(word.to_le_bytes());
        }
        res.extend(data);
        res.resize(res.len().next_multiple_of(4), 0);
    }
    record(&mut res, 0, 0, &[]);
    let ico = include_bytes!("KeyArc.ico");
    let mut group = ico[..6].to_vec();
    for id in 1..=u16::from_le_bytes([ico[4], ico[5]]) {
        let entry = &ico[6 + 16 * (id as usize - 1)..];
        let length = u32::from_le_bytes(entry[8..12].try_into().unwrap()) as usize;
        let start = u32::from_le_bytes(entry[12..16].try_into().unwrap()) as usize;
        record(&mut res, 3, id, &ico[start..start + length]);
        group.extend(&entry[..12]);
        group.extend(id.to_le_bytes());
    }
    record(&mut res, 14, 1, &group);
    // RT_RCDATA lets the packager read the same identity as the settings UI.
    record(&mut res, 10, 1, &info.stdout);
    record(&mut res, 24, 1, include_bytes!("KeyArc.manifest"));
    let path = PathBuf::from(env::var_os("OUT_DIR").unwrap()).join("KeyArc.res");
    fs::write(&path, res).unwrap();
    if env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
        println!("cargo:rustc-link-arg-bin=KeyArc=/MANIFEST:NO");
    }
    println!("cargo:rustc-link-arg-bin=KeyArc={}", path.display());
}
