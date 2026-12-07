//! Platform-independent input mapping and release accounting for the receiver.

use keyarc_core::{
    input::{ScanCode, hid_to_windows},
    session::PlatformAction,
    wire::{HID_KEYBOARD, Input, KeyAction},
};
use std::{collections::BTreeSet, io};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Packet {
    Key { scan: ScanCode, up: bool },
    Button { button: u8, down: bool },
    Move { dx: i32, dy: i32 },
    Absolute { x: i32, y: i32 },
    Vertical(i32),
    Horizontal(i32),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Press {
    Button(u8),
    Key(u16),
}

impl Press {
    pub fn code(self) -> u16 {
        match self {
            Self::Key(usage) => usage,
            Self::Button(button) => 0x100 | u16::from(button),
        }
    }

    pub fn from_code(code: u16) -> Option<Self> {
        match code {
            0x101..=0x105 => Some(Self::Button((code & 0xFF) as u8)),
            _ if hid_to_windows(code).is_some() => Some(Self::Key(code)),
            _ => None,
        }
    }

    fn packet(self, down: bool) -> Option<Packet> {
        Some(match self {
            Self::Key(usage) => Packet::Key {
                scan: hid_to_windows(usage)?,
                up: !down,
            },
            Self::Button(button) if (1..=5).contains(&button) => Packet::Button { button, down },
            _ => return None,
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Geometry {
    pub monitor: Rect,
    pub desktop: Rect,
}

impl Geometry {
    pub fn entry(self, edge: u8, position: u16) -> Option<Packet> {
        let m = self.monitor;
        let d = self.desktop;
        if edge > 3
            || [m.width, m.height, d.width, d.height]
                .into_iter()
                .any(|v| v <= 0)
        {
            return None;
        }
        let pos = |length: i32| i64::from(position) * (i64::from(length) - 1) / 65_535;
        let inset = |length: i32| i64::from(8.min((length - 1) / 2));
        let (x, y) = match edge {
            0 => (inset(m.width), pos(m.height)),
            1 => (i64::from(m.width) - 1 - inset(m.width), pos(m.height)),
            2 => (pos(m.width), inset(m.height)),
            _ => (pos(m.width), i64::from(m.height) - 1 - inset(m.height)),
        };
        let normalize = |relative: i64, span: i32| {
            if span == 1 {
                0
            } else {
                (relative.clamp(0, i64::from(span - 1)) * 65_535 / i64::from(span - 1)) as i32
            }
        };
        Some(Packet::Absolute {
            x: normalize(i64::from(m.x) - i64::from(d.x) + x, d.width),
            y: normalize(i64::from(m.y) - i64::from(d.y) + y, d.height),
        })
    }
}

pub trait Backend {
    fn desktop_available(&self) -> bool;
    fn geometry(&self) -> Option<Geometry>;
    fn already_down(&self, press: Press) -> bool;
    fn send(&mut self, packet: Packet) -> bool;
}

pub trait Journal {
    fn load(&self) -> io::Result<BTreeSet<Press>>;
    fn replace(&self, keys: &BTreeSet<Press>) -> io::Result<()>;
}

pub struct Injector<B, J> {
    backend: B,
    journal: J,
    held: BTreeSet<Press>,
    debt: BTreeSet<Press>,
}

impl<B: Backend, J: Journal> Injector<B, J> {
    pub fn new(backend: B, journal: J) -> io::Result<Self> {
        let debt = journal.load()?;
        Ok(Self {
            backend,
            journal,
            held: BTreeSet::new(),
            debt,
        })
    }

    pub fn ready_geometry(&self) -> Option<Geometry> {
        self.backend
            .desktop_available()
            .then(|| self.backend.geometry())
            .flatten()
    }

    /// The portable receiver performs this only at startup, after an input
    /// failure, or when its interactive desktop becomes unavailable.
    pub fn clear_all(&mut self) -> bool {
        if self.debt.is_empty() {
            return true;
        }
        if !self.backend.desktop_available() {
            return false;
        }
        let keys = self.debt.clone();
        for key in keys {
            let _ = self.release(key);
        }
        self.debt.is_empty()
    }

    pub fn apply(&mut self, action: PlatformAction, screen_generation: u32) -> bool {
        match action {
            PlatformAction::PrepareReceiver {
                edge,
                position,
                screen_gen,
            } => {
                screen_gen == screen_generation
                    && self.debt.is_empty()
                    && self.ready_geometry().is_some_and(|geometry| {
                        edge == 4
                            || geometry
                                .entry(edge, position)
                                .is_some_and(|packet| self.send(packet))
                    })
            }
            PlatformAction::Inject(input) => self.inject(input),
            PlatformAction::Release(input) => match press_edge(input) {
                Some((press, KeyAction::Up)) => self.release(press),
                _ => false,
            },
            PlatformAction::AcquireCapture | PlatformAction::RestoreCapture => false,
        }
    }

    fn inject(&mut self, input: Input) -> bool {
        if let Some((press, action)) = press_edge(input) {
            return match action {
                KeyAction::Up => self.release(press),
                KeyAction::Repeat => {
                    !self.held.contains(&press)
                        || press.packet(true).is_some_and(|packet| self.send(packet))
                }
                KeyAction::Down => self.press(press),
            };
        }
        match input {
            Input::Move { dx, dy } => self.send(Packet::Move { dx, dy }),
            Input::Wheel { x, y } => {
                (y == 0 || self.send(Packet::Vertical(y)))
                    && (x == 0 || self.send(Packet::Horizontal(x)))
            }
            // The M1 map deliberately excludes unsupported HID usages.
            Input::Key { .. } | Input::Button { .. } => false,
        }
    }

    fn press(&mut self, key: Press) -> bool {
        if self.held.contains(&key) {
            return true;
        }
        if self.debt.contains(&key)
            || !self.backend.desktop_available()
            || self.backend.already_down(key)
        {
            return false;
        }
        let Some(packet) = key.packet(true) else {
            return false;
        };
        self.debt.insert(key);
        // Record the intent before SendInput. A killed process can leave
        // either an uncommitted intent or an injected down, both releasable.
        if self.journal.replace(&self.debt).is_err() {
            self.debt.remove(&key);
            return false;
        }
        if !self.send(packet) {
            return false;
        }
        self.held.insert(key);
        true
    }

    fn release(&mut self, key: Press) -> bool {
        if !self.debt.contains(&key) {
            return true;
        }
        if !key.packet(false).is_some_and(|packet| self.send(packet)) {
            return false;
        }
        self.held.remove(&key);
        self.debt.remove(&key);
        if self.journal.replace(&self.debt).is_ok() {
            true
        } else {
            self.debt.insert(key);
            false
        }
    }

    fn send(&mut self, packet: Packet) -> bool {
        self.backend.desktop_available() && self.backend.send(packet)
    }
}

fn press_edge(input: Input) -> Option<(Press, KeyAction)> {
    match input {
        Input::Key {
            page: HID_KEYBOARD,
            usage,
            action,
        } if hid_to_windows(usage).is_some() => Some((Press::Key(usage), action)),
        Input::Button { button, down } if (1..=5).contains(&button) => Some((
            Press::Button(button),
            if down { KeyAction::Down } else { KeyAction::Up },
        )),
        _ => None,
    }
}
