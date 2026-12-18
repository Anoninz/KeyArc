use crate::{
    capture::HANDOFFS,
    desktop::{Overlay, process},
};
use keyarc_core::input::hid_to_windows;
use keyarc_windows::{
    capture_model::LOCAL_SYNTHETIC,
    injector::Press,
    local::{Bindings, Effect, Remapper, Stroke, wheel},
};
use std::{collections::VecDeque, time::Instant};
use windows_sys::Win32::{
    Foundation::*,
    Graphics::Gdi::*,
    UI::{HiDpi::*, Input::KeyboardAndMouse::*, WindowsAndMessaging::*},
};

struct Detent {
    delta: i16,
    time: u32,
    physical: bool,
    at: Instant,
}
pub struct Router {
    bindings: Bindings,
    remap: Remapper,
    stroke: Option<Stroke>,
    points: Vec<(i32, i32)>,
    overlay: Overlay,
    dirty: bool,
    dpi: u32,
    foreground: HWND,
    excluded: bool,
    detents: VecDeque<Detent>,
}
impl Router {
    pub fn new(bindings: Bindings) -> Self {
        Self {
            bindings,
            remap: Remapper::default(),
            stroke: None,
            points: Vec::with_capacity(1024),
            overlay: Overlay::default(),
            dirty: false,
            dpi: 96,
            foreground: std::ptr::null_mut(),
            excluded: false,
            detents: VecDeque::with_capacity(32),
        }
    }
    pub fn key(&mut self, hid: usize, up: bool, repeat: bool, keys: &[bool; 256]) -> bool {
        let start = self.remap.out.len();
        let blocked = self.remap.key(&self.bindings, hid, up, repeat, keys);
        self.reserve_outputs(start);
        blocked
    }
    fn reserve_outputs(&self, start: usize) {
        for effect in self.remap.out.range(start..) {
            match *effect {
                Effect::Key(key, true) => HANDOFFS.queue(Press::Key(key)),
                Effect::Click => HANDOFFS.queue(Press::Button(2)),
                _ => (),
            }
        }
    }
    // Hold only discrete low-level events until WM_INPUT identifies the device.
    // If no trustworthy match arrives, replay unchanged, in original order.
    pub fn wheel(&mut self, delta: i16, time: u32, extra: usize) -> bool {
        if !self.bindings.reverse
            || delta == 0
            || wheel(delta, true, extra) == i32::from(delta)
            || self.detents.len() >= 32
        {
            return false;
        }
        self.detents.push_back(Detent {
            delta,
            time,
            physical: false,
            at: Instant::now(),
        });
        true
    }
    pub fn raw(&mut self, delta: i16, time: u32) {
        if let Some(event) = self
            .detents
            .iter_mut()
            .find(|d| !d.physical && d.delta == delta && time.wrapping_sub(d.time) <= 25)
        {
            event.physical = true
        }
    }
    pub fn mouse(&mut self, msg: u32, p: POINT, modifiers: bool) -> bool {
        let point = (p.x, p.y);
        match msg {
            WM_RBUTTONDOWN
                if self.bindings.intercept_right(modifiers, self.excluded)
                    && self.remap.out.len() < 96
                    && unsafe { GetForegroundWindow() } == self.foreground =>
            {
                self.stroke = Some(Stroke::start(point));
                self.points.clear();
                self.points.push(point);
                self.dirty = true;
                true
            }
            WM_MOUSEMOVE if self.stroke.is_some() => {
                self.stroke.as_mut().unwrap().step(point, self.dpi);
                if self.points.len() == 1024 {
                    self.points.remove(0);
                }
                self.points.push(point);
                self.dirty = true;
                false
            }
            WM_RBUTTONUP if self.stroke.is_some() => {
                let start = self.remap.out.len();
                let mut stroke = self.stroke.take().unwrap();
                stroke.step(point, self.dpi);
                if stroke.path().is_empty() {
                    self.remap.out.push_back(Effect::Click)
                } else if let Some((_, c, _)) =
                    self.bindings.gestures.iter().find(|g| g.0 == stroke.path())
                {
                    let mut c = *c;
                    c.mods = c.output();
                    self.remap.emit(c, true);
                    self.remap.emit(c, false)
                }
                self.reserve_outputs(start);
                self.dirty = true;
                true
            }
            _ => false,
        }
    }
    pub fn cancel(&mut self) {
        self.stroke = None;
        self.dirty = true;
        self.remap.cancel();
        self.detents.clear();
    }
    pub fn drain(&mut self) {
        while self
            .detents
            .front()
            .is_some_and(|d| d.physical || d.at.elapsed().as_millis() >= 25)
        {
            if let Some(d) = self.detents.pop_front() {
                self.remap
                    .out
                    .push_back(Effect::Wheel(wheel(d.delta, d.physical, 0)))
            }
        }
        while let Some(effect) = self.remap.out.pop_front() {
            match effect {
                Effect::Key(key, down) => {
                    let ok = send_key(key, down);
                    if down {
                        HANDOFFS.complete(Press::Key(key), ok);
                    } else if !ok {
                        defer_up(key)
                    }
                }
                Effect::Click => HANDOFFS.replay_right_click(|down| {
                    mouse(
                        if down {
                            MOUSEEVENTF_RIGHTDOWN
                        } else {
                            MOUSEEVENTF_RIGHTUP
                        },
                        0,
                    )
                }),
                Effect::Wheel(d) => {
                    mouse(MOUSEEVENTF_WHEEL, d as u32);
                }
            }
        }
        if self.bindings.gestures.is_empty() {
            return;
        }
        let front = unsafe { GetForegroundWindow() };
        if front != self.foreground {
            self.foreground = front;
            self.excluded = !self.bindings.excluded.is_empty()
                && process(front).is_none_or(|s| self.bindings.excluded(&s));
            self.stroke = None;
            self.dirty = true;
        }
        if !self.dirty {
            return;
        }
        self.dirty = false;
        if let Some(stroke) = &self.stroke {
            let (x, y) = self.points[0];
            let mut yd = 96;
            unsafe {
                GetDpiForMonitor(
                    MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST),
                    MDT_EFFECTIVE_DPI,
                    &mut self.dpi,
                    &mut yd,
                );
            }
            if !self.bindings.overlay || self.points.len() < 2 {
                return self.overlay.hide();
            }
            let label = self
                .bindings
                .gestures
                .iter()
                .find(|g| g.0 == stroke.path())
                .map_or(stroke.path(), |g| &g.2);
            self.overlay.paint(&self.points, label, None, self.dpi)
        } else {
            self.overlay.hide()
        }
    }
}
// The secure desktop can reject key-up between a successful down and lock.
// Keep only releases, never replay stale shortcuts on the next desktop.
static DEBT: [std::sync::atomic::AtomicU64; 8] =
    [const { std::sync::atomic::AtomicU64::new(0) }; 8];
fn defer_up(key: u16) {
    DEBT[key as usize / 64].fetch_or(1 << (key % 64), std::sync::atomic::Ordering::Release);
}
pub fn retry_releases() {
    HANDOFFS.retry_right_up(|| mouse(MOUSEEVENTF_RIGHTUP, 0));
    for (i, word) in DEBT.iter().enumerate() {
        let mut bits = word.swap(0, std::sync::atomic::Ordering::AcqRel);
        while bits != 0 {
            let key = i as u16 * 64 + bits.trailing_zeros() as u16;
            bits &= bits - 1;
            if !send_key(key, false) {
                defer_up(key)
            }
        }
    }
}
fn send_key(key: u16, down: bool) -> bool {
    let mut k = KEYBDINPUT {
        dwExtraInfo: LOCAL_SYNTHETIC,
        dwFlags: if down { 0 } else { KEYEVENTF_KEYUP },
        ..Default::default()
    };
    if key >= 256 {
        k.wVk = key - 256
    } else if let Some(scan) = hid_to_windows(key) {
        k.wScan = scan.make.into();
        k.dwFlags |= KEYEVENTF_SCANCODE;
        if scan.is_extended {
            k.dwFlags |= KEYEVENTF_EXTENDEDKEY
        }
    } else {
        return false;
    }
    unsafe {
        SendInput(
            1,
            &INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 { ki: k },
            },
            size_of::<INPUT>() as i32,
        ) == 1
    }
}
fn mouse(flags: u32, data: u32) -> bool {
    let mi = MOUSEINPUT {
        dwFlags: flags,
        mouseData: data,
        dwExtraInfo: LOCAL_SYNTHETIC,
        ..Default::default()
    };
    unsafe {
        SendInput(
            1,
            &INPUT {
                r#type: INPUT_MOUSE,
                Anonymous: INPUT_0 { mi },
            },
            size_of::<INPUT>() as i32,
        ) == 1
    }
}
