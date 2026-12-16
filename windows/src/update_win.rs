use crate::{
    platform::{Handle, wide},
    tray,
};
use keyarc_windows::update::{self, ENTRY, MAX_MANIFEST, MAX_ZIP, Manifest, Recovery};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    ffi::{OsStr, c_void},
    fs::{self, File, OpenOptions},
    io::{self, Write},
    os::windows::{
        ffi::{OsStrExt, OsStringExt},
        fs::MetadataExt,
    },
    path::{Path, PathBuf},
    process::{Child, Command},
    ptr,
    sync::{
        OnceLock,
        mpsc::{self, Receiver, TryRecvError},
    },
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::*, Networking::WinHttp::*, Storage::FileSystem::*, System::Threading::*,
    UI::WindowsAndMessaging::*,
};

const RELEASES: &str = "https://api.github.com/repos/Anoninz/KeyArc/releases/latest";
const ASSETS: &str = "https://github.com/Anoninz/KeyArc/releases/download";
const VERSION: &str = env!("KEYARC_VERSION");
const RELEASE_KEY: &str = env!("KEYARC_UPDATE_KEY");
const MANIFEST: &str = "manifest.json";
const SIGNATURE: &str = "manifest.sig";
const UPDATER: &str = "KeyArc-updater.exe";

#[derive(Default)]
pub struct Updates {
    fetching: Option<Receiver<io::Result<CheckResult>>>,
    available: Option<String>,
    package: Option<Downloaded>,
    message: &'static str,
}

struct Downloaded {
    directory: tempfile::TempDir,
    manifest: Manifest,
}

enum CheckResult {
    Current,
    Available(String),
    Downloaded(Downloaded),
}

impl Updates {
    pub fn check(&mut self, base: &Path, preview: bool) {
        if self.fetching.is_some() {
            return;
        }
        let key = update::release_key(RELEASE_KEY);
        if !preview && key.is_none() {
            self.message = "此版本未配置更新公钥";
            return;
        }
        self.available = None;
        self.package = None;
        let (sender, receiver) = mpsc::sync_channel(1);
        let base = base.to_owned();
        match thread::Builder::new()
            .name("KeyArc update check".into())
            .spawn(move || {
                let _ = sender.send(check_release(&base, if preview { None } else { key }));
            }) {
            Ok(_) => {
                self.fetching = Some(receiver);
                self.message = if preview {
                    "正在检查正式版…"
                } else {
                    "正在检查和下载更新…"
                };
            }
            Err(_) => self.message = "暂时无法完成更新检查。请稍后再试。",
        }
    }

    pub fn tick(&mut self) {
        let Some(receiver) = &self.fetching else {
            return;
        };
        match receiver.try_recv() {
            Ok(Ok(result)) => {
                self.fetching = None;
                self.message = match result {
                    CheckResult::Current => "当前已是最新版本。",
                    CheckResult::Available(version) => {
                        self.available = Some(version);
                        "有新正式版 {0}，可前往发布页下载。"
                    }
                    CheckResult::Downloaded(package) => {
                        self.package = Some(package);
                        "已下载并验证更新"
                    }
                };
            }
            Ok(Err(_)) | Err(TryRecvError::Disconnected) => {
                self.fetching = None;
                self.message = "无法下载或验证更新。";
            }
            Err(TryRecvError::Empty) => {}
        }
    }

    pub fn status(&self) -> Value {
        json!({"status": self.message, "ready": self.package.is_some(), "checking": self.fetching.is_some(),
            "version": self.package.as_ref().map(|package| &package.manifest.version),
            "available": self.available})
    }

    pub fn install(&mut self, window: HWND) -> io::Result<()> {
        let Some(package) = self.package.as_ref() else {
            return Err(io::Error::other("No verified update"));
        };
        let target = std::env::current_exe()?;
        let canonical = safe_install_path(&target);
        if canonical.as_ref().is_err()
            || target
                .metadata()
                .is_ok_and(|info| info.permissions().readonly())
            || canonical
                .as_ref()
                .ok()
                .and_then(|path| path.parent())
                .is_none_or(|parent| tempfile::tempdir_in(parent).is_err())
        {
            let package = self.package.take().expect("verified download");
            let folder = package.directory.keep();
            tray::open(window, folder.as_os_str());
            self.message = "请在已验证的下载目录手动替换";
            return Ok(());
        }
        let folder = package.directory.path();
        let updater = folder.join(UPDATER);
        if !updater.exists() {
            copy_exclusive(&target, &updater)?;
        }
        spawn_updater(&updater, folder)?;
        let package = self.package.take().expect("verified update");
        let _ = package.directory.keep();
        unsafe {
            PostQuitMessage(0);
        }
        Ok(())
    }
}

#[derive(Deserialize)]
struct GitHubRelease {
    tag_name: String,
    draft: bool,
    prerelease: bool,
    assets: Vec<GitHubAsset>,
}
#[derive(Deserialize)]
struct GitHubAsset {
    name: String,
}

fn check_release(base: &Path, key: Option<[u8; 32]>) -> io::Result<CheckResult> {
    let latest = read_https(RELEASES, 256 * 1024)?;
    let latest: GitHubRelease = serde_json::from_slice(&latest)?;
    let version = latest
        .tag_name
        .strip_prefix('v')
        .ok_or_else(|| io::Error::other("Invalid release tag"))?;
    let release =
        update::version(version).ok_or_else(|| io::Error::other("Invalid release version"))?;
    if latest.draft || latest.prerelease || release <= update::version(VERSION).unwrap_or_default()
    {
        return Ok(CheckResult::Current);
    }
    let Some(key) = key else {
        return Ok(CheckResult::Available(version.to_owned()));
    };
    let zip = update::archive_name(version);
    let manifest_name = format!("{zip}.json");
    let signature_name = format!("{zip}.sig");
    for name in [&zip, &manifest_name, &signature_name] {
        if latest
            .assets
            .iter()
            .filter(|asset| &asset.name == name)
            .count()
            != 1
        {
            return Err(io::Error::other("Missing or ambiguous release assets"));
        }
    }
    let base_url = format!("{ASSETS}/v{version}");
    let manifest_bytes = read_https(&format!("{base_url}/{manifest_name}"), MAX_MANIFEST)?;
    let detached = read_https(&format!("{base_url}/{signature_name}"), 64)?;
    let manifest = update::verified_manifest(&manifest_bytes, &detached, &key, VERSION)?;
    if manifest.version != version {
        return Err(io::Error::other("Manifest does not match release tag"));
    }
    let archive = read_https(&format!("{base_url}/{zip}"), MAX_ZIP)?;
    let exe = update::verified_executable(&manifest, &archive)?;
    let updates = update_root(base)?;
    let directory = tempfile::Builder::new()
        .prefix("verified-")
        .tempdir_in(updates)?;
    durable(&directory.path().join(MANIFEST), &manifest_bytes)?;
    durable(&directory.path().join(SIGNATURE), &detached)?;
    durable(&directory.path().join(ENTRY), &exe)?;
    Ok(CheckResult::Downloaded(Downloaded {
        directory,
        manifest,
    }))
}

struct Http(*mut c_void);
impl Http {
    fn new(value: *mut c_void) -> io::Result<Self> {
        if value.is_null() {
            Err(io::Error::last_os_error())
        } else {
            Ok(Self(value))
        }
    }
}
impl Drop for Http {
    fn drop(&mut self) {
        unsafe {
            WinHttpCloseHandle(self.0);
        }
    }
}

fn read_https(url: &str, max: usize) -> io::Result<Vec<u8>> {
    let session = Http::new(unsafe {
        WinHttpOpen(
            windows_sys::w!("KeyArc/1.0"),
            WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
            ptr::null(),
            ptr::null(),
            0,
        )
    })?;
    if unsafe { WinHttpSetTimeouts(session.0, 5000, 5000, 8000, 8000) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let started = Instant::now();
    let mut url = url.to_owned();
    for _ in 0..5 {
        let (host, path) = url
            .strip_prefix("https://")
            .and_then(|rest| rest.split_once('/'))
            .filter(|(host, path)| {
                matches!(
                    *host,
                    "api.github.com"
                        | "github.com"
                        | "release-assets.githubusercontent.com"
                        | "objects.githubusercontent.com"
                ) && !path.contains('#')
                    && !path.contains('\\')
                    && !path.chars().any(char::is_control)
            })
            .ok_or_else(|| io::Error::other("Untrusted update asset URL"))?;
        let host = wide(host);
        let path = wide(&format!("/{path}"));
        let connection = Http::new(unsafe { WinHttpConnect(session.0, host.as_ptr(), 443, 0) })?;
        let request = Http::new(unsafe {
            WinHttpOpenRequest(
                connection.0,
                windows_sys::w!("GET"),
                path.as_ptr(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                WINHTTP_FLAG_SECURE,
            )
        })?;
        let disable = WINHTTP_DISABLE_REDIRECTS;
        if unsafe {
            WinHttpSetOption(
                request.0,
                WINHTTP_OPTION_DISABLE_FEATURE,
                (&disable as *const u32).cast(),
                4,
            ) == 0
                || WinHttpSendRequest(request.0, ptr::null(), 0, ptr::null(), 0, 0, 0) == 0
                || WinHttpReceiveResponse(request.0, ptr::null_mut()) == 0
        } {
            return Err(io::Error::last_os_error());
        }
        let mut status = 0u32;
        let mut size = 4;
        if unsafe {
            WinHttpQueryHeaders(
                request.0,
                WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                ptr::null(),
                (&mut status as *mut u32).cast(),
                &mut size,
                ptr::null_mut(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        if matches!(status, 301 | 302 | 303 | 307 | 308) {
            let mut location = [0u16; 8192];
            let mut size = size_of_val(&location) as u32;
            if unsafe {
                WinHttpQueryHeaders(
                    request.0,
                    WINHTTP_QUERY_LOCATION,
                    ptr::null(),
                    location.as_mut_ptr().cast(),
                    &mut size,
                    ptr::null_mut(),
                )
            } == 0
            {
                return Err(io::Error::last_os_error());
            }
            let end = location
                .iter()
                .position(|ch| *ch == 0)
                .unwrap_or(location.len());
            url = String::from_utf16(&location[..end]).map_err(io::Error::other)?;
            continue;
        }
        if status != 200 {
            return Err(io::Error::other("Release download HTTP error"));
        }
        let mut data = Vec::new();
        let mut chunk = [0u8; 8192];
        loop {
            if started.elapsed() >= Duration::from_secs(60) {
                return Err(io::Error::other("Release download timed out"));
            }
            let mut count = 0;
            if unsafe {
                WinHttpReadData(
                    request.0,
                    chunk.as_mut_ptr().cast(),
                    chunk.len() as u32,
                    &mut count,
                )
            } == 0
            {
                return Err(io::Error::last_os_error());
            }
            if count == 0 {
                return Ok(data);
            }
            if data.len() + count as usize > max {
                return Err(io::Error::other("Release download exceeds size limit"));
            }
            data.extend_from_slice(&chunk[..count as usize]);
        }
    }
    Err(io::Error::other("Too many release redirects"))
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Journal {
    target: PathBuf,
    transaction: PathBuf,
    old_sha: String,
    old_version: String,
}

fn base_directory() -> io::Result<PathBuf> {
    Ok(PathBuf::from(
        std::env::var_os("LOCALAPPDATA")
            .ok_or_else(|| io::Error::other("LOCALAPPDATA unavailable"))?,
    )
    .join("KeyArc")
    .join("KVM"))
}

fn update_root(base: &Path) -> io::Result<PathBuf> {
    let root = base.join("updates");
    fs::create_dir_all(&root)?;
    checked_path(&root)
}

fn checked_path(path: &Path) -> io::Result<PathBuf> {
    let safe = |path: &Path| !path.as_os_str().is_empty();
    for candidate in path.ancestors().filter(|p| safe(p)) {
        if fs::symlink_metadata(candidate)?.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return Err(io::Error::other(
                "Reparse points are not supported for updates",
            ));
        }
    }
    path.canonicalize()
}

fn safe_install_path(path: &Path) -> io::Result<PathBuf> {
    let path = checked_path(path)?;
    let drive_letter = match path.components().next() {
        Some(std::path::Component::Prefix(prefix)) => match prefix.kind() {
            std::path::Prefix::Disk(letter) | std::path::Prefix::VerbatimDisk(letter) => letter,
            _ => return Err(io::Error::other("Updates require a local drive")),
        },
        _ => return Err(io::Error::other("Missing drive")),
    };
    let root = wide(&format!("{}:\\", char::from(drive_letter)));
    let drive = unsafe { GetDriveTypeW(root.as_ptr()) };
    if !matches!(drive, 2 | 3) {
        return Err(io::Error::other(
            "Updates require a fixed or removable local drive",
        ));
    }
    Ok(path)
}

fn validated_bundle(directory: &Path, old_version: &str) -> io::Result<Manifest> {
    let key = update::release_key(RELEASE_KEY)
        .ok_or_else(|| io::Error::other("No trusted update key"))?;
    let root = update_root(&base_directory()?)?;
    let directory = checked_path(directory)?;
    if directory.parent() != Some(root.as_path())
        || !directory
            .file_name()
            .and_then(OsStr::to_str)
            .is_some_and(|name| name.starts_with("verified-"))
    {
        return Err(io::Error::other("Unexpected update directory"));
    }
    let read = |name, limit| {
        use std::io::Read;
        let file = File::open(checked_path(&directory.join(name))?)?;
        let mut data = Vec::new();
        file.take(limit + 1).read_to_end(&mut data)?;
        Ok::<_, io::Error>(data)
    };
    let manifest = update::verified_manifest(
        &read(MANIFEST, MAX_MANIFEST as u64)?,
        &read(SIGNATURE, 64)?,
        &key,
        old_version,
    )?;
    if update::file_sha(&checked_path(&directory.join(ENTRY))?)? != manifest.exe_sha256 {
        return Err(io::Error::other("Staged executable changed"));
    }
    Ok(manifest)
}

fn durable(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new().write(true).create_new(true).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}

fn copy_exclusive(from: &Path, to: &Path) -> io::Result<()> {
    let mut input = File::open(from)?;
    let mut output = OpenOptions::new().write(true).create_new(true).open(to)?;
    io::copy(&mut input, &mut output)?;
    output.sync_all()
}

fn os_wide(value: &OsStr) -> Vec<u16> {
    value.encode_wide().chain([0]).collect()
}

fn spawn_updater(exe: &Path, folder: &Path) -> io::Result<()> {
    spawn_updater_mode(exe, folder, "--update-apply")
}

fn spawn_updater_mode(exe: &Path, folder: &Path, mode: &str) -> io::Result<()> {
    unsafe {
        let process = GetCurrentProcess();
        let mut duplicate = ptr::null_mut();
        // A real inheritable process handle remains valid even after the old PID exits.
        if DuplicateHandle(
            process,
            process,
            process,
            &mut duplicate,
            PROCESS_QUERY_LIMITED_INFORMATION | 0x0010_0000,
            1,
            0,
        ) == 0
        {
            return Err(io::Error::last_os_error());
        }
        let duplicate = Handle(duplicate);
        let mut bytes = 0;
        InitializeProcThreadAttributeList(ptr::null_mut(), 1, 0, &mut bytes);
        let mut buffer = vec![0usize; bytes.div_ceil(size_of::<usize>())];
        let attributes = buffer.as_mut_ptr().cast();
        if InitializeProcThreadAttributeList(attributes, 1, 0, &mut bytes) == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut handles = [duplicate.0];
        if UpdateProcThreadAttribute(
            attributes,
            0,
            PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
            handles.as_mut_ptr().cast(),
            size_of_val(&handles),
            ptr::null_mut(),
            ptr::null_mut(),
        ) == 0
        {
            DeleteProcThreadAttributeList(attributes);
            return Err(io::Error::last_os_error());
        }
        let mut startup = STARTUPINFOEXW {
            lpAttributeList: attributes,
            ..Default::default()
        };
        startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
        let mut line = std::ffi::OsString::from("\"");
        line.push(exe);
        line.push(format!("\" {mode} \""));
        line.push(folder);
        line.push(format!("\" {}", duplicate.0 as usize));
        let mut line = os_wide(&line);
        let mut child = PROCESS_INFORMATION::default();
        let ok = CreateProcessW(
            os_wide(exe.as_os_str()).as_ptr(),
            line.as_mut_ptr(),
            ptr::null(),
            ptr::null(),
            1,
            EXTENDED_STARTUPINFO_PRESENT,
            ptr::null::<c_void>(),
            ptr::null(),
            &startup.StartupInfo,
            &mut child,
        );
        DeleteProcThreadAttributeList(attributes);
        if ok == 0 {
            return Err(io::Error::last_os_error());
        }
        CloseHandle(child.hProcess);
        CloseHandle(child.hThread);
        Ok(())
    }
}

fn image(process: HANDLE) -> io::Result<PathBuf> {
    let mut path = vec![0u16; 32_768];
    let mut len = path.len() as u32;
    if unsafe { QueryFullProcessImageNameW(process, 0, path.as_mut_ptr(), &mut len) } == 0 {
        return Err(io::Error::last_os_error());
    }
    path.truncate(len as usize);
    Ok(PathBuf::from(std::ffi::OsString::from_wide(&path)))
}

fn lock() -> io::Result<Handle> {
    let name = wide(&format!(
        r"Local\KeyArc.Update.{}",
        crate::pipe::Principal::current()?.logon
    ));
    let mutex = unsafe { CreateMutexW(ptr::null(), 0, name.as_ptr()) };
    if mutex.is_null() {
        return Err(io::Error::last_os_error());
    }
    Ok(Handle(mutex))
}

fn replace(target: &Path, staged: &Path, backup: Option<&Path>) -> io::Result<()> {
    let old = os_wide(target.as_os_str());
    let new = os_wide(staged.as_os_str());
    let backup = backup.map(|path| os_wide(path.as_os_str()));
    if unsafe {
        ReplaceFileW(
            old.as_ptr(),
            new.as_ptr(),
            backup.as_ref().map_or(ptr::null(), |value| value.as_ptr()),
            0,
            ptr::null_mut(),
            ptr::null_mut(),
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub fn apply(directory: &Path, parent: usize) -> io::Result<()> {
    let parent = Handle(parent as HANDLE);
    let target = safe_install_path(&image(parent.0)?)?;
    let folder = checked_path(directory)?;
    let manifest = validated_bundle(&folder, VERSION)?;
    let transaction = tempfile::Builder::new()
        .prefix(".keyarc-update-")
        .tempdir_in(
            target
                .parent()
                .ok_or_else(|| io::Error::other("Missing installation directory"))?,
        )?;
    let staged = transaction.path().join("staged.exe");
    let backup = transaction.path().join("previous.exe");
    let old = update::file_sha(&target)?;
    if old != update::file_sha(&std::env::current_exe()?)? {
        return Err(io::Error::other("Old process executable changed"));
    }
    copy_exclusive(&checked_path(&folder.join(ENTRY))?, &staged)?;
    if update::file_sha(&staged)? != manifest.exe_sha256 {
        return Err(io::Error::other("Sibling staging changed"));
    }
    if unsafe { WaitForSingleObject(parent.0, 15_000) } != WAIT_OBJECT_0 {
        return Err(io::Error::other("Previous process did not exit"));
    }
    let lock = lock()?;
    if !matches!(
        unsafe { WaitForSingleObject(lock.0, 0) },
        WAIT_OBJECT_0 | WAIT_ABANDONED
    ) {
        return Err(io::Error::other("Another update is in progress"));
    }
    if safe_install_path(&target)? != target
        || update::file_sha(&target)? != old
        || update::file_sha(&checked_path(&staged)?)? != manifest.exe_sha256
    {
        return Err(io::Error::other("Install path changed before replacement"));
    }
    let journal = Journal {
        target: target.clone(),
        transaction: transaction.path().to_owned(),
        old_sha: old,
        old_version: VERSION.into(),
    };
    durable(
        &folder.join("transaction.json"),
        &serde_json::to_vec(&journal)?,
    )?;
    let _ = transaction.keep();
    let result = replace(&target, &staged, Some(&backup));
    let mut child = if result.is_ok() && hash(&target).as_deref() == Some(&manifest.exe_sha256) {
        Command::new(&target)
            .arg("--updated")
            .arg(&folder)
            .spawn()
            .ok()
    } else {
        None
    };
    let healthy = await_health(child.as_mut(), &folder, &manifest);
    if !healthy && let Some(mut child) = child {
        let _ = child.kill();
        let _ = child.wait();
    }
    let manual = result.is_err();
    settle(&folder, &journal, &manifest, healthy, manual)?;
    if manual {
        tray::open(ptr::null_mut(), folder.as_os_str());
    }
    if !healthy {
        Command::new(&target).arg("--background").spawn()?;
    }
    Ok(())
}

fn hash(path: &Path) -> Option<String> {
    checked_path(path)
        .ok()
        .and_then(|path| update::file_sha(&path).ok())
}

fn await_health(child: Option<&mut Child>, folder: &Path, manifest: &Manifest) -> bool {
    let Some(child) = child else {
        return false;
    };
    let deadline = Instant::now() + Duration::from_secs(12);
    while Instant::now() < deadline {
        if !matches!(child.try_wait(), Ok(None)) {
            return false;
        }
        if fs::read_to_string(folder.join("healthy")).as_deref().ok() == Some(&manifest.exe_sha256)
        {
            return true;
        }
        thread::sleep(Duration::from_millis(50));
    }
    false
}

fn settle(
    folder: &Path,
    journal: &Journal,
    manifest: &Manifest,
    healthy: bool,
    keep_download: bool,
) -> io::Result<()> {
    let parent = journal
        .target
        .parent()
        .ok_or_else(|| io::Error::other("Missing install path"))?;
    let txn = checked_path(&journal.transaction)?;
    if txn.parent() != Some(parent)
        || !txn
            .file_name()
            .and_then(OsStr::to_str)
            .is_some_and(|s| s.starts_with(".keyarc-update-"))
    {
        return Err(io::Error::other("Invalid recovery transaction path"));
    }
    let target = &journal.target;
    let backup = txn.join("previous.exe");
    let current = hash(target);
    let previous = hash(&backup);
    match update::recovery(
        current.as_deref(),
        previous.as_deref(),
        &journal.old_sha,
        &manifest.exe_sha256,
        healthy,
    ) {
        Recovery::AlreadyOld | Recovery::Keep => {}
        Recovery::Restore => {
            if current.is_some() {
                replace(target, &backup, None)?;
            } else if target
                .symlink_metadata()
                .is_err_and(|error| error.kind() == io::ErrorKind::NotFound)
            {
                if unsafe {
                    MoveFileExW(
                        os_wide(backup.as_os_str()).as_ptr(),
                        os_wide(target.as_os_str()).as_ptr(),
                        MOVEFILE_WRITE_THROUGH,
                    )
                } == 0
                {
                    return Err(io::Error::last_os_error());
                }
            } else {
                return Err(io::Error::other("Unsafe restore path"));
            }
            if hash(target).as_deref() != Some(&journal.old_sha) {
                return Err(io::Error::other("Backup digest did not restore"));
            }
        }
        Recovery::Unrecognized => {
            return Err(io::Error::other(
                "Install state does not match verified transaction; backup retained",
            ));
        }
    }
    if !keep_download && !folder.join("finished").is_file() {
        durable(&folder.join("finished"), b"finished")?;
    }
    fs::remove_file(folder.join("transaction.json"))?;
    let _ = fs::remove_dir_all(txn);
    if !keep_download {
        clean_download(folder);
    }
    Ok(())
}

fn clean_download(folder: &Path) {
    // The updater executable remains open until this process exits.
    if fs::remove_file(folder.join(UPDATER)).is_ok() {
        let _ = fs::remove_dir_all(folder);
    }
}

fn journal(directory: &Path) -> io::Result<Journal> {
    use std::io::Read;
    let mut data = Vec::new();
    File::open(checked_path(&directory.join("transaction.json"))?)?
        .take(16_385)
        .read_to_end(&mut data)?;
    if data.len() > 16_384 {
        return Err(io::Error::other("Oversized update journal"));
    }
    serde_json::from_slice(&data).map_err(io::Error::other)
}

pub fn healthy(directory: &Path) -> io::Result<()> {
    let journal = journal(directory)?;
    let manifest = validated_bundle(directory, &journal.old_version)?;
    let current = safe_install_path(&std::env::current_exe()?)?;
    if current != journal.target
        || manifest.version != VERSION
        || hash(&current).as_deref() != Some(&manifest.exe_sha256)
    {
        return Err(io::Error::other("Unexpected updated process"));
    }
    durable(&directory.join("healthy"), manifest.exe_sha256.as_bytes())
}

static STARTUP_RECOVERY_ERROR: OnceLock<String> = OnceLock::new();

pub fn startup_recovery_error() -> Option<&'static str> {
    STARTUP_RECOVERY_ERROR.get().map(String::as_str)
}

pub fn record_recovery_error(error: &io::Error) {
    let _ = STARTUP_RECOVERY_ERROR.set(error.to_string());
}

pub fn recover_at_startup(base: &Path) -> bool {
    recover_existing(base).unwrap_or_else(|error| {
        record_recovery_error(&error);
        false
    })
}

fn recover_existing(base: &Path) -> io::Result<bool> {
    let root = update_root(base)?;
    let Ok(current) = safe_install_path(&std::env::current_exe()?) else {
        return Ok(false);
    };
    for entry in fs::read_dir(root)?.take(64) {
        match entry.and_then(|entry| recover_folder(&entry.path(), &current)) {
            Ok(true) => return Ok(true),
            Ok(false) => {}
            Err(error) => record_recovery_error(&error),
        }
    }
    Ok(false)
}

fn recover_folder(folder: &Path, current: &Path) -> io::Result<bool> {
    if !folder
        .file_name()
        .and_then(OsStr::to_str)
        .is_some_and(|name| name.starts_with("verified-"))
    {
        return Ok(false);
    }
    let folder = checked_path(folder)?;
    match fs::symlink_metadata(folder.join("transaction.json")) {
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            if fs::symlink_metadata(folder.join("finished")).is_ok_and(|marker| marker.is_file()) {
                clean_download(&folder);
            }
            return Ok(false);
        }
        Err(error) => return Err(error),
    }
    let journal = journal(&folder)?;
    if journal.target != current {
        return Ok(false);
    }

    let manifest = validated_bundle(&folder, &journal.old_version)?;
    let lock = lock()?;
    match unsafe { WaitForSingleObject(lock.0, 0) } {
        WAIT_OBJECT_0 | WAIT_ABANDONED => {}
        WAIT_TIMEOUT => return Ok(true),
        _ => return Err(io::Error::last_os_error()),
    }
    if hash(current).as_deref() == Some(&manifest.exe_sha256)
        && fs::read_to_string(folder.join("healthy")).as_deref().ok() != Some(&manifest.exe_sha256)
    {
        let updater = checked_path(&folder.join(UPDATER))?;
        if hash(&updater).as_deref() != Some(&journal.old_sha) {
            return Err(io::Error::other("Recovery updater changed"));
        }
        // Only yield to recovery after a verified updater successfully started.
        spawn_recovery(&updater, &folder)?;
        return Ok(true);
    }
    settle(&folder, &journal, &manifest, true, false)?;
    Ok(false)
}

fn spawn_recovery(exe: &Path, folder: &Path) -> io::Result<()> {
    spawn_updater_mode(exe, folder, "--update-recover")
}

pub fn recover(directory: &Path, parent: usize) -> io::Result<()> {
    let parent = Handle(parent as HANDLE);
    let folder = checked_path(directory)?;
    let journal = journal(&folder)?;
    if safe_install_path(&image(parent.0)?)? != journal.target {
        return Err(io::Error::other("Recovery parent does not own target"));
    }
    let manifest = validated_bundle(&folder, &journal.old_version)?;
    if unsafe { WaitForSingleObject(parent.0, 15_000) } != WAIT_OBJECT_0 {
        return Err(io::Error::other("Recovery parent did not exit"));
    }
    let lock = lock()?;
    if !matches!(
        unsafe { WaitForSingleObject(lock.0, 3000) },
        WAIT_OBJECT_0 | WAIT_ABANDONED
    ) {
        return Err(io::Error::other("Recovery lock unavailable"));
    }
    settle(&folder, &journal, &manifest, false, false)?;
    Command::new(&journal.target).arg("--background").spawn()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn startup_keeps_running_and_records_a_broken_update_root() {
        let directory = tempfile::tempdir().unwrap();
        fs::write(directory.path().join("updates"), b"not a directory").unwrap();
        assert!(!recover_at_startup(directory.path()));
        assert!(startup_recovery_error().is_some());
    }
}
