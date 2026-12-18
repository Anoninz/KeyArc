use crossbeam_queue::ArrayQueue;
use keyarc_core::{
    config::{Hotkeys, Modifier},
    input::hid_to_windows,
    session::Ticket,
    wire::{HID_KEYBOARD, Input, KeyAction},
};
use keyarc_windows::{
    capture_model::{
        CaptureRoute, LocalMotion, Monitor, PendingWheel, SwitchGate, accepts_event, physical_key,
        physical_raw,
    },
    injector::{Handoffs, Press, Rect},
};
use std::{
    cell::RefCell,
    io,
    mem::size_of,
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};
use windows_sys::Win32::{
    Foundation::*,
    Graphics::Gdi::*,
    System::LibraryLoader::GetModuleHandleW,
    UI::{
        HiDpi::*,
        Input::{KeyboardAndMouse::*, *},
        WindowsAndMessaging::*,
    },
};

use windows_sys::core::BOOL;

const EMERGENCY_ID: i32 = 0x4b41;
/// Registered by a receiver-only process, which never installs input hooks.
pub const RECEIVER_EMERGENCY_ID: i32 = 0x4b42;

fn shortcut(key: &keyarc_core::config::Hotkey) -> (u16, u32) {
    (
        key.hid,
        key.mods
            .iter()
            .copied()
            .fold(0, |flags, modifier| flags | modifier_mask(modifier)),
    )
}

// RegisterHotKey produces an untagged WM_HOTKEY on some Windows versions.
// Reserve the actual translated VK (including keyboard-layout aliases) at SendInput.
static RESERVED: AtomicU64 = AtomicU64::new(0);

pub fn reserved(usage: u16, mods: u8, masked: u8) -> bool {
    let packed = RESERVED.load(Ordering::Acquire);
    let Some(scan) = hid_to_windows(usage) else {
        return false;
    };
    let vk = unsafe {
        MapVirtualKeyW(
            u32::from(scan.make) | if scan.is_extended { 0xe000 } else { 0 },
            MAPVK_VSC_TO_VK_EX,
        )
    };
    if vk == 0 || packed as u32 != vk {
        return false;
    }
    let mut target = 0;
    let mut actual = 0;
    for (index, (mask, l, r)) in [
        (MOD_CONTROL, VK_LCONTROL, VK_RCONTROL),
        (MOD_SHIFT, VK_LSHIFT, VK_RSHIFT),
        (MOD_ALT, VK_LMENU, VK_RMENU),
        (MOD_WIN, VK_LWIN, VK_RWIN),
    ]
    .into_iter()
    .enumerate()
    {
        if (mods | (mods >> 4)) & (1 << index) != 0 {
            target |= mask;
        }
        if unsafe {
            masked & (1 << index) == 0 && GetAsyncKeyState(l.into()) < 0
                || masked & (16 << index) == 0 && GetAsyncKeyState(r.into()) < 0
        } {
            actual |= mask;
        }
    }
    let reserved = (packed >> 32) as u32;
    [target, actual, target | actual].contains(&reserved)
}

/// Registers a global emergency hotkey without touching the input hooks.
pub fn register_hotkey(window: HWND, id: i32, key: &keyarc_core::config::Hotkey) -> bool {
    let (hid, mods) = shortcut(key);
    let vk = hid_to_windows(hid).map_or(0, |scan| unsafe {
        MapVirtualKeyW(
            u32::from(scan.make) | if scan.is_extended { 0xe000 } else { 0 },
            MAPVK_VSC_TO_VK_EX,
        )
    });
    RESERVED.store((u64::from(mods) << 32) | u64::from(vk), Ordering::Release);
    vk != 0 && unsafe { RegisterHotKey(window, id, mods | MOD_NOREPEAT, vk) } != 0
}

pub fn unregister_hotkey(window: HWND, id: i32) {
    unsafe {
        UnregisterHotKey(window, id);
    }
}

#[derive(Clone, Copy)]
pub enum Record {
    Input(u64, Input),
    Switch(usize, u64),
    Motion(i32, i32),
}

struct Shared {
    started: Instant,
    serviced: AtomicU64,
    capture: CaptureRoute,
    ready: AtomicBool,
    lost: AtomicBool,
    stop: AtomicBool,
    queue: ArrayQueue<Record>,
    switches: Vec<SwitchGate>,
    clip: Mutex<bool>,
}

impl Shared {
    fn tick(&self) -> u64 {
        self.started.elapsed().as_millis() as u64
    }

    fn lost(&self) {
        self.capture.revoke();
        self.lost.store(true, Ordering::Release);
    }

    fn push(&self, record: Record) {
        if self.queue.push(record).is_err() && self.capture.generation() != 0 {
            self.lost();
        }
    }

    fn release(&self) -> bool {
        self.capture.revoke();
        let Ok(mut clip) = self.clip.lock() else {
            return false;
        };
        if !*clip {
            return true;
        }
        if unsafe { ClipCursor(ptr::null()) } == 0 {
            return false;
        }
        *clip = false;
        true
    }
}

pub struct Capture {
    shared: Arc<Shared>,
    thread: Option<JoinHandle<()>>,
    pub hotkeys: Hotkeys,
    pub control: bool,
    pub version: u64,
    targets: Vec<String>,
    emergency_window: HWND,
    hotkey_registered: bool,
}

fn modifier_mask(modifier: Modifier) -> u32 {
    match modifier {
        Modifier::Control => MOD_CONTROL,
        Modifier::Option => MOD_ALT,
        Modifier::Command => MOD_WIN,
        Modifier::Shift => MOD_SHIFT,
    }
}

impl Capture {
    pub fn start(
        window: HWND,
        mut hotkeys: Hotkeys,
        control: bool,
        store: &keyarc_windows::local::Store,
    ) -> io::Result<Self> {
        if !control {
            hotkeys.switch.clear()
        }
        let shared = Arc::new(Shared {
            started: Instant::now(),
            serviced: AtomicU64::new(0),
            capture: CaptureRoute::default(),
            ready: AtomicBool::new(false),
            lost: AtomicBool::new(false),
            stop: AtomicBool::new(false),
            queue: ArrayQueue::new(512),
            switches: hotkeys
                .switch
                .keys()
                .map(|_| SwitchGate::default())
                .collect(),
            clip: Mutex::new(false),
        });
        let local = store.bindings.clone();
        let emergency = shortcut(&hotkeys.emergency);
        let targets = hotkeys.switch.keys().cloned().collect();
        let bindings = hotkeys.switch.values().map(shortcut).collect();
        let hotkey_registered =
            control && register_hotkey(window, EMERGENCY_ID, &hotkeys.emergency);
        let mut thread = None;
        if hotkey_registered || local.active() {
            let worker = shared.clone();
            thread = match thread::Builder::new()
                .name("KeyArc capture".into())
                .spawn(move || {
                    run(
                        worker,
                        emergency,
                        bindings,
                        control && hotkey_registered,
                        local,
                    )
                }) {
                Ok(thread) => Some(thread),
                Err(error) => {
                    unsafe {
                        UnregisterHotKey(window, EMERGENCY_ID);
                    }
                    return Err(error);
                }
            };
        }
        Ok(Self {
            shared,
            thread,
            hotkeys,
            control,
            version: store.version,
            targets,
            emergency_window: window,
            hotkey_registered,
        })
    }

    pub fn emergency_message(id: usize) -> bool {
        id == EMERGENCY_ID as usize
    }

    pub fn hotkey_registered(&self) -> bool {
        self.hotkey_registered
    }

    pub fn ready(&self) -> bool {
        self.shared
            .serviced
            .store(self.shared.tick(), Ordering::Release);
        self.hotkey_registered && self.hooks_ready()
    }
    pub fn owns_raw_mouse(&self) -> bool {
        self.thread.is_some()
    }
    pub fn hooks_ready(&self) -> bool {
        self.shared.ready.load(Ordering::Acquire)
    }

    pub fn pop(&self) -> Option<Record> {
        self.shared.queue.pop()
    }

    pub fn sync_switches(&self, engine: &keyarc_core::session::Engine) {
        for (id, gate) in self.targets.iter().zip(&self.shared.switches) {
            gate.set(id == "local" || keyarc_windows::ui::switch_command(engine, id).is_some());
        }
    }

    pub fn target(&self, index: usize, token: u64) -> Option<&str> {
        (self.shared.switches.get(index)?.token() == Some(token))
            .then(|| self.targets[index].as_str())
    }

    pub fn lost(&self) -> bool {
        self.shared.lost.swap(false, Ordering::AcqRel)
    }

    pub fn acquire(&self, point: POINT) -> bool {
        if !self.ready() {
            return false;
        }
        let Ok(mut clip) = self.shared.clip.lock() else {
            return false;
        };
        if *clip {
            return false;
        }
        let bounds = RECT {
            left: point.x,
            top: point.y,
            right: point.x + 1,
            bottom: point.y + 1,
        };
        if unsafe { ClipCursor(&bounds) } == 0 {
            return false;
        }
        *clip = true;
        self.shared.capture.prepare();
        true
    }

    pub fn activate(&self, ticket: Ticket) -> bool {
        if let Ok(clip) = self.shared.clip.lock()
            && *clip
            && self.ready()
            && !self.shared.lost.load(Ordering::Acquire)
        {
            return self.shared.capture.activate(ticket.generation);
        }
        false
    }

    pub fn release_system_clip() -> bool {
        unsafe { ClipCursor(ptr::null()) != 0 }
    }

    pub fn restore(&self) -> bool {
        self.shared.release()
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        if self.hotkey_registered {
            unsafe { UnregisterHotKey(self.emergency_window, EMERGENCY_ID) };
        }
        self.shared.stop.store(true, Ordering::Release);
        if let Some(worker) = self.thread.take() {
            let _ = worker.join();
        }
        for _ in 0..3 {
            if self.shared.release() {
                break;
            }
        }
    }
}

struct Hooks {
    wheel: Option<PendingWheel>,
    router: crate::routing::Router,
    control: bool,
    shared: Arc<Shared>,
    generation: u64,
    keys: [bool; 256],
    buttons: [bool; 5],
    isolated_keys: [bool; 256],
    isolated_buttons: [bool; 5],
    local_keys: [bool; 256],
    local_buttons: [bool; 5],
    shortcuts: [bool; 256],
    emergency: (u16, u32),
    targets: Vec<(u16, u32)>,
}

impl Hooks {
    fn flush_wheel(&mut self, confirmed: bool) {
        if let Some(w) = self.wheel.take()
            && w.generation == self.shared.capture.generation()
        {
            self.shared
                .push(Record::Input(w.generation, w.input(confirmed)));
        }
    }

    fn update_mode(&mut self) -> u64 {
        let generation = self.shared.capture.generation();
        if generation != self.generation {
            self.wheel = None;
            self.router.cancel();
            self.isolated_keys = self.keys;
            self.isolated_buttons = self.buttons;
            self.generation = generation;
        }
        generation
    }

    fn key(&mut self, usage: u16, up: bool) -> bool {
        let generation = self.update_mode();
        self.flush_wheel(false);
        let index = usize::from(usage);
        let old = self.keys[index];
        self.keys[index] = !up;
        if self.shortcuts[index] {
            if up {
                self.shortcuts[index] = false;
            }
            return true;
        }
        let groups = [
            (0xe0, MOD_CONTROL),
            (0xe1, MOD_SHIFT),
            (0xe2, MOD_ALT),
            (0xe3, MOD_WIN),
        ];
        let modifiers = groups.iter().fold(0, |flags, &(hid, bit)| {
            flags
                | if self.keys[hid] || self.keys[hid + 4] {
                    bit
                } else {
                    0
                }
        });
        if !up && !old {
            if (usage, modifiers) == self.emergency && generation != 0 {
                self.shared.lost();
                self.shortcuts[index] = true;
                return true;
            }
            if self.control
                && RECEIVING.load(Ordering::Acquire) == 0
                && let Some(i) = self
                    .targets
                    .iter()
                    .position(|&binding| binding == (usage, modifiers))
                && let Some(token) = self.shared.switches[i].token()
            {
                self.shared.push(Record::Switch(i, token));
                self.shortcuts[index] = true;
                return true;
            }
        }
        if self.isolated_keys[index] {
            if up {
                self.isolated_keys[index] = false;
                // Preserve the local key-up if its original down was local.
                return !std::mem::take(&mut self.local_keys[index]);
            }
            return true;
        }
        if generation != 0 {
            let action = if up {
                KeyAction::Up
            } else if old {
                KeyAction::Repeat
            } else {
                KeyAction::Down
            };
            self.shared.push(Record::Input(
                generation,
                Input::Key {
                    page: HID_KEYBOARD,
                    usage,
                    action,
                },
            ));
            return true;
        }
        if (up || old || (usage, modifiers) != self.emergency)
            && self.router.key(index, up, old, &self.keys)
        {
            return true;
        }
        self.local_keys[index] = !up;
        false
    }

    fn button(&mut self, button: u8, down: bool) -> bool {
        let generation = self.update_mode();
        let index = usize::from(button - 1);
        self.buttons[index] = down;
        if self.isolated_buttons[index] {
            if !down {
                self.isolated_buttons[index] = false;
                return !std::mem::take(&mut self.local_buttons[index]);
            }
            return true;
        }
        if generation != 0 {
            self.shared
                .push(Record::Input(generation, Input::Button { button, down }));
            return true;
        }
        self.local_buttons[index] = down;
        false
    }
}

thread_local! { static HOOKS: RefCell<Option<Hooks>> = const { RefCell::new(None) }; }

unsafe extern "system" fn keyboard(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let data = unsafe { &*(lparam as *const KBDLLHOOKSTRUCT) };
        if accepts_event(data.flags, LLKHF_INJECTED, data.dwExtraInfo) {
            let blocked = HOOKS.with(|cell| {
                let Ok(mut state) = cell.try_borrow_mut() else {
                    return false;
                };
                state.as_mut().is_some_and(|hooks| {
                    if let Some(key) = physical_key(data.scanCode, data.flags & LLKHF_EXTENDED != 0)
                    {
                        hooks.key(key, data.flags & LLKHF_UP != 0)
                    } else {
                        hooks.shared.capture.generation() != 0
                    }
                })
            });
            if data.flags & LLKHF_UP == 0 {
                let output =
                    physical_output(data.scanCode, data.flags & LLKHF_EXTENDED != 0, data.vkCode);
                return finish_down(code, wparam, lparam, blocked, output);
            }
            if blocked {
                return 1;
            }
        }
    }
    unsafe { CallNextHookEx(ptr::null_mut(), code, wparam, lparam) }
}

unsafe extern "system" fn mouse(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let data = unsafe { &*(lparam as *const MSLLHOOKSTRUCT) };
        if accepts_event(data.flags, LLMHF_INJECTED, data.dwExtraInfo) {
            let high = (data.mouseData >> 16) as u16;
            let msg = wparam as u32;
            let button = match msg {
                WM_LBUTTONDOWN => Some((1, true)),
                WM_LBUTTONUP => Some((1, false)),
                WM_RBUTTONDOWN => Some((2, true)),
                WM_RBUTTONUP => Some((2, false)),
                WM_MBUTTONDOWN => Some((3, true)),
                WM_MBUTTONUP => Some((3, false)),
                WM_XBUTTONDOWN | WM_XBUTTONUP if high == 1 || high == 2 => {
                    Some((high as u8 + 3, msg == WM_XBUTTONDOWN))
                }
                _ => None,
            };

            let blocked = HOOKS.with(|cell| {
                let Ok(mut state) = cell.try_borrow_mut() else {
                    return false;
                };
                state.as_mut().is_some_and(|hooks| {
                    let generation = hooks.update_mode();
                    if generation == 0 {
                        if msg == WM_MOUSEWHEEL
                            && hooks.router.wheel(high as i16, data.time, data.dwExtraInfo)
                        {
                            return true;
                        }
                        if hooks.router.mouse(
                            msg,
                            data.pt,
                            msg == WM_RBUTTONDOWN
                                && [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN]
                                    .iter()
                                    .any(|k| unsafe { GetAsyncKeyState(i32::from(*k)) < 0 }),
                        ) {
                            return true;
                        }
                    }
                    if let Some((id, down)) = button {
                        hooks.flush_wheel(false);
                        return hooks.button(id, down);
                    }
                    if generation != 0 && matches!(msg, WM_MOUSEWHEEL | WM_MOUSEHWHEEL) {
                        hooks.flush_wheel(false);
                        hooks.wheel = Some(PendingWheel {
                            generation,
                            time: data.time,
                            delta: high as i16,
                            horizontal: msg == WM_MOUSEHWHEEL,
                            extra: data.dwExtraInfo,
                        });
                    }
                    generation != 0
                })
            });
            if let Some((button, true)) = button {
                return finish_down(code, wparam, lparam, blocked, Some(Press::Button(button)));
            }
            if blocked {
                return 1;
            }
        }
    }
    unsafe { CallNextHookEx(ptr::null_mut(), code, wparam, lparam) }
}

// Raw Input allows one window per device class per process. In Both mode
// the capture thread keeps the mouse registration and observes it in place.
pub static HANDOFFS: Handoffs = Handoffs::new();
static KEY_HOOK: AtomicBool = AtomicBool::new(false);
static MOUSE_HOOK: AtomicBool = AtomicBool::new(false);

fn physical_output(scan: u32, extended: bool, vk: u32) -> Option<Press> {
    match vk {
        0xad..=0xb1 | 0xb3 => Some(Press::Key(256 + vk as u16)),
        _ => physical_key(scan, extended).map(Press::Key),
    }
}

// Only a pass-through down accepted by downstream hooks owns the raw target.
// A blocked mapping has already reserved its queued outputs in Router::key.
fn finish_down(code: i32, wp: WPARAM, lp: LPARAM, blocked: bool, output: Option<Press>) -> LRESULT {
    let result = if blocked {
        1
    } else {
        if let Some(key) = output {
            HANDOFFS.queue(key);
        }
        let result = unsafe { CallNextHookEx(ptr::null_mut(), code, wp, lp) };
        if let Some(key) = output {
            HANDOFFS.complete(key, result == 0);
        }
        result
    };
    physical_takeover();
    result
}

static RECEIVING: AtomicU64 = AtomicU64::new(0);
static YIELD_REQUEST: AtomicU64 = AtomicU64::new(0);
thread_local! { static MOTION: RefCell<LocalMotion> = RefCell::new(LocalMotion::default()); }

pub fn receiving(generation: u64) -> bool {
    generation != 0 && RECEIVING.load(Ordering::Acquire) == generation && !yielded(generation)
}

// A local rule may consume the hardware down before WM_INPUT is delivered.
fn physical_takeover() {
    let generation = RECEIVING.load(Ordering::Acquire);
    if generation != 0 {
        YIELD_REQUEST.fetch_max(generation, Ordering::Release);
    }
}

pub fn yielded(generation: u64) -> bool {
    generation != 0 && generation == YIELD_REQUEST.load(Ordering::Acquire)
}

#[derive(Default)]
pub struct ReceiverObserver {
    registered: u32,
}

impl ReceiverObserver {
    fn register(window: HWND, count: u32) -> bool {
        let devices = [6, 2].map(|usage| RAWINPUTDEVICE {
            usUsagePage: 1,
            usUsage: usage,
            hwndTarget: window,
            dwFlags: if window.is_null() {
                RIDEV_REMOVE
            } else {
                RIDEV_INPUTSINK
            },
        });
        unsafe {
            RegisterRawInputDevices(devices.as_ptr(), count, size_of::<RAWINPUTDEVICE>() as u32)
                != 0
        }
    }

    pub fn sync(&mut self, window: HWND, generation: u64, has_worker: bool) -> bool {
        // Keep Raw coverage through failed release retries, even after lease revocation.
        let count = if generation == 0 && (window.is_null() || !HANDOFFS.watching()) {
            0
        } else if has_worker {
            1
        } else {
            2
        };
        if self.registered != count {
            if self.registered != 0 {
                RECEIVING.store(0, Ordering::Release);
                // A newly installed worker has already taken over the mouse registration.
                if !Self::register(
                    ptr::null_mut(),
                    if has_worker { 1 } else { self.registered },
                ) {
                    return false;
                }
                self.registered = 0;
            }
            if count != 0 && !Self::register(window, count) {
                return false;
            }
            self.registered = count;
        }
        RECEIVING.store(generation, Ordering::Release);
        true
    }
}

impl Drop for ReceiverObserver {
    fn drop(&mut self) {
        let _ = self.sync(ptr::null_mut(), 0, false);
    }
}

pub fn read_raw(lparam: LPARAM) -> Option<RAWINPUT> {
    let mut raw = RAWINPUT::default();
    let mut size = size_of::<RAWINPUT>() as u32;
    let read = unsafe {
        GetRawInputData(
            lparam as HRAWINPUT,
            RID_INPUT,
            (&mut raw as *mut RAWINPUT).cast(),
            &mut size,
            size_of::<RAWINPUTHEADER>() as u32,
        )
    };
    (read != u32::MAX
        && read == raw.header.dwSize
        && read as usize
            >= size_of::<RAWINPUTHEADER>()
                + match raw.header.dwType {
                    RIM_TYPEMOUSE => size_of::<RAWMOUSE>(),
                    RIM_TYPEKEYBOARD => size_of::<RAWKEYBOARD>(),
                    _ => return None,
                }
        && !raw.header.hDevice.is_null())
    .then_some(raw)
}

pub fn observe_raw(raw: &RAWINPUT) -> bool {
    let generation = RECEIVING.load(Ordering::Acquire);
    if generation == 0 && !HANDOFFS.watching() {
        return false;
    }
    let device = raw.header.hDevice as usize;
    let physical = match raw.header.dwType {
        RIM_TYPEKEYBOARD => {
            let key = unsafe { raw.data.keyboard };
            let flags = u32::from(key.Flags);
            if !physical_raw(device, key.ExtraInformation)
                || key.VKey == 255
                || flags & RI_KEY_BREAK != 0
                || KEY_HOOK.load(Ordering::Acquire)
            {
                return generation != 0;
            }
            if flags & RI_KEY_E1 == 0
                && let Some(output) =
                    physical_output(key.MakeCode.into(), flags & RI_KEY_E0 != 0, key.VKey.into())
            {
                HANDOFFS.delivered(output);
            }
            true
        }
        RIM_TYPEMOUSE => {
            let mouse = unsafe { raw.data.mouse };
            if !physical_raw(device, mouse.ulExtraInformation) {
                return true;
            }
            let buttons = u32::from(unsafe { mouse.Anonymous.Anonymous.usButtonFlags });
            let mut down = false;
            if !MOUSE_HOOK.load(Ordering::Acquire) {
                for (index, flag) in [
                    RI_MOUSE_BUTTON_1_DOWN,
                    RI_MOUSE_BUTTON_2_DOWN,
                    RI_MOUSE_BUTTON_3_DOWN,
                    RI_MOUSE_BUTTON_4_DOWN,
                    RI_MOUSE_BUTTON_5_DOWN,
                ]
                .into_iter()
                .enumerate()
                {
                    if buttons & flag != 0 {
                        HANDOFFS.delivered(Press::Button(index as u8 + 1));
                        down = true;
                    }
                }
            }
            down || generation != 0 && local_motion(generation, device, mouse)
        }
        _ => false,
    };
    if physical && generation != 0 {
        YIELD_REQUEST.fetch_max(generation, Ordering::Release);
    }
    generation != 0
}

fn local_motion(generation: u64, device: usize, mouse: RAWMOUSE) -> bool {
    let mut point = POINT::default();
    let mut dpi = 96;
    let mut dpi_y = 96;
    unsafe {
        if GetCursorPos(&mut point) != 0 {
            let monitor = MonitorFromPoint(point, MONITOR_DEFAULTTOPRIMARY);
            if GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dpi, &mut dpi_y) < 0 {
                dpi = 96;
            }
        }
    }
    let absolute = mouse.usFlags & MOUSE_MOVE_ABSOLUTE != 0;
    let coords = if absolute {
        let virtual_screen = mouse.usFlags & MOUSE_VIRTUAL_DESKTOP != 0;
        let scale = |value: i32, index| {
            ((i64::from(value.clamp(0, 65535)) * i64::from(unsafe { GetSystemMetrics(index) }))
                / 65535) as i32
        };
        (
            scale(
                mouse.lLastX,
                if virtual_screen {
                    SM_CXVIRTUALSCREEN
                } else {
                    SM_CXSCREEN
                },
            ),
            scale(
                mouse.lLastY,
                if virtual_screen {
                    SM_CYVIRTUALSCREEN
                } else {
                    SM_CYSCREEN
                },
            ),
        )
    } else {
        (mouse.lLastX, mouse.lLastY)
    };
    let ms = unsafe { GetMessageTime() } as u32;
    MOTION.with_borrow_mut(|motion| {
        motion.moved(
            generation,
            u64::from(ms),
            dpi,
            absolute.then_some(device),
            coords,
        )
    })
}

unsafe extern "system" fn input_window(
    window: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    if msg == WM_INPUT
        && let Some(raw) = read_raw(lparam)
        && !observe_raw(&raw)
        && raw.header.dwType == RIM_TYPEMOUSE
    {
        let data = unsafe { raw.data.mouse };
        let device = raw.header.hDevice as usize;
        if !physical_raw(device, data.ulExtraInformation) {
            return unsafe { DefWindowProcW(window, msg, wparam, lparam) };
        }
        let buttons = unsafe { data.Anonymous.Anonymous };
        let axes = u32::from(buttons.usButtonFlags) & (RI_MOUSE_WHEEL | RI_MOUSE_HWHEEL);
        if matches!(axes, RI_MOUSE_WHEEL | RI_MOUSE_HWHEEL) {
            let delta = buttons.usButtonData as i16;
            let time = unsafe { GetMessageTime() } as u32;
            HOOKS.with_borrow_mut(|state| {
                if let Some(h) = state {
                    if h.update_mode() == 0 {
                        if axes == RI_MOUSE_WHEEL {
                            h.router.raw(delta, time)
                        }
                    } else if data.usFlags & MOUSE_MOVE_ABSOLUTE == 0
                        && h.wheel.as_ref().is_some_and(|w| {
                            w.matches(
                                time,
                                delta,
                                axes == RI_MOUSE_HWHEEL,
                                device,
                                data.ulExtraInformation,
                            )
                        })
                    {
                        h.flush_wheel(true);
                    }
                }
            });
        }
        if data.usFlags & MOUSE_MOVE_ABSOLUTE == 0 && (data.lLastX != 0 || data.lLastY != 0) {
            HOOKS.with_borrow_mut(|state| {
                if let Some(hooks) = state.as_mut() {
                    let generation = hooks.update_mode();
                    if !hooks.control {
                        return;
                    }
                    hooks.flush_wheel(false);
                    let (dx, dy) = (data.lLastX, data.lLastY);
                    hooks.shared.push(if generation == 0 {
                        Record::Motion(dx, dy)
                    } else {
                        Record::Input(generation, Input::Move { dx, dy })
                    });
                }
            });
        }
    }
    unsafe { DefWindowProcW(window, msg, wparam, lparam) }
}

fn run(
    shared: Arc<Shared>,
    emergency: (u16, u32),
    targets: Vec<(u16, u32)>,
    control: bool,
    local: keyarc_windows::local::Bindings,
) {
    unsafe {
        let module = GetModuleHandleW(ptr::null());
        let name = windows_sys::w!("KeyArc.Capture");
        let class = WNDCLASSW {
            hInstance: module,
            lpszClassName: name,
            lpfnWndProc: Some(input_window),
            ..WNDCLASSW::default()
        };
        RegisterClassW(&class);
        let window = CreateWindowExW(
            0,
            name,
            name,
            0,
            0,
            0,
            0,
            0,
            HWND_MESSAGE,
            ptr::null_mut(),
            module,
            ptr::null(),
        );
        if window.is_null() {
            return;
        }
        let (want_key, want_mouse) = local.hooks(control);
        let mut keys = [false; 256];
        for (hid, down) in keys.iter_mut().enumerate() {
            if let Some(scan) = hid_to_windows(hid as u16) {
                let code = u32::from(scan.make) | if scan.is_extended { 0xe000 } else { 0 };
                let vk = MapVirtualKeyW(code, MAPVK_VSC_TO_VK_EX);
                *down = vk != 0 && GetAsyncKeyState(vk as i32) < 0;
            }
        }
        let buttons = [VK_LBUTTON, VK_RBUTTON, VK_MBUTTON, VK_XBUTTON1, VK_XBUTTON2]
            .map(|vk| GetAsyncKeyState(i32::from(vk)) < 0);
        HOOKS.with_borrow_mut(|slot| {
            *slot = Some(Hooks {
                wheel: None,
                router: crate::routing::Router::new(local),
                control,
                shared: shared.clone(),
                keys,
                buttons,
                isolated_keys: [false; 256],
                isolated_buttons: [false; 5],
                local_keys: keys,
                local_buttons: buttons,
                shortcuts: [false; 256],
                generation: 0,
                emergency,
                targets,
            })
        });
        let device = |flags, window| RAWINPUTDEVICE {
            usUsagePage: 1,
            usUsage: 2,
            dwFlags: flags,
            hwndTarget: window,
        };
        let registered = RegisterRawInputDevices(
            &device(RIDEV_INPUTSINK, window),
            1,
            size_of::<RAWINPUTDEVICE>() as u32,
        ) != 0;
        let key_hook = if want_key {
            SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard), module, 0)
        } else {
            ptr::null_mut()
        };
        let mouse_hook = if want_mouse {
            SetWindowsHookExW(WH_MOUSE_LL, Some(mouse), module, 0)
        } else {
            ptr::null_mut()
        };
        if registered
            && (!want_key || !key_hook.is_null())
            && (!want_mouse || !mouse_hook.is_null())
        {
            KEY_HOOK.store(want_key, Ordering::Release);
            MOUSE_HOOK.store(want_mouse, Ordering::Release);
            shared.ready.store(true, Ordering::Release);
            while !shared.stop.load(Ordering::Acquire) {
                let mut msg = MSG::default();
                for _ in 0..128 {
                    if PeekMessageW(&mut msg, ptr::null_mut(), 0, 0, PM_REMOVE) == 0 {
                        break;
                    }
                    DispatchMessageW(&msg);
                }
                HOOKS.with_borrow_mut(|state| {
                    if let Some(h) = state {
                        h.update_mode();
                        if h.wheel.as_ref().is_some_and(|w| {
                            windows_sys::Win32::System::SystemInformation::GetTickCount()
                                .wrapping_sub(w.time)
                                >= 25
                        }) {
                            h.flush_wheel(false);
                        }
                        h.router.drain()
                    }
                });
                if shared
                    .tick()
                    .saturating_sub(shared.serviced.load(Ordering::Acquire))
                    > 250
                {
                    if shared.capture.generation() != 0 {
                        shared.lost();
                    }
                    let _ = shared.release();
                }
                thread::sleep(Duration::from_millis(2));
            }
        }
        KEY_HOOK.store(false, Ordering::Release);
        MOUSE_HOOK.store(false, Ordering::Release);
        shared.ready.store(false, Ordering::Release);
        let _ = shared.release();
        if !key_hook.is_null() {
            UnhookWindowsHookEx(key_hook);
        }
        if !mouse_hook.is_null() {
            UnhookWindowsHookEx(mouse_hook);
        }
        HOOKS.with_borrow_mut(|s| {
            if let Some(mut h) = s.take() {
                h.router.cancel();
                h.router.drain()
            }
        });
        if registered {
            RegisterRawInputDevices(
                &device(RIDEV_REMOVE, ptr::null_mut()),
                1,
                size_of::<RAWINPUTDEVICE>() as u32,
            );
        }
        DestroyWindow(window);
        UnregisterClassW(name, module);
    }
}

pub fn monitors() -> Vec<(String, HMONITOR, Monitor)> {
    unsafe extern "system" fn collect(
        handle: HMONITOR,
        _: HDC,
        _: *mut RECT,
        data: LPARAM,
    ) -> BOOL {
        let list = unsafe { &mut *(data as *mut Vec<(String, HMONITOR, Monitor)>) };
        let mut info = MONITORINFOEXW::default();
        info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
        if unsafe { GetMonitorInfoW(handle, &mut info.monitorInfo) } == 0 {
            return 1;
        }
        let mut dpi = 96;
        let mut dpi_y = 96;
        if unsafe { GetDpiForMonitor(handle, MDT_EFFECTIVE_DPI, &mut dpi, &mut dpi_y) } < 0 {
            dpi = 96;
        }
        let rect = info.monitorInfo.rcMonitor;
        let end = info
            .szDevice
            .iter()
            .position(|&c| c == 0)
            .unwrap_or(info.szDevice.len());
        let mut device = DISPLAY_DEVICEW {
            cb: size_of::<DISPLAY_DEVICEW>() as u32,
            ..DISPLAY_DEVICEW::default()
        };
        let name = String::from_utf16_lossy(&info.szDevice[..end]);
        let device_path = if unsafe {
            EnumDisplayDevicesW(
                info.szDevice.as_ptr(),
                0,
                &mut device,
                EDD_GET_DEVICE_INTERFACE_NAME,
            )
        } != 0
        {
            let end = device
                .DeviceID
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(device.DeviceID.len());
            String::from_utf16_lossy(&device.DeviceID[..end])
        } else {
            String::new()
        };
        let stable_id = if device_path.is_empty() {
            name
        } else {
            device_path.to_lowercase()
        };
        list.push((
            stable_id,
            handle,
            Monitor {
                rect: Rect {
                    x: rect.left,
                    y: rect.top,
                    width: rect.right - rect.left,
                    height: rect.bottom - rect.top,
                },
                dpi,
            },
        ));
        1
    }
    let mut list: Vec<(String, HMONITOR, Monitor)> = Vec::new();
    unsafe {
        EnumDisplayMonitors(
            ptr::null_mut(),
            ptr::null(),
            Some(collect),
            (&mut list as *mut _) as LPARAM,
        );
    }
    list
}
