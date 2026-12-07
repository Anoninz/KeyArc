use crate::pipe::{Job, Principal, Server};
use keyarc_core::{
    config::{Config, Role},
    discovery::Endpoint,
    identity::{Identity, TrustStore},
    input::hid_to_windows,
    session::{Command, Engine, Event, PairPrompt, PlatformAction, PlatformResult, Ticket},
};
use keyarc_windows::injector::{Backend, Geometry, Injector, Journal, Packet, Press, Rect};
use keyarc_windows::ipc::{Request, outcome_exit};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{self, Write},
    path::Path,
    ptr,
    sync::{
        atomic::{AtomicBool, AtomicI32, AtomicU32, Ordering},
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
            NOTIFY_FOR_THIS_SESSION, WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION, WTSActive,
            WTSConnectState, WTSFreeMemory, WTSQuerySessionInformationW,
            WTSRegisterSessionNotification, WTSUnRegisterSessionNotification,
        },
        StationsAndDesktops::*,
        Threading::{CreateMutexW, GetCurrentProcess, OpenProcessToken},
    },
    UI::{
        Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent},
        Input::KeyboardAndMouse::*,
        WindowsAndMessaging::*,
    },
};
use windows_sys::core::BOOL;

const EXTRA_INFO: usize = 0x4B41_4B56;
const TICK: Duration = Duration::from_millis(5);
static INTERACTIVE: AtomicBool = AtomicBool::new(true);
static SESSION_AVAILABLE: AtomicBool = AtomicBool::new(true);
static POWER_AVAILABLE: AtomicBool = AtomicBool::new(true);
static PAIR_REPLY: AtomicI32 = AtomicI32::new(0);
static DISPLAY_EPOCH: AtomicU32 = AtomicU32::new(0);

fn session_active() -> bool {
    unsafe {
        let mut value = ptr::null_mut();
        let mut size = 0;
        if WTSQuerySessionInformationW(
            WTS_CURRENT_SERVER_HANDLE,
            WTS_CURRENT_SESSION,
            WTSConnectState,
            &mut value,
            &mut size,
        ) == 0
        {
            return false;
        }
        let active = !value.is_null()
            && size as usize == size_of::<i32>()
            && value.cast::<i32>().read_unaligned() == WTSActive;
        WTSFreeMemory(value.cast());
        active
    }
}

fn publish_interactive() {
    INTERACTIVE.store(
        SESSION_AVAILABLE.load(Ordering::Acquire) && POWER_AVAILABLE.load(Ordering::Acquire),
        Ordering::Release,
    );
    DISPLAY_EPOCH.fetch_add(1, Ordering::AcqRel);
}

pub(crate) fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain([0]).collect()
}

pub(crate) struct Handle(pub HANDLE);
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

    fn cursor(&self) -> Option<(i32, i32)> {
        let mut point = POINT::default();
        (unsafe { GetCursorPos(&mut point) } != 0).then_some((point.x, point.y))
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
    EdgeReturn(Ticket, u8, u16),
}

fn injector_thread(
    logon: String,
    preferred: Option<String>,
    edge_settings: keyarc_core::config::EdgeSettings,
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
    let started = next_sample;
    let mut display_epoch = DISPLAY_EPOCH.load(Ordering::Acquire);
    loop {
        let now = Instant::now();
        let epoch = DISPLAY_EPOCH.load(Ordering::Acquire);
        if epoch != display_epoch {
            display_epoch = epoch;
            next_sample = now;
            recovering = true;
            generation = generation.wrapping_add(1);
            let _ = results.try_send(InjectionEvent::Ready {
                ready: false,
                generation,
            });
        }
        if now >= next_sample {
            next_sample = now + Duration::from_millis(50);
            let geometry = injector.ready_geometry();
            if previous_geometry != geometry {
                recovering = true;
                generation = generation.wrapping_add(1);
                previous_geometry = geometry;
            }
            if recovering && geometry.is_some() && now >= retry_at {
                recovering = !injector.clear_all();
                retry_at = now + Duration::from_millis(250);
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
                let (ok, edge) = if DISPLAY_EPOCH.load(Ordering::Acquire) != display_epoch
                    || (recovering && !matches!(action, PlatformAction::Release(_)))
                {
                    (false, None)
                } else {
                    injector.apply_with_edge(
                        action,
                        generation,
                        now.duration_since(started).as_millis() as u64,
                        &edge_settings,
                    )
                };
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
                if let Some((edge, position)) = edge {
                    let _ = results.try_send(InjectionEvent::EdgeReturn(ticket, edge, position));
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
                | WTS_SESSION_LOGOFF => SESSION_AVAILABLE.store(false, Ordering::Release),
                WTS_SESSION_UNLOCK | WTS_CONSOLE_CONNECT | WTS_REMOTE_CONNECT
                | WTS_SESSION_LOGON => SESSION_AVAILABLE.store(true, Ordering::Release),
                _ => return 0,
            }
            publish_interactive();
            0
        }
        WM_POWERBROADCAST => {
            if wparam == PBT_APMSUSPEND as usize {
                POWER_AVAILABLE.store(false, Ordering::Release);
                publish_interactive();
            }
            if matches!(wparam as u32, PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND) {
                POWER_AVAILABLE.store(true, Ordering::Release);
                publish_interactive();
            }
            1
        }
        WM_DISPLAYCHANGE | WM_DPICHANGED => {
            DISPLAY_EPOCH.fetch_add(1, Ordering::AcqRel);
            0
        }
        WM_COMMAND => {
            let id = (wparam & 0xffff) as i32;
            if matches!(id, IDOK | IDCANCEL) {
                PAIR_REPLY.store(id, Ordering::Release);
            }
            0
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

unsafe extern "system" fn desktop_changed(
    _: HWINEVENTHOOK,
    _: u32,
    _: HWND,
    _: i32,
    _: i32,
    _: u32,
    _: u32,
) {
    DISPLAY_EPOCH.fetch_add(1, Ordering::AcqRel);
}

struct Window {
    handle: HWND,
    desktop_hook: HWINEVENTHOOK,
    label: HWND,
    approve: HWND,
    deny: HWND,
}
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
                440,
                190,
                ptr::null_mut(),
                ptr::null_mut(),
                instance,
                ptr::null(),
            );
            if window.is_null() {
                return Err(io::Error::last_os_error());
            }
            let mut guard = Self {
                handle: window,
                desktop_hook: ptr::null_mut(),
                label: ptr::null_mut(),
                approve: ptr::null_mut(),
                deny: ptr::null_mut(),
            };
            if WTSRegisterSessionNotification(window, NOTIFY_FOR_THIS_SESSION) == 0 {
                return Err(io::Error::last_os_error());
            }
            guard.desktop_hook = SetWinEventHook(
                EVENT_SYSTEM_DESKTOPSWITCH,
                EVENT_SYSTEM_DESKTOPSWITCH,
                ptr::null_mut(),
                Some(desktop_changed),
                0,
                0,
                WINEVENT_OUTOFCONTEXT,
            );
            guard.label = CreateWindowExW(
                0,
                windows_sys::w!("STATIC"),
                windows_sys::w!("KeyArc receiver · Waiting for a pairing request"),
                WS_CHILD | WS_VISIBLE,
                14,
                12,
                385,
                75,
                window,
                ptr::null_mut(),
                instance,
                ptr::null_mut(),
            );
            guard.approve = CreateWindowExW(
                0,
                windows_sys::w!("BUTTON"),
                windows_sys::w!("Allow"),
                WS_CHILD | WS_TABSTOP,
                14,
                97,
                90,
                28,
                window,
                IDOK as usize as _,
                instance,
                ptr::null_mut(),
            );
            guard.deny = CreateWindowExW(
                0,
                windows_sys::w!("BUTTON"),
                windows_sys::w!("Deny"),
                WS_CHILD | WS_TABSTOP,
                115,
                97,
                90,
                28,
                window,
                IDCANCEL as usize as _,
                instance,
                ptr::null_mut(),
            );
            if [guard.label, guard.approve, guard.deny]
                .iter()
                .any(|handle| handle.is_null())
            {
                return Err(io::Error::last_os_error());
            }
            ShowWindow(window, SW_SHOWNOACTIVATE);
            Ok(guard)
        }
    }

    fn pair_prompt(&self, prompt: PairPrompt) {
        PAIR_REPLY.store(0, Ordering::Release);
        let message = wide(&format!(
            "Allow {} to pair?\r\nPeer fingerprint: {}\r\nThis PC: {}",
            prompt.peer_name, prompt.peer_fingerprint, prompt.local_fingerprint
        ));
        unsafe {
            SetWindowTextW(self.label, message.as_ptr());
            ShowWindow(self.approve, SW_SHOW);
            ShowWindow(self.deny, SW_SHOW);
            ShowWindow(self.handle, SW_RESTORE);
            FlashWindow(self.handle, 1);
        }
    }

    fn close_prompt(&self) {
        PAIR_REPLY.store(0, Ordering::Release);
        unsafe {
            ShowWindow(self.approve, SW_HIDE);
            ShowWindow(self.deny, SW_HIDE);
            SetWindowTextW(
                self.label,
                windows_sys::w!("KeyArc receiver · Waiting for a pairing request"),
            );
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
            if !self.desktop_hook.is_null() {
                UnhookWinEvent(self.desktop_hook);
            }
            WTSUnRegisterSessionNotification(self.handle);
            if IsWindow(self.handle) != 0 {
                DestroyWindow(self.handle);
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

fn receiver_status(engine: &Engine) -> Value {
    let state = engine.snapshot();
    let mut status = serde_json::to_value(&state).unwrap_or_else(|_| json!({}));
    status["role"] = json!("receiver");
    status["owner"] = json!("local");
    status["displayGeneration"] = json!(state.screen_generation);
    status["topologyReady"] = json!(state.local_ready);
    status["activeDeviceId"] = match state.input {
        keyarc_core::session::InputMode::Receiving { peer, .. } => json!(peer),
        _ => Value::Null,
    };
    status
}

fn peer_target(
    engine: &Engine,
    config: &Config,
    target: &str,
) -> Result<(Option<String>, Option<String>), u8> {
    let peers = engine.peers();
    let candidates = engine.candidates();
    let alias = config
        .devices
        .iter()
        .find(|(_, device)| device.alias == target)
        .map(|(id, _)| *id);
    let matches: BTreeSet<_> = peers
        .iter()
        .filter(|(id, peer)| id.to_string() == target || peer.display_name == target)
        .map(|(id, _)| *id)
        .chain(
            candidates
                .iter()
                .filter(|candidate| candidate.id.to_string() == target || candidate.name == target)
                .map(|candidate| candidate.id),
        )
        .collect();
    if alias.is_none() && matches.len() > 1 {
        return Err(2);
    }
    let id = alias.or_else(|| matches.first().copied());
    let endpoint = id
        .and_then(|id| config.devices.get(&id))
        .and_then(|device| device.manual_endpoints.first())
        .cloned()
        .or_else(|| {
            id.and_then(|id| candidates.iter().find(|candidate| candidate.id == id))
                .and_then(|candidate| candidate.addresses.first())
                .map(ToString::to_string)
        })
        .or_else(|| id.is_none().then(|| target.to_owned()));
    Ok((id.map(|id| id.to_string()), endpoint))
}

fn registry_text(root: HKEY, path: &str, key: &str) -> Option<String> {
    let mut buffer = [0u16; 4096];
    let mut count = size_of_val(&buffer) as u32;
    let status = unsafe {
        RegGetValueW(
            root,
            wide(path).as_ptr(),
            wide(key).as_ptr(),
            RRF_RT_REG_SZ,
            ptr::null_mut(),
            buffer.as_mut_ptr().cast(),
            &mut count,
        )
    };
    (status == ERROR_SUCCESS).then(|| {
        let len = buffer
            .iter()
            .position(|ch| *ch == 0)
            .unwrap_or(buffer.len());
        String::from_utf16_lossy(&buffer[..len])
    })
}

fn evergreen_version() -> Option<String> {
    const CLIENT: &str = r"Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";
    [
        (
            HKEY_LOCAL_MACHINE,
            format!(r"SOFTWARE\WOW6432Node\{CLIENT}"),
        ),
        (HKEY_CURRENT_USER, format!(r"Software\{CLIENT}")),
    ]
    .iter()
    .find_map(|(root, path)| {
        registry_text(*root, path, "pv")
            .filter(|version| !version.is_empty() && version != "0.0.0.0")
    })
}

fn start_request(
    engine: &mut Engine,
    config: &Config,
    request: &Request,
    sequence: u64,
    now: Instant,
) -> Option<Value> {
    let target = request.args.target.as_deref().unwrap_or("");
    let response = |code, data| Some(request.response(code, data));
    let action = match request.cmd.as_str() {
        "status" => return response(0, receiver_status(engine)),
        "devices" => {
            return response(
                0,
                json!({
                    "trusted": engine.peers(), "discovered": engine.candidates(),
                    "aliases": config.devices, "onlineDeviceId": engine.snapshot().peer_id,
                }),
            );
        }
        "doctor" => {
            return response(
                0,
                json!({"checks": {
                    "capture": "receiverOnly", "interactive": INTERACTIVE.load(Ordering::Acquire),
                    "defaultDesktop": default_input_desktop(), "injectionReady": engine.snapshot().local_ready,
                    "listener": engine.listening(), "discovery": !engine.snapshot().discovery_error,
                    "tlsPins": if engine.snapshot().trust_error {"invalid"} else {"available"},
                    "firewall": "unknown", "webView2": evergreen_version(),
                    "loginItem": registry_text(HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Run", "KeyArc").is_some(),
                }}),
            );
        }
        "switch" if target != "local" => return response(7, json!({})),
        "switch" | "return" => Command::Return,
        "enable" => Command::SetEnabled(true),
        "disable" => Command::SetEnabled(false),
        "pair" => {
            if !engine.snapshot().enabled || !INTERACTIVE.load(Ordering::Acquire) {
                return response(7, json!({}));
            }
            match peer_target(engine, config, target) {
                Ok((id, Some(endpoint))) => match Endpoint::parse(&endpoint, config.listen_port) {
                    Ok(endpoint) => Command::Pair {
                        endpoint,
                        expected: id.and_then(|id| id.parse().ok()),
                    },
                    Err(_) => return response(2, json!({})),
                },
                Ok((id, None)) => {
                    let trusted = id
                        .is_some_and(|id| engine.peers().keys().any(|peer| peer.to_string() == id));
                    return response(if trusted { 0 } else { 5 }, json!({}));
                }
                Err(code) => return response(code, json!({})),
            }
        }
        _ => return response(2, json!({})),
    };
    engine.command(sequence, action, now);
    None
}

pub fn run() -> io::Result<()> {
    let principal = Principal::current()?;
    let logon = logon_key()?;
    let _instance = single_instance(&logon)?;
    let control = Server::start(principal)?;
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
    let edge_settings = config.edge.clone();
    let mut engine = Engine::new(
        config.clone(),
        identity,
        TrustStore::new(directory.join("trust.json")),
        Some(config_path),
        None,
    )?;
    SESSION_AVAILABLE.store(session_active(), Ordering::Release);
    publish_interactive();
    if !INTERACTIVE.load(Ordering::Acquire) {
        engine.command(0, Command::Suspend, Instant::now());
    }
    let window = Window::create()?;
    let (jobs, work) = sync_channel(32);
    let (results, events) = sync_channel(64);
    let injector = thread::Builder::new()
        .name("KeyArc SendInput".into())
        .spawn(move || injector_thread(logon, preferred, edge_settings, work, results))?;
    let mut dialog = None;
    let mut serial = 0u64;
    let mut pending = BTreeMap::<u64, Job>::new();
    let mut recent = BTreeMap::<String, (Request, Value, Instant)>::new();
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
                Ok(InjectionEvent::EdgeReturn(ticket, edge, position)) => {
                    let state = engine.snapshot();
                    if state.generation == ticket.generation
                        && matches!(state.input, keyarc_core::session::InputMode::Receiving { epoch, .. } if epoch == ticket.epoch)
                    {
                        engine.edge_return(edge, position, now);
                    }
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
        let decision = PAIR_REPLY.swap(0, Ordering::AcqRel);
        if decision != 0
            && let Some(id) = dialog.take()
        {
            window.close_prompt();
            engine.command(
                0,
                Command::Approve {
                    id,
                    allow: decision == IDOK
                        && INTERACTIVE.load(Ordering::Acquire)
                        && default_input_desktop(),
                },
                now,
            );
        }
        recent.retain(|_, (_, _, expiry)| now < *expiry);
        let cancelled: Vec<_> = pending
            .iter()
            .filter(|(_, job)| now >= job.deadline || !job.live.load(Ordering::Acquire))
            .map(|(id, _)| *id)
            .collect();
        for id in cancelled {
            if let Some(job) = pending.remove(&id) {
                engine.command(0, Command::Cancel(id), now);
                let _ = job.reply.try_send(job.request.response(6, json!({})));
            }
        }
        if shutdown.is_none() {
            while let Ok(job) = control.requests.try_recv() {
                if now >= job.deadline || !job.live.load(Ordering::Acquire) {
                    continue;
                }
                if let Some((request, reply, _)) = recent.get(&job.request.id) {
                    let response = if request == &job.request {
                        reply.clone()
                    } else {
                        job.request.response(2, json!({}))
                    };
                    let _ = job.reply.try_send(response);
                    continue;
                }
                serial = serial.wrapping_add(1);
                if let Some(response) =
                    start_request(&mut engine, &config, &job.request, serial, now)
                {
                    let _ = job.reply.try_send(response);
                } else {
                    pending.insert(serial, job);
                }
            }
        }
        engine.tick(now);
        while let Some(event) = engine.pop_event() {
            match event {
                Event::Platform { ticket, action } => {
                    if jobs.try_send((ticket, action)).is_err() {
                        engine.platform_result(PlatformResult { ticket, ok: false }, now);
                    }
                }
                Event::PairPrompt(prompt)
                    if prompt.incoming && dialog.is_none() && shutdown.is_none() =>
                {
                    dialog = Some(prompt.id);
                    window.pair_prompt(prompt);
                }
                Event::PairClosed(id) if dialog == Some(id) => {
                    dialog = None;
                    window.close_prompt();
                }
                Event::Complete { request, outcome } => {
                    if let Some(job) = pending.remove(&request) {
                        let data = if matches!(
                            job.request.cmd.as_str(),
                            "return" | "switch" | "disable"
                        ) {
                            let pending = engine.snapshot().release_pending;
                            json!({"localInputRestored": true, "remoteRelease": if pending {"pending"} else {"n/a"}})
                        } else {
                            json!({})
                        };
                        let pin_changed = outcome == keyarc_core::session::Outcome::PinChanged;
                        let mut value = job.request.response(outcome_exit(outcome), data);
                        if pin_changed {
                            value["error"]["code"] = json!("PIN_CHANGED");
                            value["error"]["message"] = json!(
                                "The device certificate no longer matches its saved fingerprint"
                            );
                        }
                        if recent.len() < 64 {
                            recent.insert(
                                job.request.id.clone(),
                                (job.request, value.clone(), now + Duration::from_secs(5)),
                            );
                        }
                        let _ = job.reply.try_send(value);
                    }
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
