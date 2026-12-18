use crate::{
    editor::Editor,
    login,
    pipe::{Job, Principal, Server},
    tray,
};
use keyarc_core::{
    config::{Config, Role},
    discovery::Endpoint,
    identity::{Identity, TrustStore},
    input::hid_to_windows,
    session::{Command, Engine, Event, PairPrompt, PlatformAction, PlatformResult, Ticket},
};
use keyarc_windows::injector::{
    Backend, Geometry, Injector, Journal, Packet, Press, Rect, SendGuard,
};
use keyarc_windows::ipc::{Request, outcome_exit};
use keyarc_windows::local::Bindings;
use keyarc_windows::ui::{self, TrayTarget};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{self, Write},
    path::Path,
    ptr,
    sync::{
        Arc, Mutex,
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

use crate::capture::{Capture, Record};
use keyarc_windows::capture_model::{self, KVM_INJECTED, Monitor, Seam};
const TICK: Duration = Duration::from_millis(5);
static INTERACTIVE: AtomicBool = AtomicBool::new(true);
static SESSION_AVAILABLE: AtomicBool = AtomicBool::new(true);
static POWER_AVAILABLE: AtomicBool = AtomicBool::new(true);
static TRAY_COMMAND: AtomicU32 = AtomicU32::new(0);
static TASKBAR_CREATED: AtomicU32 = AtomicU32::new(0);
const SHOW_TRAY_MENU: u32 = 300;
static EMERGENCY_RETURN: AtomicBool = AtomicBool::new(false);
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

#[derive(Clone, PartialEq, Eq)]
struct ReceiveSettings {
    preferred: Option<String>,
    edge: keyarc_core::config::EdgeSettings,
}

impl ReceiveSettings {
    fn from_config(config: &Config) -> Self {
        Self {
            preferred: config.preferred_receive_display_id.clone(),
            edge: config.edge.clone(),
        }
    }
}

struct Win32Backend {
    authorized: u64,
    overlay: crate::desktop::Overlay,
    settings: Arc<Mutex<ReceiveSettings>>,
}

impl Win32Backend {
    fn receive_monitor(&self) -> Option<(u16, HMONITOR, Monitor)> {
        let monitors = crate::capture::monitors();
        let count = u16::try_from(monitors.len()).ok()?;
        let primary = unsafe { MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY) };
        let preference = self.settings.lock().ok()?.preferred.clone();
        let primary_id = monitors
            .iter()
            .find(|(_, handle, _)| *handle == primary)?
            .0
            .as_str();
        let ids: Vec<_> = monitors
            .iter()
            .map(|(id, handle, monitor)| (id.clone(), (*handle, *monitor)))
            .collect();
        let legacy_index = preference
            .as_ref()
            .filter(|name| name.starts_with(r"\\.\DISPLAY"))
            .and_then(|name| {
                monitors.iter().position(|(_, handle, _)| {
                    let mut info = MONITORINFOEXW::default();
                    info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
                    let available = unsafe { GetMonitorInfoW(*handle, &mut info.monitorInfo) } != 0;
                    let end = info
                        .szDevice
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(info.szDevice.len());
                    available && String::from_utf16_lossy(&info.szDevice[..end]) == *name
                })
            });
        let selected = legacy_index
            .or_else(|| capture_model::selected_monitor(&ids, preference.as_deref(), primary_id))?;
        let (_, handle, monitor) = &monitors[selected];
        Some((count, *handle, *monitor))
    }
}

impl Backend for Win32Backend {
    fn handoffs(&self) -> &keyarc_windows::injector::Handoffs {
        &crate::capture::HANDOFFS
    }

    fn desktop_available(&self) -> bool {
        INTERACTIVE.load(Ordering::Acquire) && default_input_desktop()
    }

    fn geometry(&self) -> Option<Geometry> {
        let (_, monitor, _) = self.receive_monitor()?;
        unsafe {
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
            Press::Key(usage) if usage >= 256 => u32::from(usage - 256),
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

    fn reserved(&self, key: u16, modifiers: u8, masked: u8) -> bool {
        crate::capture::reserved(key, modifiers, masked)
    }

    fn gesture_context(&self, bindings: &Bindings) -> Option<(usize, u32)> {
        let front = unsafe { GetForegroundWindow() };
        if front.is_null()
            || (!bindings.excluded.is_empty()
                && crate::desktop::process(front).is_none_or(|path| bindings.excluded(&path)))
        {
            return None;
        }
        let (x, y) = self.cursor()?;
        let mut dpi = 96;
        let mut y_dpi = 96;
        unsafe {
            let monitor = MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST);
            if windows_sys::Win32::UI::HiDpi::GetDpiForMonitor(monitor, 0, &mut dpi, &mut y_dpi) < 0
            {
                dpi = 96;
            }
        }
        Some((front as usize, dpi))
    }

    fn overlay(&mut self, points: &[(i32, i32)], label: &str, dpi: u32) {
        self.overlay.paint(points, label, None, dpi);
    }

    fn authorize(&mut self, generation: u64) {
        self.authorized = generation;
    }

    fn send_tagged(&mut self, packet: Packet, local: bool, guard: SendGuard) -> bool {
        let tag = if local {
            capture_model::LOCAL_SYNTHETIC
        } else {
            KVM_INJECTED
        };
        let mouse = |flags: u32, x: i32, y: i32, data: u32| -> INPUT {
            INPUT {
                r#type: INPUT_MOUSE,
                Anonymous: INPUT_0 {
                    mi: MOUSEINPUT {
                        dx: x,
                        dy: y,
                        mouseData: data,
                        dwFlags: flags,
                        time: 0,
                        dwExtraInfo: tag,
                    },
                },
            }
        };
        let event = match packet {
            Packet::Media { vk, up } => INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: vk,
                        dwExtraInfo: tag,
                        dwFlags: if up { KEYEVENTF_KEYUP } else { 0 },
                        ..Default::default()
                    },
                },
            },
            Packet::Key { scan, up } => INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: 0,
                        wScan: u16::from(scan.make),
                        time: 0,
                        dwExtraInfo: tag,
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
        // A physical takeover can happen between the modifier and primary packets.
        if self.authorized != 0 && !crate::capture::receiving(self.authorized) {
            return false;
        }
        // Hooks cannot be locked across SendInput. Keep this final check adjacent.
        guard.submit(self.handoffs(), || unsafe {
            SendInput(1, &event, size_of::<INPUT>() as i32) == 1
        })
    }
}

struct ReturnCue {
    point: (i32, i32),
    edge: (u8, f32),
    dpi: u32,
}
enum InjectionEvent {
    Ready {
        ready: bool,
        generation: u32,
        screen: Option<keyarc_core::wire::ScreenInfo>,
    },
    Feedback(Ticket, Option<ReturnCue>),
    EdgeReturn(Ticket, u8, u16),
}

fn injector_thread(
    logon: String,
    settings: Arc<Mutex<ReceiveSettings>>,
    jobs: mpsc::Receiver<(Ticket, PlatformAction, Arc<Bindings>)>,
    results: mpsc::SyncSender<InjectionEvent>,
    ack: mpsc::SyncSender<PlatformResult>,
    reprobe: Arc<AtomicBool>,
) -> io::Result<()> {
    let backend = Win32Backend {
        authorized: 0,
        overlay: crate::desktop::Overlay::default(),
        settings: settings.clone(),
    };
    let mut active_edge = settings
        .lock()
        .map_err(|_| io::Error::other("receive settings unavailable"))?
        .edge
        .clone();
    let mut injector = Injector::new(backend, SessionJournal::open(&logon)?)?;
    let mut receiver_generation = 0;
    let mut lease = keyarc_windows::injector::ReceiverLease::default();
    let mut screen = None;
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
            active_edge = settings
                .lock()
                .map_err(|_| io::Error::other("receive settings unavailable"))?
                .edge
                .clone();
            next_sample = now;
            recovering = true;
            generation = generation.wrapping_add(1);
            let _ = results.try_send(InjectionEvent::Ready {
                ready: false,
                generation,
                screen: None,
            });
        }
        // Re-check the actual input desktop and settle any uncertain presses
        // on the injection thread. A cached Ready is not a recovery signal.
        if reprobe.swap(false, Ordering::AcqRel) {
            recovering = true;
            last_report = None;
            next_sample = now;
        }
        if now >= next_sample {
            next_sample = now + Duration::from_millis(50);
            let geometry = injector.ready_geometry();
            let monitor = injector.backend().receive_monitor();
            if previous_geometry != geometry || screen != monitor {
                recovering = true;
                generation = generation.wrapping_add(1);
                previous_geometry = geometry;
                screen = monitor;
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
                        screen: screen.map(|(count, handle, monitor)| {
                            let mut metadata = monitor.metadata(generation, count);
                            metadata.display_name = display_name(handle).and_then(|mut name| {
                                name.truncate(name.floor_char_boundary(64));
                                name.try_into().ok()
                            });
                            metadata
                        }),
                    })
                    .is_ok()
            {
                last_report = Some(state);
            }
        }
        if receiver_generation != 0 && !crate::capture::receiving(receiver_generation) {
            receiver_generation = 0;
            if !injector.clear_all() {
                recovering = true;
                last_report = None;
            }
        }
        match jobs.recv_timeout(TICK) {
            Ok((ticket, action, bindings)) => {
                let active = crate::capture::receiving(ticket.generation);
                if !lease.accept(ticket, &action, active) {
                    // A revoked queue item must not touch a newer lease or its journal.
                    // A physical yield is not an injection failure; the session will revoke it.
                    let ok = matches!(action, PlatformAction::Inject(_))
                        && crate::capture::yielded(ticket.generation);
                    if ack.send(PlatformResult { ticket, ok }).is_err() {
                        break;
                    }
                    continue;
                }
                let injecting = matches!(action, PlatformAction::Inject(_));
                if injecting {
                    receiver_generation = ticket.generation;
                    injector.authorize(receiver_generation);
                }
                injector.set_bindings(bindings);
                let (ok, edge) = if DISPLAY_EPOCH.load(Ordering::Acquire) != display_epoch
                    || (recovering && !matches!(action, PlatformAction::Release(_)))
                {
                    (false, None)
                } else {
                    injector.apply_with_edge(
                        action.clone(),
                        generation,
                        now.duration_since(started).as_millis() as u64,
                        &active_edge,
                    )
                };
                injector.authorize(0);
                if !ok && (injecting || matches!(action, PlatformAction::Release(_))) {
                    recovering = true;
                    last_report = None;
                    let _ = injector.clear_all();
                }
                let cue = if ok
                    && edge.is_none()
                    && matches!(
                        action,
                        PlatformAction::Inject(keyarc_core::wire::Input::Move { .. })
                    ) {
                    injector.return_cue(&active_edge).and_then(|edge| {
                        Some(ReturnCue {
                            edge,
                            point: injector.backend().cursor()?,
                            dpi: screen?.2.dpi,
                        })
                    })
                } else {
                    None
                };
                if ack.send(PlatformResult { ticket, ok }).is_err() {
                    break;
                }
                let _ = results.try_send(InjectionEvent::Feedback(ticket, cue));
                if let Some((edge, position)) = edge
                    && results
                        .send(InjectionEvent::EdgeReturn(ticket, edge, position))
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

static TRAY_REFRESH: AtomicBool = AtomicBool::new(false);
unsafe extern "system" fn session_proc(
    window: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match message {
        WM_INPUT => {
            if let Some(raw) = crate::capture::read_raw(lparam) {
                crate::capture::observe_raw(&raw);
            }
            unsafe { DefWindowProcW(window, message, wparam, lparam) }
        }
        WM_HOTKEY
            if Capture::emergency_message(wparam)
                || wparam as i32 == crate::capture::RECEIVER_EMERGENCY_ID =>
        {
            // Also reject tagged messages where the OS preserved that metadata.
            // Untagged physical emergency hotkeys must remain available as a fallback.
            if !capture_model::synthetic(unsafe { GetMessageExtraInfo() } as usize) {
                EMERGENCY_RETURN.store(true, Ordering::Release);
            }
            0
        }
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
        WM_CLOSE => 0,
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

unsafe extern "system" fn window_proc(
    window: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if message != 0 && message == TASKBAR_CREATED.load(Ordering::Acquire) {
        tray::add(window);
        TRAY_REFRESH.store(true, Ordering::Release);
        return 0;
    }
    match message {
        tray::MESSAGE => {
            if lparam as u32 == WM_RBUTTONUP {
                TRAY_COMMAND.store(SHOW_TRAY_MENU, Ordering::Release);
            }
            if lparam as u32 == WM_LBUTTONDBLCLK {
                TRAY_COMMAND.store(tray::SETTINGS, Ordering::Release);
            }
            0
        }
        WM_CLOSE => {
            PAIR_REPLY.store(IDCANCEL, Ordering::Release);
            unsafe {
                ShowWindow(window, SW_HIDE);
            }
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
    fn create(background: bool) -> io::Result<Self> {
        unsafe {
            let class = if background {
                windows_sys::w!("KeyArc.Session")
            } else {
                windows_sys::w!("KeyArc.Receiver")
            };
            let instance = GetModuleHandleW(ptr::null());
            let spec = WNDCLASSW {
                lpfnWndProc: if background {
                    Some(session_proc)
                } else {
                    Some(window_proc)
                },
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
                windows_sys::w!("KeyArc"),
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
            if background {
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
                return Ok(guard);
            }
            // A wrapping read-only edit keeps long names, IPv6 addresses and
            // both verification codes accessible without interpreting '&'.
            guard.label = CreateWindowExW(
                0,
                windows_sys::w!("EDIT"),
                ptr::null(),
                WS_CHILD
                    | WS_VISIBLE
                    | WS_VSCROLL
                    | (ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL) as u32,
                0,
                0,
                0,
                0,
                window,
                ptr::null_mut(),
                instance,
                ptr::null_mut(),
            );
            guard.approve = CreateWindowExW(
                0,
                windows_sys::w!("BUTTON"),
                ptr::null(),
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
                ptr::null(),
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
            TASKBAR_CREATED.store(
                RegisterWindowMessageW(windows_sys::w!("TaskbarCreated")),
                Ordering::Release,
            );
            tray::add(window);
            Ok(guard)
        }
    }

    fn pair_prompt(&self, prompt: &PairPrompt, chinese: bool) {
        PAIR_REPLY.store(0, Ordering::Release);
        let text = ui::pair_text(prompt, chinese);
        unsafe {
            SetWindowTextW(self.handle, wide(text.title).as_ptr());
            SetWindowTextW(self.label, wide(&text.message).as_ptr());
            if IsIconic(self.handle) != 0 {
                ShowWindow(self.handle, SW_RESTORE);
            }
            let dpi = windows_sys::Win32::UI::HiDpi::GetDpiForWindow(self.handle).max(96);
            let px = |dip: i32| (dip * dpi as i32 + 48) / 96;
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            let monitor = MonitorFromWindow(self.handle, MONITOR_DEFAULTTONEAREST);
            let flags = SWP_NOZORDER | SWP_NOACTIVATE;
            if GetMonitorInfoW(monitor, &mut info) != 0 {
                let work = info.rcWork;
                let w = work.right - work.left;
                let h = work.bottom - work.top;
                let width = px(620).min(w);
                let height = px(320).min(h);
                SetWindowPos(
                    self.handle,
                    ptr::null_mut(),
                    work.left + (w - width) / 2,
                    work.top + (h - height) / 2,
                    width,
                    height,
                    flags,
                );
            }
            let mut client = RECT::default();
            GetClientRect(self.handle, &mut client);
            let edge = px(12);
            let y = client.bottom - edge - px(32);
            SetWindowPos(
                self.label,
                ptr::null_mut(),
                edge,
                edge,
                client.right - edge * 2,
                y - edge * 2,
                flags,
            );
            for (button, label, x) in [
                (self.approve, text.allow, edge),
                (self.deny, text.deny, edge + px(110)),
            ] {
                SetWindowTextW(button, wide(label).as_ptr());
                SetWindowPos(
                    button,
                    ptr::null_mut(),
                    x,
                    y,
                    px(100),
                    px(32),
                    flags | SWP_SHOWWINDOW,
                );
            }
            ShowWindow(self.handle, SW_RESTORE);
            FlashWindow(self.handle, 1);
        }
    }

    fn close_prompt(&self) {
        PAIR_REPLY.store(0, Ordering::Release);
        unsafe {
            ShowWindow(self.handle, SW_HIDE);
            ShowWindow(self.approve, SW_HIDE);
            ShowWindow(self.deny, SW_HIDE);
            SetWindowTextW(self.label, windows_sys::w!(""));
        }
    }

    fn pump(&self) -> bool {
        unsafe {
            let mut message = MSG::default();
            // Bound each drain so a continuous raw-input stream cannot starve TLS.
            for _ in 0..256 {
                if PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) == 0 {
                    break;
                }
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
            if self.label.is_null() {
                WTSUnRegisterSessionNotification(self.handle);
            } else {
                tray::remove(self.handle);
            }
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

fn display_name(handle: HMONITOR) -> Option<String> {
    use windows_sys::Win32::Devices::Display::*;
    fn text(buffer: &[u16]) -> String {
        let end = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
        String::from_utf16_lossy(&buffer[..end]).trim().to_owned()
    }
    let mut info = MONITORINFOEXW::default();
    info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
    unsafe {
        if GetMonitorInfoW(handle, &mut info.monitorInfo) == 0 {
            return None;
        }
        let (mut paths, mut modes) = (0, 0);
        if GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut paths, &mut modes) == 0
            && (1..=512).contains(&paths)
            && modes <= 2048
        {
            let mut links = vec![DISPLAYCONFIG_PATH_INFO::default(); paths as usize];
            let mut data = vec![DISPLAYCONFIG_MODE_INFO::default(); modes as usize];
            if QueryDisplayConfig(
                QDC_ONLY_ACTIVE_PATHS,
                &mut paths,
                links.as_mut_ptr(),
                &mut modes,
                data.as_mut_ptr(),
                std::ptr::null_mut(),
            ) == 0
            {
                for path in links.iter().take(paths as usize) {
                    let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME {
                        header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                            r#type: DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME,
                            size: size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32,
                            adapterId: path.sourceInfo.adapterId,
                            id: path.sourceInfo.id,
                        },
                        ..Default::default()
                    };
                    if DisplayConfigGetDeviceInfo(&mut source.header) != 0
                        || !text(&source.viewGdiDeviceName)
                            .eq_ignore_ascii_case(&text(&info.szDevice))
                    {
                        continue;
                    }
                    let mut target = DISPLAYCONFIG_TARGET_DEVICE_NAME {
                        header: DISPLAYCONFIG_DEVICE_INFO_HEADER {
                            r#type: DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME,
                            size: size_of::<DISPLAYCONFIG_TARGET_DEVICE_NAME>() as u32,
                            adapterId: path.targetInfo.adapterId,
                            id: path.targetInfo.id,
                        },
                        ..Default::default()
                    };
                    if DisplayConfigGetDeviceInfo(&mut target.header) == 0 {
                        let name = text(&target.monitorFriendlyDeviceName);
                        if !name.is_empty() {
                            return Some(name);
                        }
                    }
                }
            }
        }
        let mut device = DISPLAY_DEVICEW {
            cb: size_of::<DISPLAY_DEVICEW>() as u32,
            ..Default::default()
        };
        if EnumDisplayDevicesW(info.szDevice.as_ptr(), 0, &mut device, 0) != 0 {
            let name = text(&device.DeviceString);
            if !name.is_empty() {
                return Some(name);
            }
        }
    }
    None
}

fn local_displays() -> Vec<Value> {
    let monitors = crate::capture::monitors();
    let primary = unsafe { MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY) };
    let primary_index = monitors
        .iter()
        .position(|(_, handle, _)| *handle == primary)
        .unwrap_or(0);
    let physical: Vec<_> = monitors.iter().map(|(_, _, monitor)| *monitor).collect();
    let logical = capture_model::logical_rects(&physical, primary_index);
    monitors
        .into_iter()
        .zip(logical)
        .map(|((id, handle, monitor), logical)| {
            let physical = monitor.rect;
            let zoom = monitor.metadata(1, 1).scale_percent;
            json!({
                "id": id, "displayName":display_name(handle), "rect": [logical.x, logical.y, logical.width, logical.height],
                "physicalRect": [physical.x, physical.y, physical.width, physical.height],
                "scalePercent": zoom, "primary": handle == primary,
            })
        })
        .collect()
}

fn receiver_status(engine: &Engine) -> Value {
    let state = engine.snapshot();
    let mut status = serde_json::to_value(&state).unwrap_or_else(|_| json!({}));
    status["role"] = json!(engine.configuration().role);
    status["owner"] = json!(match state.input {
        keyarc_core::session::InputMode::Remote { .. } => "remote",
        keyarc_core::session::InputMode::Transitioning { .. } => "acquiring",
        _ => "local",
    });
    status["displayGeneration"] = json!(state.screen_generation);
    status["topologyReady"] = json!(
        state.local_screen.is_some()
            && (state.local_ready || CAPTURE_READY.load(Ordering::Acquire))
    );
    status["activeDeviceId"] = match state.input {
        keyarc_core::session::InputMode::Receiving { peer, .. }
        | keyarc_core::session::InputMode::Remote { peer, .. } => json!(peer),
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
        "status" => {
            let mut status = receiver_status(engine);
            status["displays"] = json!(local_displays());
            return response(0, status);
        }
        "devices" => {
            return response(
                0,
                json!({
                    "trusted": engine.peers(), "discovered": engine.candidates(),
                    "aliases": config.devices, "onlineDeviceId": engine.snapshot().peer_id, "devices": engine.device_states(),
                }),
            );
        }
        "doctor" => return response(0, json!({"checks": diagnostic_checks(engine)})),
        "switch" if target != "local" => {
            if !config.role.controls() || !CAPTURE_READY.load(Ordering::Acquire) {
                return response(7, json!({}));
            }
            let id = match peer_target(engine, config, target) {
                Ok((Some(id), _)) => Some(id),
                Ok(_) => None,
                Err(code) => return response(code, json!({})),
            };
            let Some(target) = id else {
                return response(5, json!({}));
            };
            let Some(command) = ui::switch_command(engine, &target) else {
                return response(4, json!({}));
            };
            command
        }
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
                    let peer = id
                        .and_then(|id| id.parse().ok())
                        .and_then(|id| engine.peers().get(&id));
                    return response(
                        match peer {
                            Some(peer) if peer.enabled => 0,
                            Some(_) => 4,
                            None => 5,
                        },
                        json!({}),
                    );
                }
                Err(code) => return response(code, json!({})),
            }
        }
        _ => return response(2, json!({})),
    };
    engine.command(sequence, action, now);
    None
}

// COM and all visible HWNDs stay on the main thread. Never send handles or
// wait for completion across the two message loops.
enum DisplayJob {
    Open,
    Post(u64, Value),
    Prompt(PairPrompt, bool),
    Dismiss,
    Copy(String),
    Tray(bool, String),
    Error(&'static str),
    Browse(std::path::PathBuf),
}
enum UiEvent {
    View(Option<u64>, bool),
    Request(u64, keyarc_windows::ui::Request),
    Decision(String, i32),
}

struct ViewPort {
    tx: mpsc::SyncSender<DisplayJob>,
    rx: mpsc::Receiver<UiEvent>,
    navigation: Option<u64>,
    focused: bool,
    stop: Arc<AtomicBool>,
}

impl ViewPort {
    fn send(&self, job: DisplayJob) -> bool {
        self.tx.try_send(job).is_ok()
    }
    fn post(&self, data: &Value) -> bool {
        self.navigation
            .is_some_and(|n| self.send(DisplayJob::Post(n, data.clone())))
    }
}

fn desktop_loop(
    window: Window,
    directory: &Path,
    jobs: mpsc::Receiver<DisplayJob>,
    events: mpsc::SyncSender<UiEvent>,
    stop: Arc<AtomicBool>,
    worker: &thread::JoinHandle<io::Result<()>>,
) {
    let sharing = device_sharing();
    let mut editor: Option<Editor> = None;
    let mut generation = 0u64;
    let mut last = (None, false);
    let mut previous_navigation = None;
    let mut prompt = None;
    let mut tray_visible = true;
    while !worker.is_finished() && window.pump() {
        if editor.as_ref().is_some_and(|e| !e.alive()) {
            editor = None;
        } else if editor.as_ref().is_some_and(Editor::failed) {
            editor = None;
            show_runtime_help(window.handle);
        }
        let current = editor
            .as_ref()
            .filter(|e| e.visible())
            .and_then(Editor::navigation);
        if previous_navigation != current {
            previous_navigation = current;
            generation = generation.wrapping_add(1);
        }
        let navigation = current.map(|_| generation);
        let view = (navigation, editor.as_ref().is_some_and(Editor::focused));
        if view != last && events.try_send(UiEvent::View(view.0, view.1)).is_ok() {
            last = view;
        }
        if let Some(e) = &editor
            && let Some(n) = navigation
            && view == last
        {
            for _ in 0..16 {
                let Some(request) = e.pop() else { break };
                if request.action == "listRunningApps" {
                    e.post(&request.reply(Ok(crate::desktop::apps())));
                } else if let Err(mpsc::TrySendError::Full(UiEvent::Request(_, request))) =
                    events.try_send(UiEvent::Request(n, request))
                {
                    e.post(&request.reply(Err("设备忙碌，请稍后重试")));
                }
            }
        }
        let reply = PAIR_REPLY.swap(0, Ordering::AcqRel);
        if reply != 0
            && let Some(id) = prompt.take()
        {
            window.close_prompt();
            let _ = events.try_send(UiEvent::Decision(id, reply));
        }
        for job in jobs.try_iter().take(32) {
            match job {
                DisplayJob::Open => {
                    if let Some(e) = &editor {
                        e.focus();
                    } else {
                        match Editor::open(&directory.join("WebView2")) {
                            Ok(e) => editor = Some(e),
                            Err(_) => show_runtime_help(window.handle),
                        }
                    }
                }
                DisplayJob::Post(n, value) => {
                    if let Some(e) = &editor
                        && navigation == Some(n)
                        && !e.post(&value)
                    {
                        previous_navigation = None; // retry snapshot on the next navigation generation
                    }
                }
                DisplayJob::Prompt(p, chinese) => {
                    prompt = Some(p.id.to_string());
                    window.pair_prompt(&p, chinese);
                }
                DisplayJob::Dismiss => {
                    prompt = None;
                    window.close_prompt();
                }
                DisplayJob::Copy(data) => {
                    tray::copy(window.handle, &data);
                }
                DisplayJob::Error(message) => show_error(message),
                DisplayJob::Browse(path) => {
                    tray::open(window.handle, path.as_os_str());
                }
                DisplayJob::Tray(visible, text) => {
                    if visible {
                        if !tray_visible {
                            tray::add(window.handle);
                        }
                        tray::status(window.handle, &text);
                    } else {
                        tray::remove(window.handle);
                    }
                    tray_visible = visible;
                }
            }
        }
        // Reopening cancels the old close before a late script reply can
        // destroy the window. Process/session shutdown never waits for this.
        if sharing && editor.as_ref().is_some_and(Editor::close_ready) {
            editor = None;
        }
        thread::sleep(TICK);
    }
    stop.store(true, Ordering::Release);
}

pub fn device_sharing() -> bool {
    SettingsUi::build_info()["deviceSharing"]
        .as_bool()
        .unwrap_or(false)
}

struct SettingsUi {
    local: keyarc_windows::local::Store,
    folder: Option<std::sync::mpsc::Receiver<Option<std::path::PathBuf>>>,
    recording_until: Option<Instant>,
    port: ViewPort,
    decision: Option<(String, i32)>,
    page: String,
    language: String,
    serial: u64,
    state_delivery: keyarc_windows::ui::StateDelivery,
    pending: BTreeMap<u64, (keyarc_windows::ui::Request, Instant)>,
    updates: crate::update_win::Updates,
}

impl SettingsUi {
    fn new(directory: &Path, port: ViewPort) -> Self {
        Self {
            local: keyarc_windows::local::Store::open(directory),
            folder: None,
            port,
            decision: None,
            recording_until: None,
            page: "rules".into(),
            language: registry_text(HKEY_CURRENT_USER, r"Software\KeyArc", "Language")
                .filter(|value| matches!(value.as_str(), "en" | "zh-Hans" | "system"))
                .unwrap_or_else(|| "system".into()),
            serial: 0,
            state_delivery: keyarc_windows::ui::StateDelivery::default(),
            pending: BTreeMap::new(),
            updates: crate::update_win::Updates::default(),
        }
    }

    fn chinese(&self) -> bool {
        self.language == "zh-Hans" || self.language == "system" && system_language() == "zh-Hans"
    }

    fn build_info() -> &'static Value {
        static BUILD_INFO: std::sync::LazyLock<Value> = std::sync::LazyLock::new(|| {
            serde_json::from_str(include_str!(concat!(env!("OUT_DIR"), "/build-info.json")))
                .expect("Invalid embedded build information")
        });
        &BUILD_INFO
    }

    fn snapshot(&self, engine: &Engine) -> Value {
        let sharing = device_sharing();
        let build = env!("KEYARC_BUILD");
        let notices = concat!(
            include_str!("../../THIRD-PARTY-NOTICES.txt"),
            "\n",
            include_str!(concat!(env!("OUT_DIR"), "/rust-notices.txt"))
        );
        let mut state = json!({
            "page": self.page,
            "language": if self.language == "system" { system_language() } else { &self.language },
            "languageSelection": self.language,
            "capabilities": {"pages": keyarc_windows::ui::pages(sharing)},
            "settings": {"launchAtLogin": login::status().1},
            "updates": self.updates.status(),
            "about": {"version": env!("KEYARC_VERSION"), "build": build, "buildInfo": Self::build_info(),
                "notices": if self.page == "about" { notices } else { "" }},
            "kvm": {"platform": "windows"}
        });
        if sharing {
            let core = engine.snapshot();
            let status = receiver_status(engine);
            let config = engine.configuration();
            let displays = local_displays();
            let receive_display = displays
                .iter()
                .find(|display| {
                    display["id"].as_str() == config.preferred_receive_display_id.as_deref()
                })
                .or_else(|| displays.iter().find(|display| display["primary"] == true));
            state["kvm"] = json!({
                "configRevision": config.revision, "config": config, "localDevice": config.device_name,
                "role": config.role, "capabilities": ["pair", "receive", "return", "capture"],
                "platform": "windows", "permissionGranted": true, "needsPermission": false,
                "localScreen": core.local_screen, "peerScreen": core.peer_screen,
                "inputMode": status["mode"], "cursorOwner": status["owner"],
                "activeDeviceId": status["activeDeviceId"],
                "transitionPeer": if status["mode"] == "transitioning" { &status["peer"] } else { &Value::Null },
                "phase": core.state, "reason": if INTERACTIVE.load(Ordering::Acquire) && default_input_desktop() { "" } else { "安全桌面或会话已暂停" },
                "onlineDeviceId": core.peer_id, "handoffTarget": core.handoff_target,
                "devices": {"trusted": engine.peers(), "discovered": engine.candidates()}, "deviceStates": core.devices,
                "pendingPair": engine.pending_pair(), "displays": displays,
                "receiveDisplayId": receive_display.map(|display| &display["id"]),
                "topology": {"ready": status["topologyReady"], "generation": core.screen_generation},
                "diagnostics": diagnostic_checks(engine),
            });
        }
        self.local.snapshot(&mut state);
        state["choosingFolder"] = json!(self.folder.is_some());
        state
    }

    fn state(&mut self, engine: &Engine) -> Value {
        self.serial += 1;
        let mut state = self.snapshot(engine);
        state["serial"] = json!(self.serial);
        state
    }

    fn post(&self, data: &Value) {
        self.port.post(data);
    }

    fn send_state(&mut self, engine: &Engine) {
        if self.port.navigation.is_some() {
            let state = self.snapshot(engine);
            self.state_delivery
                .push(self.port.navigation, state, &mut self.serial, |message| {
                    self.port.post(message)
                });
        }
    }

    fn action(
        &mut self,
        request: &keyarc_windows::ui::Request,
        engine: &mut Engine,
        id: u64,
        directory: &Path,
        window: HWND,
        now: Instant,
    ) -> Result<bool, &'static str> {
        if !request.supported(device_sharing()) {
            return Err("当前版本不支持此操作");
        }
        let target = |key: &str| {
            request
                .args
                .get(key)
                .and_then(Value::as_str)
                .ok_or("请求参数无效")
        };
        match request.action.as_str() {
            "state" | "kvm.state" | "kvm.doctor" => {}
            "chooseFolder" => {
                if self.folder.is_none() {
                    let (send, receive) = sync_channel(1);
                    thread::spawn(move || {
                        let _ = send.send(crate::desktop::choose());
                    });
                    self.folder = Some(receive);
                }
            }
            "showConfiguration" => {
                self.port
                    .send(DisplayJob::Browse(self.local.settings.folder.clone()));
            }
            "enable"
            | "pause"
            | "reload"
            | "resetConfiguration"
            | "setMouseGestures"
            | "setGestureOverlay"
            | "setReverseMouseScroll"
            | "setMenuBarVisible"
            | "save"
            | "saveGesture"
            | "delete"
            | "deleteGesture"
            | "moveRule"
            | "setRuleEnabled"
            | "setGestureEnabled"
            | "addExcludedApp"
            | "removeExcludedApp"
            | "importRules"
            | "importGestures" => self
                .local
                .edit(&request.action, &Value::Object(request.args.clone()))?,
            "setShortcutRecording" => {
                let enabled = request.args["enabled"].as_bool().ok_or("请求参数无效")?;
                if enabled
                    && (!self.port.focused
                        || engine.handoff_target().is_some()
                        || engine.release_pending()
                        || engine.input_mode() != keyarc_core::session::InputMode::Local)
                {
                    return Err("设备忙碌，请稍后重试");
                }
                self.recording_until = enabled.then_some(now + Duration::from_secs(35));
            }
            "navigate" => {
                self.page = target("page")?.into();
            }
            "setLanguage" => {
                let selected = match target("language")? {
                    value @ ("en" | "zh-Hans" | "system") => value,
                    _ => return Err("请求参数无效"),
                };
                login::write_language(selected).map_err(|_| "无法保存设置。")?;
                self.language = selected.into();
            }
            "setLoginEnabled" => {
                login::set(request.args["enabled"].as_bool().ok_or("请求参数无效")?)
                    .map_err(|_| "无法设置登录时打开")?
            }
            "kvm.enable" | "kvm.disable" | "kvm.return" | "kvm.switch" | "kvm.pair" => {
                let command = keyarc_windows::ipc::Request {
                    v: 1,
                    id: request.id.clone(),
                    cmd: request.action[4..].to_owned(),
                    args: keyarc_windows::ipc::Args {
                        target: request
                            .args
                            .get("target")
                            .and_then(Value::as_str)
                            .map(ToOwned::to_owned),
                    },
                };
                command.validate().map_err(|_| "请求参数无效")?;
                let config = engine.configuration().clone();
                if let Some(value) = start_request(engine, &config, &command, id, now) {
                    if value["ok"] != true {
                        return Err("设备共享操作失败");
                    }
                } else {
                    return Ok(true);
                }
            }
            "kvm.allow" | "kvm.deny" => {
                let id_arg = target("pairId")?.parse().map_err(|_| "请求参数无效")?;
                if !engine
                    .pending_pair()
                    .is_some_and(|prompt| prompt.id == id_arg)
                    || !INTERACTIVE.load(Ordering::Acquire)
                    || !default_input_desktop()
                {
                    return Err("配对请求已结束");
                }
                engine.command(
                    id,
                    Command::Approve {
                        id: id_arg,
                        allow: request.action == "kvm.allow",
                    },
                    now,
                );
                return Ok(true);
            }
            "kvm.forget" => {
                let target = target("target")?.parse().map_err(|_| "请求参数无效")?;
                engine.command(id, Command::Forget(target), now);
                return Ok(true);
            }
            "kvm.setDeviceEnabled" => {
                engine.command(id, request.device_command().ok_or("请求参数无效")?, now);
                return Ok(true);
            }
            "kvm.saveLayout" => {
                engine.command(id, request.layout_command().ok_or("请求参数无效")?, now);
                return Ok(true);
            }
            "kvm.saveSettings" => {
                let revision = request.args["revision"].as_u64().ok_or("请求参数无效")?;
                let patch = serde_json::from_value(request.args["patch"].clone())
                    .map_err(|_| "请求参数无效")?;
                engine.command(id, Command::SaveSettings { revision, patch }, now);
                return Ok(true);
            }
            "openRepository" | "openReleases" => {
                let suffix = if request.action == "openRepository" {
                    ""
                } else {
                    "/releases"
                };
                self.port.send(DisplayJob::Browse(
                    format!("https://github.com/Anoninz/KeyArc{suffix}").into(),
                ));
            }
            "checkForUpdates" => {
                let preview = Self::build_info()["channel"] != "release";
                if preview && request.args.get("confirmed").and_then(Value::as_bool) != Some(true) {
                    return Err("检查正式版更新？");
                }
                self.updates.check(directory, preview);
            }
            "openUpdatePackage" => self.updates.install(window).map_err(|_| "无法准备更新")?,
            _ => return Err("当前版本不支持此操作"),
        }
        Ok(false)
    }

    fn pump(
        &mut self,
        engine: &mut Engine,
        sequence: &mut u64,
        directory: &Path,
        window: HWND,
        now: Instant,
    ) {
        for _ in 0..16 {
            let request = match self.port.rx.try_recv() {
                Ok(UiEvent::View(n, focused)) => {
                    self.port.navigation = n;
                    self.port.focused = focused;
                    continue;
                }
                Ok(UiEvent::Decision(id, value)) => {
                    self.decision = Some((id, value));
                    continue;
                }
                Ok(UiEvent::Request(n, request)) if self.port.navigation == Some(n) => request,
                Ok(_) => continue,
                Err(_) => break,
            };
            if self.pending.len() >= 16 {
                self.post(&request.reply(Err("设备忙碌，请稍后重试")));
                continue;
            }
            *sequence = sequence.wrapping_add(1);
            let id = *sequence;
            match self.action(&request, engine, id, directory, window, now) {
                Ok(true) => {
                    let seconds = if request.action == "kvm.pair" { 64 } else { 4 };
                    // Publish each toggle to the hook before a queued re-enable
                    // can hide the intervening revocation from the session pump.
                    let toggled = request.action == "kvm.setDeviceEnabled";
                    self.pending
                        .insert(id, (request, now + Duration::from_secs(seconds)));
                    if toggled {
                        break;
                    }
                }
                Ok(false) => {
                    let state = self.state(engine);
                    self.post(&request.reply(Ok(state)));
                }
                Err(error) => self.post(&request.reply(Err(error))),
            }
        }
        let expired: Vec<_> = self
            .pending
            .iter()
            .filter(|(_, (_, deadline))| now >= *deadline)
            .map(|(id, _)| *id)
            .collect();
        for id in expired {
            if let Some((request, _)) = self.pending.remove(&id) {
                engine.command(0, Command::Cancel(id), now);
                self.post(&request.reply(Err("请求已超时")));
            }
        }
    }

    fn complete(
        &mut self,
        id: u64,
        result: keyarc_core::session::Outcome,
        engine: &Engine,
        capture_active: bool,
    ) {
        if let Some((request, _)) = self.pending.remove(&id) {
            use keyarc_core::session::Outcome::*;
            let response = match result {
                Ok if request.action == "kvm.switch"
                    && request.args["target"] != "local"
                    && !capture_active =>
                {
                    request.reply(Err("当前平台或权限不可用"))
                }
                Ok => {
                    let state = self.state(engine);
                    request.reply(std::result::Result::Ok(state))
                }
                PinChanged => request.reply(Err(
                    "设备指纹已变化。确认设备身份后，先忘记旧信任再重新配对。",
                )),
                Invalid => request.reply(Err("设置冲突或配对请求已结束")),
                Unauthorized => request.reply(Err("设备未授权或配对被拒绝")),
                Busy if request.action == "kvm.saveLayout" => {
                    request.reply(Err("排布已在别处更新，请检查后重新保存。"))
                }
                Busy => request.reply(Err("设备离线、忙碌或设置已变化")),
                TimedOut | Cancelled => request.reply(Err("请求已超时")),
                _ => request.reply(Err("设备共享操作失败")),
            };
            self.post(&response);
        }
    }
}

fn computer_name() -> String {
    let mut buffer = [0u16; 256];
    let mut size = buffer.len() as u32;
    let ok = unsafe {
        windows_sys::Win32::System::SystemInformation::GetComputerNameExW(
            windows_sys::Win32::System::SystemInformation::ComputerNameDnsHostname,
            buffer.as_mut_ptr(),
            &mut size,
        )
    };
    if ok != 0 {
        return String::from_utf16_lossy(&buffer[..size as usize]);
    }
    std::env::var("COMPUTERNAME").unwrap_or_else(|_| "Windows".into())
}

fn system_language() -> &'static str {
    if unsafe { windows_sys::Win32::Globalization::GetUserDefaultUILanguage() } & 0x3ff == 4 {
        "zh-Hans"
    } else {
        "en"
    }
}

fn show_runtime_help(_: HWND) {
    // The native help prompt must not block the connection and release loop.
    let _ = thread::Builder::new().name("KeyArc WebView2 help".into()).spawn(|| {
        let body = wide("Install the Microsoft Edge WebView2 Evergreen Runtime to open Settings.\r\n安装 Microsoft Edge WebView2 Evergreen Runtime 后即可打开设置。");
        if unsafe { MessageBoxW(ptr::null_mut(), body.as_ptr(), windows_sys::w!("KeyArc · WebView2"),
                               MB_OKCANCEL | MB_ICONINFORMATION | MB_DEFBUTTON2) } == IDOK {
            tray::open(ptr::null_mut(), std::ffi::OsStr::new("https://developer.microsoft.com/microsoft-edge/webview2/"));
        }
    });
}

fn diagnostic_checks(engine: &Engine) -> Value {
    let config = engine.configuration();
    json!({
        "capture": if config.role.controls() { "controller" } else { "receiverOnly" },
        "captureReady": CAPTURE_READY.load(Ordering::Acquire),
        "emergencyHotkey": EMERGENCY_REGISTERED.load(Ordering::Acquire),
        "interactive": INTERACTIVE.load(Ordering::Acquire),
        "defaultDesktop": default_input_desktop(), "injectionReady": engine.snapshot().local_ready,
        "listener": engine.listening(),
        "discovery": config.enabled && config.discovery.mdns && engine.listening().is_some()
            && !engine.snapshot().discovery_error,
        "tlsPins": if engine.snapshot().trust_error {"invalid"} else {"available"},
        "firewall": "unknown", "webView2": evergreen_version(), "loginItem": login::status().0,
        "updateRecoveryError": crate::update_win::startup_recovery_error(),
    })
}

static CAPTURE_READY: AtomicBool = AtomicBool::new(false);
static EMERGENCY_REGISTERED: AtomicBool = AtomicBool::new(false);

/// A receiver-only process has no low-level hooks, but it still needs a way
/// out of a remote lease. This registers just the global emergency hotkey.
struct ReceiverHotkey {
    window: HWND,
    key: Option<keyarc_core::config::Hotkey>,
    registered: bool,
}

impl Default for ReceiverHotkey {
    fn default() -> Self {
        Self {
            window: ptr::null_mut(),
            key: None,
            registered: false,
        }
    }
}

impl ReceiverHotkey {
    fn sync(&mut self, window: HWND, wanted: bool, key: &keyarc_core::config::Hotkey) {
        self.window = window;
        if wanted && (!self.registered || self.key.as_ref() != Some(key)) {
            if self.registered {
                crate::capture::unregister_hotkey(window, crate::capture::RECEIVER_EMERGENCY_ID);
                self.registered = false;
            }
            self.registered =
                crate::capture::register_hotkey(window, crate::capture::RECEIVER_EMERGENCY_ID, key);
            self.key = Some(key.clone());
        } else if !wanted && self.registered {
            crate::capture::unregister_hotkey(window, crate::capture::RECEIVER_EMERGENCY_ID);
            self.registered = false;
            self.key = None;
        }
    }
}

impl Drop for ReceiverHotkey {
    fn drop(&mut self) {
        if self.registered {
            crate::capture::unregister_hotkey(self.window, crate::capture::RECEIVER_EMERGENCY_ID);
        }
    }
}

#[derive(Default)]
struct ControllerRuntime {
    overlay: crate::desktop::Overlay,
    receiver_hotkey: ReceiverHotkey,
    worker: Option<Capture>,
    ticket: Option<Ticket>,
    entry: Option<POINT>,
    seam: Option<Seam>,
    monitors: Vec<Monitor>,
    display_nodes: Vec<(String, Monitor)>,
    primary_node: Option<String>,
    topology: u32,
    pressure: capture_model::Pressure,
    routing_revision: u64,
    cooldown: Option<Instant>,
    clip_debt: bool,
    topology_after: Option<Instant>,
    topology_sample: Option<Instant>,
}

impl ControllerRuntime {
    fn pump(
        &mut self,
        engine: &mut Engine,
        window: HWND,
        now: Instant,
        running: bool,
        local: &keyarc_windows::local::Store,
    ) -> bool {
        use keyarc_core::session::InputMode;

        let config = engine.configuration();
        // pressure() reads the live config for every motion. A saved layout or
        // resistance change must not inherit pressure from the previous revision.
        // The device switch lives in the trust store, outside config.revision.
        if self.routing_revision != config.revision
            || self.pressure.peer().is_some_and(|target| {
                !engine
                    .peers()
                    .iter()
                    .any(|(id, peer)| id.as_u128() == target && peer.enabled)
            })
        {
            self.routing_revision = config.revision;
            self.pressure.reset();
            self.overlay.hide();
        }
        let desktop = (local.bindings.active() || config.role.controls() || self.clip_debt)
            && INTERACTIVE.load(Ordering::Acquire)
            && default_input_desktop();
        if self.clip_debt && desktop {
            self.clip_debt = !self
                .worker
                .as_ref()
                .map_or_else(Capture::release_system_clip, Capture::restore);
        }
        let available = running && config.enabled && config.role.controls() && desktop;
        // Do not tear down or start physical hooks around an injected down. Raw
        // registration and the physical modifier snapshot must survive rule edits.
        let receiving = engine.receiving_generation() != 0 || engine.release_pending();
        let needed = available
            || running
                && (desktop && local.bindings.active()
                    || receiving
                        && self.worker.is_some()
                        && config.enabled
                        && INTERACTIVE.load(Ordering::Acquire)
                        && default_input_desktop());
        let restart = self.worker.as_ref().is_some_and(|worker| {
            worker.control != available
                || worker.hotkeys.emergency != config.hotkeys.emergency
                || available && worker.hotkeys.switch != config.hotkeys.switch
                || worker.version != local.version && self.ticket.is_none() && !receiving
        });
        if (!needed || restart) && self.worker.is_some() {
            if self.ticket.is_some() {
                self.restore(None);
                engine.emergency_return(now);
            }
            self.worker = None;
        }
        let config = engine.configuration();
        self.receiver_hotkey.sync(
            window,
            running && config.enabled && !config.role.controls(),
            &config.hotkeys.emergency,
        );
        if needed && self.worker.is_none() && !receiving {
            self.worker = Capture::start(window, config.hotkeys.clone(), available, local).ok();
        }
        if let Some(worker) = &self.worker {
            worker.sync_switches(engine);
        }
        EMERGENCY_REGISTERED.store(
            self.receiver_hotkey.registered
                || self
                    .worker
                    .as_ref()
                    .is_some_and(|worker| worker.hotkey_registered()),
            Ordering::Release,
        );
        let epoch = DISPLAY_EPOCH.load(Ordering::Acquire);
        if self.topology != epoch || self.topology_sample.is_none_or(|at| now >= at) {
            self.topology_sample = Some(now + Duration::from_millis(500));
            let primary = unsafe { MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTOPRIMARY) };
            let mut nodes: Vec<_> = crate::capture::monitors()
                .into_iter()
                .map(|(id, handle, monitor)| {
                    let node = format!("display:{id}");
                    (node, monitor, handle == primary)
                })
                .collect();
            nodes.sort_by(|left, right| left.0.cmp(&right.0));
            let monitors: Vec<_> = nodes.iter().map(|(_, monitor, _)| *monitor).collect();
            let display_nodes: Vec<_> = nodes
                .iter()
                .map(|(id, monitor, _)| (id.clone(), *monitor))
                .collect();
            self.primary_node = nodes
                .iter()
                .find(|(_, _, primary)| *primary)
                .map(|(node, _, _)| node.clone());
            engine.platform_displays(
                nodes.into_iter().map(|(node, _, _)| node).collect(),
                self.primary_node.clone(),
            );
            if self.topology != epoch || self.display_nodes != display_nodes {
                self.topology = if self.topology == epoch && !self.monitors.is_empty() {
                    DISPLAY_EPOCH.fetch_add(1, Ordering::AcqRel).wrapping_add(1)
                } else {
                    epoch
                };
                self.topology_after = Some(now + Duration::from_millis(120));
                self.monitors = monitors;
                self.display_nodes = display_nodes;
                self.pressure.reset();
                if self.ticket.is_some() {
                    self.restore(None);
                    engine.emergency_return(now);
                }
            }
        }
        let ready = self.worker.as_ref().is_some_and(Capture::ready)
            && available
            && !self.monitors.is_empty()
            && !self.clip_debt
            && self.topology_after.is_none_or(|at| now >= at);
        if ready && engine.input_mode() == InputMode::Local && engine.configuration().edge.enabled {
            self.overlay.expire()
        } else {
            self.overlay.hide();
            self.pressure.reset()
        }
        CAPTURE_READY.store(ready, Ordering::Release);
        let emergency = EMERGENCY_RETURN.swap(false, Ordering::AcqRel)
            || self.worker.as_ref().is_some_and(Capture::lost);
        if emergency || (!ready && self.ticket.is_some()) {
            self.restore(None);
            engine.emergency_return(now);
            if let Some(worker) = &self.worker {
                for _ in 0..512 {
                    if worker.pop().is_none() {
                        break;
                    }
                }
            }
            return ready;
        }

        let mode = engine.input_mode();
        for _ in 0..256 {
            let Some(record) = self.worker.as_ref().and_then(Capture::pop) else {
                break;
            };
            match record {
                Record::Input(generation, input)
                    if let Some(ticket) = self.ticket
                        && generation == ticket.generation =>
                {
                    engine.accept_input(generation, ticket.epoch, input, now)
                }
                Record::Switch(index, token) => {
                    let target = self
                        .worker
                        .as_ref()
                        .and_then(|worker| worker.target(index, token))
                        .map(ToOwned::to_owned);
                    if let Some(target) = target {
                        if target == "local" {
                            self.restore(None);
                            engine.emergency_return(now);
                        } else if ready && let Some(command) = ui::switch_command(engine, &target) {
                            engine.command(0, command, now);
                        }
                    }
                }
                Record::Motion(dx, dy) if ready && mode == InputMode::Local => {
                    self.pressure(engine, dx, dy, now)
                }
                _ => {}
            }
        }
        ready
    }

    fn activate(&mut self, engine: &mut Engine, now: Instant) -> bool {
        let keyarc_core::session::InputMode::Remote { epoch, .. } = engine.input_mode() else {
            return false;
        };
        if let Some(ticket) = self.ticket
            && (engine.input_generation(), epoch) == (ticket.generation, ticket.epoch)
            && self
                .worker
                .as_ref()
                .is_some_and(|worker| worker.activate(ticket))
        {
            return true;
        }
        self.restore(None);
        engine.emergency_return(now);
        false
    }

    fn pressure(&mut self, engine: &mut Engine, dx: i32, dy: i32, now: Instant) {
        if engine.input_mode() != keyarc_core::session::InputMode::Local {
            return;
        }
        let config = engine.configuration();
        let settings = &config.edge;
        let legacy = config.topology.uses_legacy_edge();
        let mut point = POINT::default();
        let pressed = [VK_LBUTTON, VK_RBUTTON, VK_MBUTTON, VK_XBUTTON1, VK_XBUTTON2]
            .into_iter()
            .any(|vk| unsafe { GetAsyncKeyState(i32::from(vk)) < 0 });
        if !settings.enabled
            || pressed
            || self.cooldown.is_some_and(|until| now < until)
            || unsafe { GetCursorPos(&mut point) } == 0
        {
            self.pressure.reset();
            self.overlay.hide();
            return;
        }
        let point = (point.x, point.y);
        let hit = if legacy {
            engine
                .edge_peer()
                .zip(capture_model::sample(&self.monitors, settings, point))
                .map(|(peer, (seam, along))| {
                    (
                        peer,
                        seam,
                        capture_model::number(seam.side) ^ 1,
                        seam.encode(along),
                    )
                })
        } else {
            capture_model::arranged_seam(
                &self.display_nodes,
                &self.monitors,
                self.primary_node.as_deref(),
                settings,
                &config.topology,
                point,
            )
            .and_then(|(seam, destination)| {
                let target = keyarc_core::topology::peer_id(&destination.node)?;
                engine.peer_ready(target).then_some((
                    target,
                    seam,
                    destination.side.edge(),
                    destination.position,
                ))
            })
        };
        let Some((peer, seam, destination_edge, position)) =
            hit.filter(|(id, ..)| ui::can_switch(config, engine.peers().get(id)))
        else {
            self.pressure.reset();
            self.overlay.hide();
            return;
        };
        let side = capture_model::number(seam.side);
        let delta = match side {
            0 => dx.saturating_neg(),
            1 => dx,
            2 => dy.saturating_neg(),
            _ => dy,
        };
        if !self
            .pressure
            .push(seam, peer.as_u128(), delta, now, settings)
        {
            if let Some(progress) = self.pressure.progress(now, settings)
                && let Some(device) = engine.peers().get(&peer)
            {
                self.overlay.paint(
                    &[point],
                    config
                        .devices
                        .get(&peer)
                        .map(|d| d.alias.as_str())
                        .filter(|s| !s.is_empty())
                        .unwrap_or(&device.display_name),
                    Some((side, progress)),
                    seam.monitor.dpi,
                )
            } else {
                self.overlay.hide()
            }
            return;
        }
        self.overlay.hide();
        self.seam = Some(seam);
        self.pressure.reset();
        self.cooldown = Some(now + Duration::from_millis(250));
        engine.command(
            0,
            Command::Switch {
                target: peer,
                edge: destination_edge,
                position,
            },
            now,
        );
    }

    fn action(&mut self, ticket: Ticket, action: PlatformAction) -> bool {
        match action {
            PlatformAction::AcquireCapture | PlatformAction::AcquireAdjacent { .. } => {
                let mut point = POINT::default();
                if unsafe { GetCursorPos(&mut point) } == 0
                    || !self
                        .worker
                        .as_ref()
                        .is_some_and(|worker| worker.acquire(point))
                {
                    return false;
                }
                if self.seam.is_some_and(|seam| {
                    let rect = seam.monitor.rect;
                    point.x < rect.x
                        || point.x >= rect.x + rect.width
                        || point.y < rect.y
                        || point.y >= rect.y + rect.height
                }) {
                    self.seam = None;
                }
                self.entry = Some(point);
                self.ticket = Some(ticket);
                true
            }
            PlatformAction::RestoreDisplay(destination) => {
                if self.ticket.is_some_and(|active| {
                    (active.generation, active.epoch) != (ticket.generation, ticket.epoch)
                }) {
                    return true;
                }
                if self.ticket.is_none() {
                    return self.restore(None);
                }
                let point = self
                    .display_nodes
                    .iter()
                    .find(|(node, _)| *node == destination.node)
                    .map(|(_, monitor)| {
                        Seam::display_position(*monitor, destination.side, destination.position)
                    });
                self.restore_to(None, point)
            }
            PlatformAction::RestoreCapture { position } => {
                if self.ticket.is_some_and(|active| {
                    (active.generation, active.epoch) != (ticket.generation, ticket.epoch)
                }) {
                    return true;
                }
                self.restore(position)
            }
            _ => false,
        }
    }

    fn restore(&mut self, position: Option<u16>) -> bool {
        self.restore_to(position, None)
    }

    fn restore_to(&mut self, position: Option<u16>, destination: Option<(i32, i32)>) -> bool {
        self.overlay.hide();
        let released = match &self.worker {
            Some(worker) => worker.restore(),
            None => !self.clip_debt || Capture::release_system_clip(),
        };
        self.clip_debt = !released;
        self.ticket = None;
        let seam = self.seam.take();
        if let Some(entry) = self.entry.take() {
            self.cooldown = Some(Instant::now() + Duration::from_millis(250));
            if released
                && INTERACTIVE.load(Ordering::Acquire)
                && default_input_desktop()
                && let Some((x, y)) = destination.or_else(|| {
                    capture_model::return_point(&self.monitors, (entry.x, entry.y), seam, position)
                })
                && (x, y) != (entry.x, entry.y)
            {
                unsafe {
                    SetCursorPos(x, y);
                }
            }
        }
        released
    }
}

pub fn run(updated: Option<&Path>) -> io::Result<()> {
    let directory = std::env::var_os("LOCALAPPDATA")
        .map(std::path::PathBuf::from)
        .ok_or_else(|| io::Error::other("LOCALAPPDATA is unavailable"))?
        .join("KeyArc")
        .join("KVM");
    fs::create_dir_all(&directory)?;
    if updated.is_none() && crate::update_win::recover_at_startup(&directory) {
        return Ok(());
    }
    let logon = logon_key()?;
    let _instance = match single_instance(&logon) {
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {
            unsafe {
                let window = FindWindowW(windows_sys::w!("KeyArc.Receiver"), ptr::null());
                if !window.is_null() {
                    PostMessageW(window, tray::MESSAGE, 0, WM_LBUTTONDBLCLK as isize);
                }
            }
            return Ok(());
        }
        other => other?,
    };
    let window = Window::create(false)?;
    tray::set_icons(window.handle);
    let (tx, jobs) = sync_channel(64);
    let (events, rx) = sync_channel(32);
    let stop = Arc::new(AtomicBool::new(false));
    let port = ViewPort {
        tx,
        rx,
        stop: stop.clone(),
        focused: false,
        navigation: None,
    };
    let updated = updated.map(Path::to_owned);
    let root = directory.clone();
    let worker =
        keyarc_windows::session::spawn(move || run_session(root, updated.as_deref(), logon, port))?;
    desktop_loop(window, &directory, jobs, events, stop, &worker);
    worker
        .join()
        .map_err(|_| io::Error::other("Session failed"))?
}

fn session_engine(directory: &Path, sharing: bool) -> io::Result<Engine> {
    let trust = TrustStore::new(directory.join("trust.json"));
    if !sharing {
        // Local hooks use the same event loop. Never restore an enabled
        // configuration or create a persistent device identity in local builds.
        return Engine::new(Config::default(), Identity::generate()?, trust, None, None);
    }
    let config_path = directory.join("kvm.json");
    let hostname = computer_name();
    let legacy_peer = trust.only_outbound_peer();
    let config = match Config::load_for_host(&config_path, legacy_peer, Some(&hostname)) {
        Ok(config) => config,
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            let mut fresh = Config {
                role: Role::Receiver,
                enabled: true,
                ..Config::default()
            };
            fresh.initialize_device_name(Some(&hostname), false);
            fresh.save(&config_path)?;
            fresh
        }
        Err(e) => return Err(e),
    };
    let identity = load_identity(directory)?;
    Engine::new(config, identity, trust, Some(config_path), None)
}

fn run_session(
    directory: std::path::PathBuf,
    updated: Option<&Path>,
    logon: String,
    port: ViewPort,
) -> io::Result<()> {
    let sharing = device_sharing();
    let control = if sharing {
        Some(Server::start(Principal::current()?)?)
    } else {
        None
    };
    let mut engine = session_engine(&directory, sharing)?;
    let mut receive_settings = ReceiveSettings::from_config(engine.configuration());
    let shared_receive = Arc::new(Mutex::new(receive_settings.clone()));
    let injector_settings = shared_receive.clone();
    SESSION_AVAILABLE.store(session_active(), Ordering::Release);
    publish_interactive();
    if !INTERACTIVE.load(Ordering::Acquire) {
        engine.command(0, Command::Suspend, Instant::now());
    }
    let window = Window::create(true)?;
    let (jobs, work) = sync_channel(32);
    let (results, events) = sync_channel(64);
    let (ack, acknowledgements) = sync_channel(32);
    let reprobe = Arc::new(AtomicBool::new(false));
    let probe_request = reprobe.clone();
    let injector = thread::Builder::new()
        .name("KeyArc SendInput".into())
        .spawn(move || {
            injector_thread(logon, injector_settings, work, results, ack, probe_request)
        })?;
    let mut dialog = None;
    let mut ui = SettingsUi::new(&directory, port);
    let mut last_reload = Instant::now();
    let mut local_version = ui.local.version;
    let mut bindings = Arc::new(ui.local.bindings.clone());
    let mut last_tray = None;
    let (tray_tx, tray_rx) = sync_channel::<TrayTarget>(1);
    let mut retry_at = Instant::now();
    let mut view_at = Instant::now();
    let mut updated = updated;
    let mut serial = 0u64;
    let mut pending = BTreeMap::<u64, Job>::new();
    let mut return_overlay = crate::desktop::Overlay::default();
    let mut capture = ControllerRuntime::default();
    let mut observer = crate::capture::ReceiverObserver::default();
    let mut receive_ready = false;
    let mut screen_generation = 0;
    let mut last_readiness = (false, false, 0);
    let mut recent = BTreeMap::<String, (Request, Value, Instant)>::new();
    let mut shutdown = None;
    let mut interactive = INTERACTIVE.load(Ordering::Acquire);
    let result = keyarc_windows::session::drive(&mut engine, &acknowledgements, |engine, now| {
        if shutdown.is_none() && (ui.port.stop.load(Ordering::Acquire) || !window.pump()) {
            engine.shut_down(now);
            shutdown = Some(now + Duration::from_millis(750));
        }
        let receiving = engine.receiving_generation();
        if crate::capture::yielded(receiving) && engine.local_yield(receiving, now) {
            capture.pressure.reset();
            capture.cooldown = None;
            let _ = observer.sync(
                window.handle,
                0,
                capture.worker.as_ref().is_some_and(Capture::owns_raw_mouse),
            );
        }
        let current_receive = ReceiveSettings::from_config(engine.configuration());
        if current_receive != receive_settings {
            if let Ok(mut settings) = shared_receive.lock() {
                *settings = current_receive.clone();
            }
            receive_settings = current_receive;
            DISPLAY_EPOCH.fetch_add(1, Ordering::AcqRel);
            receive_ready = false;
        }
        if shutdown.is_none() {
            let action = TRAY_COMMAND.swap(0, Ordering::AcqRel);
            match action {
                SHOW_TRAY_MENU => {
                    let chinese = ui.chinese();
                    let targets = if sharing
                        && CAPTURE_READY.load(Ordering::Acquire)
                        && ui.recording_until.is_none()
                    {
                        ui::tray_targets(engine)
                    } else {
                        Vec::new()
                    };
                    let action = ui::return_label(
                        engine.input_mode(),
                        engine.handoff_target().is_some(),
                        chinese,
                    )
                    .map(|label| {
                        if EMERGENCY_REGISTERED.load(Ordering::Acquire) {
                            format!(
                                "{label}\t{}",
                                ui::emergency_label(&engine.configuration().hotkeys.emergency)
                            )
                        } else {
                            label.into()
                        }
                    });
                    tray::show_menu(
                        engine.configuration().enabled,
                        action,
                        chinese,
                        targets,
                        tray_tx.clone(),
                        &TRAY_COMMAND,
                    );
                }
                tray::SETTINGS => {
                    ui.port.send(DisplayJob::Open);
                }
                tray::TOGGLE if sharing => {
                    engine.command(0, Command::SetEnabled(!engine.snapshot().enabled), now);
                }
                tray::RETURN if sharing => {
                    engine.emergency_return(now);
                }
                tray::COPY if sharing => {
                    ui.port
                        .send(DisplayJob::Copy(diagnostic_checks(engine).to_string()));
                }
                tray::EXIT => unsafe {
                    PostQuitMessage(0);
                },
                _ => {}
            }
            ui.pump(engine, &mut serial, &directory, window.handle, now);
            // The popup runs on a separate thread. Recheck the original UUID,
            // certificate pin, live roles and readiness after any settings changes.
            if let Ok(target) = tray_rx.try_recv()
                && sharing
                && ui.recording_until.is_none()
                && INTERACTIVE.load(Ordering::Acquire)
                && CAPTURE_READY.load(Ordering::Acquire)
                && let Some(command) = target.command(engine)
            {
                engine.command(0, command, now);
            }
        }
        if ui
            .recording_until
            .is_some_and(|deadline| now >= deadline || !ui.port.focused)
        {
            ui.recording_until = None;
        }
        let running = shutdown.is_none() && ui.recording_until.is_none();
        // Remove receiver-only registrations before a role change starts capture.
        if engine.receiving_generation() == 0 {
            let _ = observer.sync(
                window.handle,
                0,
                capture.worker.as_ref().is_some_and(Capture::owns_raw_mouse),
            );
        }
        if let Some(rx) = &ui.folder
            && let Ok(folder) = rx.try_recv()
        {
            ui.folder = None;
            if let Some(folder) = folder {
                let mut prefs = ui.local.settings.clone();
                prefs.folder = folder;
                if ui.local.configure(prefs).is_err() {
                    ui.port.send(DisplayJob::Error("Cannot save folder"));
                }
            }
        }
        if last_reload.elapsed().as_secs() >= 2
            && matches!(
                engine.input_mode(),
                keyarc_core::session::InputMode::Local
                    | keyarc_core::session::InputMode::Receiving { .. }
            )
        {
            last_reload = now;
            ui.local.reload();
        }
        if local_version != ui.local.version {
            local_version = ui.local.version;
            bindings = Arc::new(ui.local.bindings.clone());
        }
        let tray_state = (
            ui.local.settings.tray,
            ui.local.version,
            engine.configuration().enabled,
        );
        if last_tray != Some(tray_state) || TRAY_REFRESH.swap(false, Ordering::AcqRel) {
            let b = &ui.local.bindings;
            let flag = |v| if v { "On" } else { "Off" };
            let mut tooltip = format!(
                "KeyArc · Keyboard {} · Wheel {} · Gestures {}",
                flag(!b.rules.is_empty()),
                flag(b.reverse),
                flag(!b.gestures.is_empty()),
            );
            if sharing {
                tooltip.push_str(&format!(" · KVM {}", flag(tray_state.2)));
            }
            if ui.port.send(DisplayJob::Tray(tray_state.0, tooltip)) {
                last_tray = Some(tray_state);
            }
        }
        if now >= retry_at && INTERACTIVE.load(Ordering::Acquire) {
            retry_at = now + Duration::from_millis(200);
            if default_input_desktop() {
                crate::routing::retry_releases()
            }
        }
        let capture_ready = capture.pump(engine, window.handle, now, running, &ui.local);
        let escape_ready = EMERGENCY_REGISTERED.load(Ordering::Acquire);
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
        let mut latest = None;
        for _ in 0..64 {
            match events.try_recv() {
                Ok(InjectionEvent::Ready {
                    ready,
                    generation,
                    screen,
                }) => {
                    receive_ready = ready;
                    screen_generation = generation;
                    last_readiness = (receive_ready && escape_ready, capture_ready, generation);
                    engine.platform_changed(last_readiness.0, capture_ready, generation, now);
                    if let Some(screen) = screen {
                        engine.screen_changed(screen);
                    }
                    if let Some(folder) = updated.take()
                        && let Err(error) = crate::update_win::healthy(folder)
                    {
                        crate::update_win::record_recovery_error(&error);
                    }
                }
                Ok(InjectionEvent::EdgeReturn(ticket, edge, position)) => {
                    let state = engine.snapshot();
                    if state.generation == ticket.generation
                        && matches!(state.input, keyarc_core::session::InputMode::Receiving { epoch, .. } if epoch == ticket.epoch)
                    {
                        engine.edge_return(edge, position, now);
                    }
                }
                Ok(InjectionEvent::Feedback(ticket, cue)) => latest = Some((ticket, cue)),
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => {
                    engine.shut_down(now);
                    return Ok(false);
                }
            }
        }
        if let keyarc_core::session::InputMode::Receiving { peer, epoch } = engine.input_mode()
            && current
            && receive_ready
            && shutdown.is_none()
            && !crate::capture::yielded(engine.receiving_generation())
        {
            if let Some((ticket, cue)) = latest {
                if let Some(cue) = cue
                    && ticket.generation == engine.receiving_generation()
                    && ticket.epoch == epoch
                    && let Some(device) = engine.peers().get(&peer)
                {
                    let name = engine
                        .configuration()
                        .devices
                        .get(&peer)
                        .map(|d| d.alias.as_str())
                        .filter(|s| !s.is_empty())
                        .unwrap_or(&device.display_name);
                    return_overlay.paint(&[cue.point], name, Some(cue.edge), cue.dpi);
                } else {
                    return_overlay.hide();
                }
            } else {
                return_overlay.expire();
            }
        } else {
            return_overlay.hide();
        }
        if last_readiness.0 && !engine.receiver_platform_ready() {
            receive_ready = false;
            reprobe.store(true, Ordering::Release);
        }
        let readiness = (
            receive_ready && escape_ready,
            capture_ready,
            screen_generation,
        );
        if last_readiness != readiness {
            engine.platform_changed(readiness.0, readiness.1, readiness.2, now);
            last_readiness = readiness;
        }
        if let Some((pair_id, decision)) = ui.decision.take()
            && let Some(id) = dialog
            && pair_id.parse().ok() == Some(id)
        {
            dialog = None;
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
        if shutdown.is_none()
            && let Some(control) = &control
        {
            for job in control.requests.try_iter().take(16) {
                if now >= job.deadline || !job.live.load(Ordering::Acquire) {
                    continue;
                }
                if let Some((request, reply, _)) = recent.get(&job.request.id) {
                    let response = if request != &job.request {
                        job.request.response(2, json!({}))
                    } else if request.cmd == "switch"
                        && reply["ok"] == true
                        && request.args.target.as_deref() != Some("local")
                        && !ui::current_switch_reply(engine, reply)
                    {
                        // A duplicate must never replay a switch or report a revoked lease.
                        job.request.response(5, json!({}))
                    } else {
                        reply.clone()
                    };
                    let _ = job.reply.try_send(response);
                    continue;
                }
                serial = serial.wrapping_add(1);
                let config = engine.configuration().clone();
                if let Some(response) = start_request(engine, &config, &job.request, serial, now) {
                    let _ = job.reply.try_send(response);
                } else {
                    pending.insert(serial, job);
                }
            }
        }
        let receiving = engine.receiving_generation();
        let has_worker = capture.worker.as_ref().is_some_and(Capture::owns_raw_mouse);
        if receiving != 0
            && ((has_worker && !capture.worker.as_ref().is_some_and(Capture::hooks_ready))
                || !observer.sync(window.handle, receiving, has_worker))
        {
            engine.local_yield(receiving, now);
        }
        if engine.receiving_generation() == 0 {
            let _ = observer.sync(window.handle, 0, has_worker);
        }
        let capture_active = capture.activate(engine, now);
        while let Some(event) = engine.pop_event() {
            match event {
                Event::Platform { ticket, action } => {
                    if matches!(
                        action,
                        PlatformAction::AcquireCapture
                            | PlatformAction::AcquireAdjacent { .. }
                            | PlatformAction::RestoreCapture { .. }
                            | PlatformAction::RestoreDisplay(_)
                    ) {
                        let ok = capture.action(ticket, action);
                        engine.platform_result(PlatformResult { ticket, ok }, now);
                    } else if (!matches!(action, PlatformAction::Release(_))
                        && (!running || ticket.generation != engine.input_generation()))
                        || jobs.try_send((ticket, action, bindings.clone())).is_err()
                    {
                        engine.platform_result(PlatformResult { ticket, ok: false }, now);
                    }
                }
                Event::PairPrompt(prompt)
                    if sharing && prompt.incoming && dialog.is_none() && shutdown.is_none() =>
                {
                    dialog = Some(prompt.id);
                    if ui.port.navigation.is_none() {
                        if !ui
                            .port
                            .send(DisplayJob::Prompt(prompt.clone(), ui.chinese()))
                        {
                            engine.command(
                                0,
                                Command::Approve {
                                    id: prompt.id,
                                    allow: false,
                                },
                                now,
                            );
                        }
                    } else {
                        ui.page = "sharing".into();
                        ui.send_state(engine);
                    }
                }
                Event::PairClosed(id) if dialog == Some(id) => {
                    dialog = None;
                    ui.port.send(DisplayJob::Dismiss);
                }
                Event::Complete { request, outcome } => {
                    ui.complete(request, outcome, engine, capture_active);
                    if let Some(job) = pending.remove(&request) {
                        let outcome = if outcome == keyarc_core::session::Outcome::Ok
                            && job.request.cmd == "switch"
                            && job.request.args.target.as_deref() != Some("local")
                            && !capture_active
                        {
                            keyarc_core::session::Outcome::Platform
                        } else {
                            outcome
                        };
                        let data = if job.request.cmd == "switch"
                            && job.request.args.target.as_deref() != Some("local")
                        {
                            receiver_status(engine)
                        } else if matches!(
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
        if now >= view_at {
            view_at = now + Duration::from_millis(250);
            ui.updates.tick();
            ui.send_state(engine);
        }
        if let Some(deadline) = shutdown
            && (!engine.snapshot().release_pending || now >= deadline)
        {
            return Ok(false);
        }
        Ok(true)
    });
    drop(jobs);
    drop(events);
    drop(acknowledgements);
    injector
        .join()
        .map_err(|_| io::Error::other("Input worker failed"))??;
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn local_build_ignores_saved_receiver_and_preserves_settings() {
        let directory = tempfile::tempdir().unwrap();
        let path = directory.path().join("kvm.json");
        Config {
            enabled: true,
            role: Role::Receiver,
            ..Config::default()
        }
        .save(&path)
        .unwrap();
        let original = fs::read(&path).unwrap();
        let engine = session_engine(directory.path(), false).unwrap();
        assert!(!engine.configuration().enabled);
        assert!(engine.listening().is_none());
        assert_eq!(fs::read(&path).unwrap(), original);
        assert!(!directory.path().join("identity.dpapi").exists());
    }
}
