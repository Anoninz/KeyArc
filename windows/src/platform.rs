use keyarc_core::{
    config::{Config, Role},
    identity::{Identity, TrustStore},
    input::hid_to_windows,
    session::{Command, Engine, Event, PairPrompt, PlatformAction, PlatformResult, Ticket},
};
use keyarc_windows::injector::{Backend, Geometry, Injector, Journal, Packet, Press, Rect};
use std::{
    collections::BTreeSet,
    fs,
    io::{self, Write},
    path::Path,
    ptr,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, RecvTimeoutError, TryRecvError, sync_channel},
    },
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::*,
    Graphics::Gdi::*,
    Security::{
        Cryptography::*, GetTokenInformation, TOKEN_QUERY, TOKEN_STATISTICS, TokenStatistics,
    },
    System::{
        LibraryLoader::GetModuleHandleW,
        Registry::*,
        RemoteDesktop::{
            NOTIFY_FOR_THIS_SESSION, WTSRegisterSessionNotification,
            WTSUnRegisterSessionNotification,
        },
        StationsAndDesktops::*,
        Threading::{CreateMutexW, GetCurrentProcess, OpenProcessToken},
    },
    UI::{Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
};
use windows_sys::core::BOOL;

const EXTRA_INFO: usize = 0x4B41_4B56;
const TICK: Duration = Duration::from_millis(5);
static INTERACTIVE: AtomicBool = AtomicBool::new(true);

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

struct Handle(HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        unsafe {
            CloseHandle(self.0);
        }
    }
}

fn logon_key() -> io::Result<String> {
    let mut token = ptr::null_mut();
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let token = Handle(token);
    let mut stats = TOKEN_STATISTICS::default();
    let mut needed = 0;
    if unsafe {
        GetTokenInformation(
            token.0,
            TokenStatistics,
            (&mut stats as *mut TOKEN_STATISTICS).cast(),
            size_of::<TOKEN_STATISTICS>() as u32,
            &mut needed,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    let luid = stats.AuthenticationId;
    Ok(format!("{:08x}-{:08x}", luid.HighPart as u32, luid.LowPart))
}

fn single_instance(logon: &str) -> io::Result<Handle> {
    let name = wide(&format!("Local\\KeyArc.Receiver.{logon}"));
    unsafe {
        SetLastError(0);
        let handle = CreateMutexW(ptr::null(), 0, name.as_ptr());
        if handle.is_null() {
            return Err(io::Error::last_os_error());
        }
        let guard = Handle(handle);
        if GetLastError() == ERROR_ALREADY_EXISTS {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                "KeyArc receiver is already running.",
            ));
        }
        Ok(guard)
    }
}

struct SessionJournal(HKEY);
impl SessionJournal {
    fn open(logon: &str) -> io::Result<Self> {
        let path = wide(&format!("Software\\KeyArc\\KVM\\Release-{logon}"));
        let mut key = ptr::null_mut();
        let result = unsafe {
            RegCreateKeyExW(
                HKEY_CURRENT_USER,
                path.as_ptr(),
                0,
                ptr::null(),
                REG_OPTION_VOLATILE,
                KEY_QUERY_VALUE | KEY_SET_VALUE,
                ptr::null(),
                &mut key,
                ptr::null_mut(),
            )
        };
        if result == ERROR_SUCCESS {
            Ok(Self(key))
        } else {
            Err(io::Error::from_raw_os_error(result as i32))
        }
    }
}
impl Drop for SessionJournal {
    fn drop(&mut self) {
        unsafe {
            RegCloseKey(self.0);
        }
    }
}
impl Journal for SessionJournal {
    fn load(&self) -> io::Result<BTreeSet<Press>> {
        let mut bytes = [0u8; 1024];
        let mut count = bytes.len() as u32;
        let result = unsafe {
            RegGetValueW(
                self.0,
                ptr::null(),
                windows_sys::w!("PressedV1"),
                RRF_RT_REG_BINARY,
                ptr::null_mut(),
                bytes.as_mut_ptr().cast(),
                &mut count,
            )
        };
        if result == ERROR_FILE_NOT_FOUND {
            return Ok(BTreeSet::new());
        }
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        let (items, remainder) = bytes[..count as usize].as_chunks::<2>();
        if !remainder.is_empty() {
            return Err(invalid_journal());
        }
        items.iter().try_fold(BTreeSet::new(), |mut out, item| {
            let key = Press::from_code(u16::from_le_bytes(*item)).ok_or_else(invalid_journal)?;
            if !out.insert(key) {
                return Err(invalid_journal());
            }
            Ok(out)
        })
    }

    fn replace(&self, keys: &BTreeSet<Press>) -> io::Result<()> {
        let bytes: Vec<u8> = keys
            .iter()
            .flat_map(|key| key.code().to_le_bytes())
            .collect();
        let result = unsafe {
            RegSetValueExW(
                self.0,
                windows_sys::w!("PressedV1"),
                0,
                REG_BINARY,
                bytes.as_ptr(),
                bytes.len() as u32,
            )
        };
        if result == ERROR_SUCCESS {
            Ok(())
        } else {
            Err(io::Error::from_raw_os_error(result as i32))
        }
    }
}
fn invalid_journal() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "Invalid session release journal.",
    )
}

fn protect(bytes: &mut [u8], encrypt: bool) -> io::Result<Vec<u8>> {
    let size = u32::try_from(bytes.len()).map_err(io::Error::other)?;
    let input = CRYPT_INTEGER_BLOB {
        cbData: size,
        pbData: bytes.as_mut_ptr(),
    };
    let mut output = CRYPT_INTEGER_BLOB::default();
    let status = unsafe {
        if encrypt {
            CryptProtectData(
                &input,
                windows_sys::w!("KeyArc KVM identity"),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        } else {
            CryptUnprotectData(
                &input,
                ptr::null_mut(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        }
    };
    bytes.fill(0);
    if status == 0 {
        return Err(io::Error::last_os_error());
    }
    if output.pbData.is_null() {
        return Err(io::Error::other("DPAPI returned no data"));
    }
    let data = unsafe {
        let slice = std::slice::from_raw_parts_mut(output.pbData, output.cbData as usize);
        let data = slice.to_vec();
        for byte in slice {
            ptr::write_volatile(byte, 0);
        }
        LocalFree(output.pbData.cast());
        data
    };
    Ok(data)
}

fn load_identity(directory: &Path) -> io::Result<Identity> {
    let file = directory.join("identity.dpapi");
    match fs::read(&file) {
        Ok(mut encrypted) => {
            let mut decoded = protect(&mut encrypted, false)?;
            let keys = serde_json::from_slice::<(Vec<u8>, Vec<u8>)>(&decoded);
            decoded.fill(0);
            let (certificate, key) = keys?;
            Identity::from_der(certificate, key)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            let identity = Identity::generate()?;
            let mut encoded =
                serde_json::to_vec(&(identity.certificate_der(), identity.pkcs8_der()))?;
            let encrypted = protect(&mut encoded, true)?;
            let mut staging = tempfile::NamedTempFile::new_in(directory)?;
            staging.write_all(&encrypted)?;
            staging.as_file().sync_all()?;
            staging
                .persist_noclobber(file)
                .map_err(|error| error.error)?;
            Ok(identity)
        }
        Err(e) => Err(e),
    }
}

fn default_input_desktop() -> bool {
    unsafe {
        let desktop = OpenInputDesktop(0, 0, DESKTOP_READOBJECTS);
        if desktop.is_null() {
            return false;
        }
        let mut name = [0u16; 64];
        let mut used = 0;
        let ok = GetUserObjectInformationW(
            desktop,
            UOI_NAME,
            name.as_mut_ptr().cast(),
            std::mem::size_of_val(&name) as u32,
            &mut used,
        );
        CloseDesktop(desktop);
        ok != 0 && name.starts_with(&[68, 101, 102, 97, 117, 108, 116, 0]) // Default
    }
}

struct Win32Backend {
    preferred: Option<Vec<u16>>,
}

impl Backend for Win32Backend {
    fn desktop_available(&self) -> bool {
        INTERACTIVE.load(Ordering::Acquire) && default_input_desktop()
    }

    fn geometry(&self) -> Option<Geometry> {
        struct Search<'a> {
            name: &'a [u16],
            monitor: HMONITOR,
        }
        unsafe extern "system" fn find(
            monitor: HMONITOR,
            _: HDC,
            _: *mut RECT,
            data: LPARAM,
        ) -> BOOL {
            let search = unsafe { &mut *(data as *mut Search<'_>) };
            let mut info = MONITORINFOEXW::default();
            info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
            if unsafe { GetMonitorInfoW(monitor, &mut info.monitorInfo) } != 0
                && info.szDevice.starts_with(search.name)
            {
                search.monitor = monitor;
                0
            } else {
                1
            }
        }
        unsafe {
            let preferred = if let Some(name) = &self.preferred {
                let mut search = Search {
                    name,
                    monitor: ptr::null_mut(),
                };
                EnumDisplayMonitors(
                    ptr::null_mut(),
                    ptr::null(),
                    Some(find),
                    (&mut search as *mut Search<'_>) as LPARAM,
                );
                search.monitor
            } else {
                ptr::null_mut()
            };
            let monitor = if preferred.is_null() {
                MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY)
            } else {
                preferred
            };
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..MONITORINFO::default()
            };
            if monitor.is_null() || GetMonitorInfoW(monitor, &mut info) == 0 {
                return None;
            }
            let screen = info.rcMonitor;
            Some(Geometry {
                monitor: Rect {
                    x: screen.left,
                    y: screen.top,
                    width: screen.right - screen.left,
                    height: screen.bottom - screen.top,
                },
                desktop: Rect {
                    x: GetSystemMetrics(SM_XVIRTUALSCREEN),
                    y: GetSystemMetrics(SM_YVIRTUALSCREEN),
                    width: GetSystemMetrics(SM_CXVIRTUALSCREEN),
                    height: GetSystemMetrics(SM_CYVIRTUALSCREEN),
                },
            })
        }
    }

    fn already_down(&self, press: Press) -> bool {
        let key = match press {
            Press::Key(usage) => {
                let Some(scan) = hid_to_windows(usage) else {
                    return true;
                };
                let code = u32::from(scan.make) | if scan.is_extended { 0xE000 } else { 0 };
                unsafe { MapVirtualKeyW(code, MAPVK_VSC_TO_VK_EX) }
            }
            Press::Button(1) => u32::from(VK_LBUTTON),
            Press::Button(2) => u32::from(VK_RBUTTON),
            Press::Button(3) => u32::from(VK_MBUTTON),
            Press::Button(4) => u32::from(VK_XBUTTON1),
            Press::Button(5) => u32::from(VK_XBUTTON2),
            Press::Button(_) => return true,
        };
        key != 0 && unsafe { GetAsyncKeyState(key as i32) } < 0
    }

    fn send(&mut self, packet: Packet) -> bool {
        fn mouse(flags: u32, x: i32, y: i32, data: u32) -> INPUT {
            INPUT {
                r#type: INPUT_MOUSE,
                Anonymous: INPUT_0 {
                    mi: MOUSEINPUT {
                        dx: x,
                        dy: y,
                        mouseData: data,
                        dwFlags: flags,
                        time: 0,
                        dwExtraInfo: EXTRA_INFO,
                    },
                },
            }
        }
        let event = match packet {
            Packet::Key { scan, up } => INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: 0,
                        wScan: u16::from(scan.make),
                        time: 0,
                        dwExtraInfo: EXTRA_INFO,
                        dwFlags: KEYEVENTF_SCANCODE
                            | if up { KEYEVENTF_KEYUP } else { 0 }
                            | if scan.is_extended {
                                KEYEVENTF_EXTENDEDKEY
                            } else {
                                0
                            },
                    },
                },
            },
            Packet::Move { dx, dy } => mouse(MOUSEEVENTF_MOVE, dx, dy, 0),
            Packet::Absolute { x, y } => mouse(
                MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                x,
                y,
                0,
            ),
            Packet::Vertical(delta) => mouse(MOUSEEVENTF_WHEEL, 0, 0, delta as u32),
            Packet::Horizontal(delta) => mouse(MOUSEEVENTF_HWHEEL, 0, 0, delta as u32),
            Packet::Button { button, down } => {
                let (flags, data) = match (button, down) {
                    (1, true) => (MOUSEEVENTF_LEFTDOWN, 0),
                    (1, false) => (MOUSEEVENTF_LEFTUP, 0),
                    (2, true) => (MOUSEEVENTF_RIGHTDOWN, 0),
                    (2, false) => (MOUSEEVENTF_RIGHTUP, 0),
                    (3, true) => (MOUSEEVENTF_MIDDLEDOWN, 0),
                    (3, false) => (MOUSEEVENTF_MIDDLEUP, 0),
                    (4 | 5, true) => (MOUSEEVENTF_XDOWN, u32::from(button - 3)),
                    (4 | 5, false) => (MOUSEEVENTF_XUP, u32::from(button - 3)),
                    _ => return false,
                };
                mouse(flags, 0, 0, data)
            }
        };
        unsafe { SendInput(1, &event, size_of::<INPUT>() as i32) == 1 }
    }
}

enum InjectionEvent {
    Ready { ready: bool, generation: u32 },
    Result(PlatformResult),
}

fn injector_thread(
    logon: String,
    preferred: Option<String>,
    jobs: mpsc::Receiver<(Ticket, PlatformAction)>,
    results: mpsc::SyncSender<InjectionEvent>,
) -> io::Result<()> {
    let backend = Win32Backend {
        preferred: preferred.as_deref().map(wide),
    };
    let mut injector = Injector::new(backend, SessionJournal::open(&logon)?)?;
    let mut recovering = true;
    let mut generation = 0u32;
    let mut previous_geometry = None;
    let mut last_report = None;
    let mut next_sample = Instant::now();
    let mut retry_at = next_sample;
    loop {
        let now = Instant::now();
        if now >= next_sample {
            next_sample = now + Duration::from_millis(50);
            let geometry = injector.ready_geometry();
            if recovering && geometry.is_some() && now >= retry_at {
                recovering = !injector.clear_all();
                retry_at = now + Duration::from_millis(250);
            }
            if previous_geometry != geometry {
                generation = generation.wrapping_add(1);
                previous_geometry = geometry;
            }
            let state = (geometry.is_some() && !recovering, generation);
            if last_report != Some(state)
                && results
                    .try_send(InjectionEvent::Ready {
                        ready: state.0,
                        generation,
                    })
                    .is_ok()
            {
                last_report = Some(state);
            }
        }
        match jobs.recv_timeout(TICK) {
            Ok((ticket, action)) => {
                let ok = injector.apply(action, generation);
                if !ok
                    && matches!(
                        action,
                        PlatformAction::Inject(_) | PlatformAction::Release(_)
                    )
                {
                    recovering = true;
                }
                if results
                    .send(InjectionEvent::Result(PlatformResult { ticket, ok }))
                    .is_err()
                {
                    break;
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    let _ = injector.clear_all();
    Ok(())
}

unsafe extern "system" fn window_proc(
    window: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match message {
        WM_WTSSESSION_CHANGE => {
            match wparam as u32 {
                WTS_SESSION_LOCK
                | WTS_CONSOLE_DISCONNECT
                | WTS_REMOTE_DISCONNECT
                | WTS_SESSION_LOGOFF => INTERACTIVE.store(false, Ordering::Release),
                WTS_SESSION_UNLOCK | WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT => {
                    INTERACTIVE.store(true, Ordering::Release)
                }
                _ => {}
            }
            0
        }
        WM_POWERBROADCAST => {
            if wparam == PBT_APMSUSPEND as usize {
                INTERACTIVE.store(false, Ordering::Release);
            }
            if wparam == PBT_APMRESUMEAUTOMATIC as usize {
                INTERACTIVE.store(true, Ordering::Release);
            }
            1
        }
        WM_QUERYENDSESSION => 1,
        WM_ENDSESSION if wparam != 0 => {
            unsafe {
                PostQuitMessage(0);
            }
            0
        }
        WM_DESTROY => {
            unsafe {
                PostQuitMessage(0);
            }
            0
        }
        _ => unsafe { DefWindowProcW(window, message, wparam, lparam) },
    }
}

struct Window(HWND);
impl Window {
    fn create() -> io::Result<Self> {
        unsafe {
            let class = windows_sys::w!("KeyArc.Receiver");
            let instance = GetModuleHandleW(ptr::null());
            let spec = WNDCLASSW {
                lpfnWndProc: Some(window_proc),
                hInstance: instance,
                lpszClassName: class,
                ..WNDCLASSW::default()
            };
            if RegisterClassW(&spec) == 0 {
                return Err(io::Error::last_os_error());
            }
            let window = CreateWindowExW(
                0,
                class,
                windows_sys::w!("KeyArc · KVM Receiver"),
                WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
                CW_USEDEFAULT,
                CW_USEDEFAULT,
                420,
                100,
                ptr::null_mut(),
                ptr::null_mut(),
                instance,
                ptr::null(),
            );
            if window.is_null() {
                return Err(io::Error::last_os_error());
            }
            let guard = Self(window);
            if WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) == 0 {
                return Err(io::Error::last_os_error());
            }
            let label = CreateWindowExW(
                0,
                windows_sys::w!("STATIC"),
                windows_sys::w!("Ready for a pairing request. Close this window to stop sharing."),
                WS_CHILD | WS_VISIBLE,
                14,
                12,
                385,
                40,
                window,
                ptr::null_mut(),
                instance,
                ptr::null(),
            );
            if label.is_null() {
                return Err(io::Error::last_os_error());
            }
            ShowWindow(window, SW_SHOWNOACTIVATE);
            Ok(guard)
        }
    }

    fn pump(&self) -> bool {
        unsafe {
            let mut message = MSG::default();
            while PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                if message.message == WM_QUIT {
                    return false;
                }
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
            true
        }
    }
}
impl Drop for Window {
    fn drop(&mut self) {
        unsafe {
            WTSUnRegisterSessionNotification(self.0);
            if IsWindow(self.0) != 0 {
                DestroyWindow(self.0);
            }
        }
    }
}

pub fn show_error(error: &str) {
    let text = wide(error);
    unsafe {
        MessageBoxW(
            ptr::null_mut(),
            text.as_ptr(),
            windows_sys::w!("KeyArc receiver"),
            MB_OK | MB_ICONERROR,
        );
    }
}

fn ask_pair(prompt: PairPrompt) -> bool {
    let text = wide(&format!(
        "Allow {} to control this desktop?\n\nPeer: {}\nThis PC: {}",
        prompt.peer_name, prompt.peer_fingerprint, prompt.local_fingerprint
    ));
    INTERACTIVE.load(Ordering::Acquire)
        && default_input_desktop()
        && unsafe {
            MessageBoxW(
                ptr::null_mut(),
                text.as_ptr(),
                windows_sys::w!("KeyArc pairing"),
                MB_OKCANCEL | MB_ICONQUESTION | MB_DEFBUTTON2,
            ) == IDOK
        }
}

pub fn run() -> io::Result<()> {
    let logon = logon_key()?;
    let _instance = single_instance(&logon)?;
    let directory = std::env::var_os("LOCALAPPDATA")
        .map(std::path::PathBuf::from)
        .ok_or_else(|| io::Error::other("LOCALAPPDATA is unavailable"))?
        .join("KeyArc")
        .join("KVM");
    fs::create_dir_all(&directory)?;
    let config_path = directory.join("kvm.json");
    let mut config = match Config::load(&config_path) {
        Ok(config) => config,
        Err(e) if e.kind() == io::ErrorKind::NotFound => Config::default(),
        Err(e) => return Err(e),
    };
    config.role = Role::Receiver;
    if !config_path.exists() {
        config.enabled = true;
        config.device_name = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "Windows PC".into());
    }
    let identity = load_identity(&directory)?;
    let preferred = config.preferred_receive_display_id.clone();
    let mut engine = Engine::new(
        config,
        identity,
        TrustStore::new(directory.join("trust.json")),
        Some(config_path),
        None,
    )?;
    let window = Window::create()?;
    let (jobs, work) = sync_channel(32);
    let (results, events) = sync_channel(64);
    let injector = thread::Builder::new()
        .name("KeyArc SendInput".into())
        .spawn(move || injector_thread(logon, preferred, work, results))?;
    let (approval, responses) = mpsc::channel();
    let mut dialog = false;
    let mut shutdown = None;
    let mut interactive = INTERACTIVE.load(Ordering::Acquire);
    loop {
        let now = Instant::now();
        if shutdown.is_none() && !window.pump() {
            engine.shut_down(now);
            shutdown = Some(now + Duration::from_millis(750));
        }
        let current = INTERACTIVE.load(Ordering::Acquire);
        if shutdown.is_none() && current != interactive {
            interactive = current;
            engine.command(
                0,
                if current {
                    Command::Resume
                } else {
                    Command::Suspend
                },
                now,
            );
        }
        loop {
            match events.try_recv() {
                Ok(InjectionEvent::Ready { ready, generation }) => {
                    engine.platform_changed(ready, false, generation, now)
                }
                Ok(InjectionEvent::Result(result)) => engine.platform_result(result, now),
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    engine.shut_down(now);
                    drop(jobs);
                    return injector
                        .join()
                        .map_err(|_| io::Error::other("Input worker failed"))?;
                }
            }
        }
        if let Ok((id, allow)) = responses.try_recv() {
            dialog = false;
            engine.command(0, Command::Approve { id, allow }, now);
        }
        engine.tick(now);
        while let Some(event) = engine.pop_event() {
            match event {
                Event::Platform { ticket, action } => {
                    if jobs.try_send((ticket, action)).is_err() {
                        engine.platform_result(PlatformResult { ticket, ok: false }, now);
                    }
                }
                Event::PairPrompt(prompt) if prompt.incoming && !dialog && shutdown.is_none() => {
                    let approval = approval.clone();
                    dialog = thread::Builder::new()
                        .name("KeyArc pairing".into())
                        .spawn(move || {
                            let id = prompt.id;
                            let _ = approval.send((id, ask_pair(prompt)));
                        })
                        .is_ok();
                }
                _ => {}
            }
        }
        if let Some(deadline) = shutdown
            && (!engine.snapshot().release_pending || now >= deadline)
        {
            break;
        }
        thread::sleep(TICK);
    }
    drop(jobs);
    drop(events);
    injector
        .join()
        .map_err(|_| io::Error::other("Input worker failed"))?
}
