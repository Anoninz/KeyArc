use ring::{digest, signature};
use serde::{Deserialize, Serialize};
use std::{
    io::{self, Cursor, Read},
    path::Path,
};

pub const MAX_EXE: usize = 20_000_000;
pub const MAX_ZIP: usize = MAX_EXE + 4096;
pub const MAX_MANIFEST: usize = 4096;
pub const ENTRY: &str = "KeyArc.exe";

#[derive(Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Manifest {
    pub version: String,
    pub architecture: String,
    pub archive: String,
    pub zip_bytes: usize,
    pub zip_sha256: String,
    pub exe_bytes: usize,
    pub exe_sha256: String,
}

pub fn version(value: &str) -> Option<[u32; 3]> {
    let mut parts = value.split('.');
    let mut parsed = [0; 3];
    for number in &mut parsed {
        let part = parts.next()?;
        if part.is_empty()
            || !part.bytes().all(|ch| ch.is_ascii_digit())
            || (part.len() > 1 && part.starts_with('0'))
        {
            return None;
        }
        *number = part.parse().ok()?;
    }
    parts.next().is_none().then_some(parsed)
}

pub fn archive_name(version: &str) -> String {
    format!("KeyArc-{version}-windows-x64.zip")
}

pub fn sha(bytes: &[u8]) -> String {
    digest::digest(&digest::SHA256, bytes)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

pub fn file_sha(path: &Path) -> io::Result<String> {
    let mut file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    if len >= MAX_EXE as u64 {
        return Err(invalid("Executable exceeds size budget"));
    }
    let mut data = Vec::with_capacity(len as usize);
    file.by_ref().take(MAX_EXE as u64).read_to_end(&mut data)?;
    if data.len() != len as usize {
        return Err(invalid("Executable changed while reading"));
    }
    Ok(sha(&data))
}

pub fn release_key(hex: &str) -> Option<[u8; 32]> {
    if hex.len() != 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    let mut key = [0; 32];
    for (index, pair) in key.iter_mut().enumerate() {
        *pair = u8::from_str_radix(&hex[index * 2..index * 2 + 2], 16).ok()?;
    }
    Some(key)
}

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

pub fn verified_manifest(
    bytes: &[u8],
    detached: &[u8],
    public_key: &[u8],
    current: &str,
) -> io::Result<Manifest> {
    if bytes.len() > MAX_MANIFEST || detached.len() != 64 || public_key.len() != 32 {
        return Err(invalid("Invalid signed manifest size"));
    }
    signature::UnparsedPublicKey::new(&signature::ED25519, public_key)
        .verify(bytes, detached)
        .map_err(|_| invalid("Update signature is invalid"))?;
    let manifest: Manifest = serde_json::from_slice(bytes)?;
    let Some(new) = version(&manifest.version) else {
        return Err(invalid("Invalid update version"));
    };
    let Some(old) = version(current) else {
        return Err(invalid("Invalid installed version"));
    };
    if new <= old
        || manifest.architecture != "x86_64-pc-windows-msvc"
        || manifest.archive != archive_name(&manifest.version)
        || !(1..MAX_EXE).contains(&manifest.exe_bytes)
        || !(1..=MAX_ZIP).contains(&manifest.zip_bytes)
        || release_key(&manifest.zip_sha256).is_none()
        || release_key(&manifest.exe_sha256).is_none()
    {
        return Err(invalid("Invalid Windows update manifest"));
    }
    Ok(manifest)
}

pub fn verified_executable(manifest: &Manifest, bytes: &[u8]) -> io::Result<Vec<u8>> {
    if bytes.len() != manifest.zip_bytes
        || bytes.len() > MAX_ZIP
        || sha(bytes) != manifest.zip_sha256
    {
        return Err(invalid("Archive length or digest mismatch"));
    }
    let mut archive = zip::ZipArchive::new(Cursor::new(bytes)).map_err(io::Error::other)?;
    if archive.len() != 1 || archive.offset() != 0 {
        return Err(invalid("Unexpected archive entries"));
    }
    let entry = archive.by_index(0).map_err(io::Error::other)?;
    if entry.name_raw() != ENTRY.as_bytes()
        || !entry.is_file()
        || entry.encrypted()
        || entry.compression() != zip::CompressionMethod::Stored
        || entry
            .unix_mode()
            .is_some_and(|mode| mode & 0o170000 != 0 && mode & 0o170000 != 0o100000)
        || entry.size() != manifest.exe_bytes as u64
    {
        return Err(invalid("Unsafe or unexpected executable entry"));
    }
    let mut exe = Vec::with_capacity(manifest.exe_bytes);
    entry
        .take(manifest.exe_bytes as u64 + 1)
        .read_to_end(&mut exe)?;
    if exe.len() != manifest.exe_bytes || sha(&exe) != manifest.exe_sha256 {
        return Err(invalid("Executable length or digest mismatch"));
    }
    Ok(exe)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Recovery {
    Keep,
    Restore,
    AlreadyOld,
    Unrecognized,
}

/// Make the recovery decision from the bytes on disk, never just the journal stage.
pub fn recovery(
    installed: Option<&str>,
    backup: Option<&str>,
    old: &str,
    new: &str,
    healthy: bool,
) -> Recovery {
    match (installed, backup) {
        (Some(actual), _) if actual == old => Recovery::AlreadyOld,
        (Some(actual), _) if actual == new && healthy => Recovery::Keep,
        (Some(actual), Some(saved)) if actual == new && saved == old => Recovery::Restore,
        (None, Some(saved)) if saved == old => Recovery::Restore,
        _ => Recovery::Unrecognized,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::{
        rand::SystemRandom,
        signature::{Ed25519KeyPair, KeyPair},
    };
    use std::io::Write;

    fn archive(names: &[&str]) -> Vec<u8> {
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        for entry in names {
            writer
                .start_file(
                    *entry,
                    zip::write::SimpleFileOptions::default()
                        .compression_method(zip::CompressionMethod::Stored),
                )
                .unwrap();
            writer.write_all(b"test binary").unwrap();
        }
        writer.finish().unwrap().into_inner()
    }

    fn manifest(zip: &[u8]) -> Manifest {
        Manifest {
            version: "1.2.3".into(),
            architecture: "x86_64-pc-windows-msvc".into(),
            archive: archive_name("1.2.3"),
            zip_bytes: zip.len(),
            zip_sha256: sha(zip),
            exe_bytes: 11,
            exe_sha256: sha(b"test binary"),
        }
    }

    #[test]
    fn accepts_only_signed_newer_expected_manifest_and_matching_payload() {
        let signer = Ed25519KeyPair::from_pkcs8(
            Ed25519KeyPair::generate_pkcs8(&SystemRandom::new())
                .unwrap()
                .as_ref(),
        )
        .unwrap();
        let zip = archive(&[ENTRY]);
        let manifest = manifest(&zip);
        let data = serde_json::to_vec(&manifest).unwrap();
        let signature = signer.sign(&data);
        let verify = |bytes: &[u8], current| {
            verified_manifest(
                bytes,
                signature.as_ref(),
                signer.public_key().as_ref(),
                current,
            )
        };
        assert!(verify(&data, "0.9.0").is_ok());
        assert!(verify(&data, "1.2.3").is_err());
        assert!(verify(&data, "1.2.4").is_err());
        let mut altered = data.clone();
        altered[3] ^= 1;
        assert!(verify(&altered, "0.9.0").is_err());
        assert_eq!(
            verified_executable(&manifest, &zip).unwrap(),
            b"test binary"
        );
        assert!(verified_executable(&manifest, &zip[..zip.len() - 1]).is_err());
        assert!(version("01.2.3").is_none());
        assert!(version("1.2.3-rc1").is_none());
    }

    #[test]
    fn rejects_traversal_unexpected_and_multiple_entries_even_if_signed() {
        for names in [
            &["../KeyArc.exe"][..],
            &["C:/KeyArc.exe"][..],
            &["sub/KeyArc.exe"][..],
            &["KeyArc.exe:payload"][..],
            &[ENTRY, "private.dll"][..],
        ] {
            let bytes = archive(names);
            assert!(verified_executable(&manifest(&bytes), &bytes).is_err());
        }
    }

    #[test]
    fn rollback_requires_recognizable_target_and_verified_backup() {
        assert_eq!(
            recovery(Some("new"), Some("old"), "old", "new", false),
            Recovery::Restore
        );
        assert_eq!(
            recovery(None, Some("old"), "old", "new", false),
            Recovery::Restore
        );
        assert_eq!(
            recovery(Some("new"), Some("old"), "old", "new", true),
            Recovery::Keep
        );
        assert_eq!(
            recovery(Some("old"), None, "old", "new", false),
            Recovery::AlreadyOld
        );
        assert_eq!(
            recovery(Some("other"), Some("old"), "old", "new", false),
            Recovery::Unrecognized
        );
        assert_eq!(
            recovery(Some("new"), Some("other"), "old", "new", false),
            Recovery::Unrecognized
        );
    }
}
