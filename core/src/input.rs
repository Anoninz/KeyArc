//! Physical keys and bounded per-lease input buffering.

use crate::wire::{HID_KEYBOARD, Input, KeyAction};
use std::{
    collections::{BTreeSet, VecDeque},
    time::{Duration, Instant},
};

pub const CAPTURE_LIMIT: usize = 512;
pub const RELIABLE_LIMIT: usize = 256;
pub const MOVE_BATCH: Duration = Duration::from_millis(2);
pub const MOVE_MAX_AGE: Duration = Duration::from_millis(50);
pub const RELIABLE_MAX_AGE: Duration = Duration::from_millis(100);
pub const WRITE_STALL: Duration = Duration::from_millis(250);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MacKeyboard {
    Ansi,
    Iso,
    Jis,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ScanCode {
    pub make: u8,
    pub is_extended: bool,
}

#[derive(Clone, Copy)]
struct Key {
    hid: u16,
    mac: Option<u16>,
    win: ScanCode,
}

const fn key(hid: u16, mac: u16, make: u8, is_extended: bool) -> Key {
    Key {
        hid,
        mac: Some(mac),
        win: ScanCode { make, is_extended },
    }
}

const fn windows_key(hid: u16, make: u8, is_extended: bool) -> Key {
    Key {
        hid,
        mac: None,
        win: ScanCode { make, is_extended },
    }
}

// Sources: USB-IF HID Usage Tables, page 0x07; Apple SDK HIToolbox Events.h
// kVK_ANSI_*, kVK_ISO_Section and shared keys; Microsoft Keyboard Input Overview
// (Scan 1 Make). No locale characters are used for the translation.
// The 0x32 non-US # usage shares a physical scan code with 0x31 on PC layouts.
// Use the canonical shared 0x31 position. E1 Pause and multi-part PrintScreen
// require platform-specific synthesis and intentionally have no entry.
const KEYS: &[Key] = &[
    // Letters
    key(0x04, 0x00, 0x1e, false),
    key(0x05, 0x0b, 0x30, false),
    key(0x06, 0x08, 0x2e, false),
    key(0x07, 0x02, 0x20, false),
    key(0x08, 0x0e, 0x12, false),
    key(0x09, 0x03, 0x21, false),
    key(0x0a, 0x05, 0x22, false),
    key(0x0b, 0x04, 0x23, false),
    key(0x0c, 0x22, 0x17, false),
    key(0x0d, 0x26, 0x24, false),
    key(0x0e, 0x28, 0x25, false),
    key(0x0f, 0x25, 0x26, false),
    key(0x10, 0x2e, 0x32, false),
    key(0x11, 0x2d, 0x31, false),
    key(0x12, 0x1f, 0x18, false),
    key(0x13, 0x23, 0x19, false),
    key(0x14, 0x0c, 0x10, false),
    key(0x15, 0x0f, 0x13, false),
    key(0x16, 0x01, 0x1f, false),
    key(0x17, 0x11, 0x14, false),
    key(0x18, 0x20, 0x16, false),
    key(0x19, 0x09, 0x2f, false),
    key(0x1a, 0x0d, 0x11, false),
    key(0x1b, 0x07, 0x2d, false),
    key(0x1c, 0x10, 0x15, false),
    key(0x1d, 0x06, 0x2c, false),
    // Number row and punctuation
    key(0x1e, 0x12, 0x02, false),
    key(0x1f, 0x13, 0x03, false),
    key(0x20, 0x14, 0x04, false),
    key(0x21, 0x15, 0x05, false),
    key(0x22, 0x17, 0x06, false),
    key(0x23, 0x16, 0x07, false),
    key(0x24, 0x1a, 0x08, false),
    key(0x25, 0x1c, 0x09, false),
    key(0x26, 0x19, 0x0a, false),
    key(0x27, 0x1d, 0x0b, false),
    key(0x28, 0x24, 0x1c, false),
    key(0x29, 0x35, 0x01, false),
    key(0x2a, 0x33, 0x0e, false),
    key(0x2b, 0x30, 0x0f, false),
    key(0x2c, 0x31, 0x39, false),
    key(0x2d, 0x1b, 0x0c, false),
    key(0x2e, 0x18, 0x0d, false),
    key(0x2f, 0x21, 0x1a, false),
    key(0x30, 0x1e, 0x1b, false),
    key(0x31, 0x2a, 0x2b, false),
    key(0x33, 0x29, 0x27, false),
    key(0x34, 0x27, 0x28, false),
    key(0x35, 0x32, 0x29, false),
    key(0x36, 0x2b, 0x33, false),
    key(0x37, 0x2f, 0x34, false),
    key(0x38, 0x2c, 0x35, false),
    key(0x39, 0x39, 0x3a, false),
    // Function keys and navigation
    key(0x3a, 0x7a, 0x3b, false),
    key(0x3b, 0x78, 0x3c, false),
    key(0x3c, 0x63, 0x3d, false),
    key(0x3d, 0x76, 0x3e, false),
    key(0x3e, 0x60, 0x3f, false),
    key(0x3f, 0x61, 0x40, false),
    key(0x40, 0x62, 0x41, false),
    key(0x41, 0x64, 0x42, false),
    key(0x42, 0x65, 0x43, false),
    key(0x43, 0x6d, 0x44, false),
    key(0x44, 0x67, 0x57, false),
    key(0x45, 0x6f, 0x58, false),
    windows_key(0x47, 0x46, false),
    key(0x49, 0x72, 0x52, true),
    key(0x4a, 0x73, 0x47, true),
    key(0x4b, 0x74, 0x49, true),
    key(0x4c, 0x75, 0x53, true),
    key(0x4d, 0x77, 0x4f, true),
    key(0x4e, 0x79, 0x51, true),
    key(0x4f, 0x7c, 0x4d, true),
    key(0x50, 0x7b, 0x4b, true),
    key(0x51, 0x7d, 0x50, true),
    key(0x52, 0x7e, 0x48, true),
    // Num Lock (Keypad Clear on Mac), keypad and ISO extra key
    key(0x53, 0x47, 0x45, false),
    key(0x54, 0x4b, 0x35, true),
    key(0x55, 0x43, 0x37, false),
    key(0x56, 0x4e, 0x4a, false),
    key(0x57, 0x45, 0x4e, false),
    key(0x58, 0x4c, 0x1c, true),
    key(0x59, 0x53, 0x4f, false),
    key(0x5a, 0x54, 0x50, false),
    key(0x5b, 0x55, 0x51, false),
    key(0x5c, 0x56, 0x4b, false),
    key(0x5d, 0x57, 0x4c, false),
    key(0x5e, 0x58, 0x4d, false),
    key(0x5f, 0x59, 0x47, false),
    key(0x60, 0x5b, 0x48, false),
    key(0x61, 0x5c, 0x49, false),
    key(0x62, 0x52, 0x52, false),
    key(0x63, 0x41, 0x53, false),
    key(0x64, 0x0a, 0x56, false),
    windows_key(0x65, 0x5d, true),
    key(0x67, 0x51, 0x59, false),
    key(0x68, 0x69, 0x64, false),
    key(0x69, 0x6b, 0x65, false),
    key(0x6a, 0x71, 0x66, false),
    key(0x6b, 0x6a, 0x67, false),
    key(0x6c, 0x40, 0x68, false),
    key(0x6d, 0x4f, 0x69, false),
    key(0x6e, 0x50, 0x6a, false),
    key(0x6f, 0x5a, 0x6b, false),
    // Left and right modifiers
    key(0xe0, 0x3b, 0x1d, false),
    key(0xe1, 0x38, 0x2a, false),
    key(0xe2, 0x3a, 0x38, false),
    key(0xe3, 0x37, 0x5b, true),
    key(0xe4, 0x3e, 0x1d, true),
    key(0xe5, 0x3c, 0x36, false),
    key(0xe6, 0x3d, 0x38, true),
    key(0xe7, 0x36, 0x5c, true),
];

pub fn mac_to_hid(keycode: u16, keyboard: MacKeyboard) -> Option<u16> {
    KEYS.iter()
        .find(|key| key.mac == Some(keycode) && (key.hid != 0x64 || keyboard == MacKeyboard::Iso))
        .map(|key| key.hid)
}

pub fn hid_to_mac(hid: u16, keyboard: MacKeyboard) -> Option<u16> {
    KEYS.iter()
        .find(|key| key.hid == hid && (hid != 0x64 || keyboard == MacKeyboard::Iso))
        .and_then(|key| key.mac)
}

pub fn hid_to_windows(hid: u16) -> Option<ScanCode> {
    KEYS.iter().find(|key| key.hid == hid).map(|key| key.win)
}

pub fn windows_to_hid(scan: ScanCode) -> Option<u16> {
    KEYS.iter().find(|key| key.win == scan).map(|key| key.hid)
}

/// Per-axis fractional remainder in wire units (120 units per wheel notch).
#[derive(Default)]
pub struct WheelRemainder {
    x: f64,
    y: f64,
}

impl WheelRemainder {
    pub fn from_lines(&mut self, x: f64, y: f64) -> (i32, i32) {
        (
            accumulate(&mut self.x, x * 120.0),
            accumulate(&mut self.y, y * 120.0),
        )
    }

    pub fn as_notches(&mut self, x: i32, y: i32) -> (i32, i32) {
        (
            accumulate(&mut self.x, f64::from(x) / 120.0),
            accumulate(&mut self.y, f64::from(y) / 120.0),
        )
    }

    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

fn accumulate(remainder: &mut f64, units: f64) -> i32 {
    if !units.is_finite() {
        return 0;
    }
    let total = units + *remainder;
    let whole = total as i32;
    *remainder = if total.abs() > f64::from(i32::MAX) {
        0.0
    } else {
        total.fract()
    };
    whole
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Overflow;

struct Movement {
    dx: i32,
    dy: i32,
    since: Instant,
}

// A reliable event owns the move immediately before it. Once attached,
// that move cannot be dropped independently ahead of its click.
struct Reliable {
    before: Option<Movement>,
    event: Input,
    since: Instant,
}

pub struct InputQueue {
    reliable: VecDeque<Reliable>,
    movement: Option<Movement>,
    dropped_moves: u64,
}

impl Default for InputQueue {
    fn default() -> Self {
        Self {
            reliable: VecDeque::with_capacity(RELIABLE_LIMIT),
            movement: None,
            dropped_moves: 0,
        }
    }
}

impl InputQueue {
    pub fn push(&mut self, now: Instant, event: Input) -> Result<(), Overflow> {
        self.expire_move(now);
        if let Input::Move { dx, dy } = event {
            let movement = self.movement.get_or_insert(Movement {
                dx: 0,
                dy: 0,
                since: now,
            });
            movement.dx = movement.dx.saturating_add(dx);
            movement.dy = movement.dy.saturating_add(dy);
        } else {
            if self.reliable.len() >= RELIABLE_LIMIT {
                return Err(Overflow);
            }
            self.reliable.push_back(Reliable {
                before: self.movement.take(),
                event,
                since: now,
            });
        }
        Ok(())
    }

    pub fn pop(&mut self, now: Instant) -> Result<Option<Input>, Overflow> {
        if let Some(front) = self.reliable.front_mut() {
            if now.saturating_duration_since(front.since) > RELIABLE_MAX_AGE {
                return Err(Overflow);
            }
            if let Some(movement) = front.before.take() {
                return Ok(Some(movement.into()));
            }
            return Ok(self.reliable.pop_front().map(|event| event.event));
        }
        self.expire_move(now);
        if self
            .movement
            .as_ref()
            .is_some_and(|m| now.saturating_duration_since(m.since) >= MOVE_BATCH)
        {
            return Ok(self.movement.take().map(Into::into));
        }
        Ok(None)
    }

    fn expire_move(&mut self, now: Instant) {
        if self
            .movement
            .as_ref()
            .is_some_and(|m| now.saturating_duration_since(m.since) > MOVE_MAX_AGE)
        {
            self.movement = None;
            self.dropped_moves = self.dropped_moves.saturating_add(1);
        }
    }

    pub fn dropped_moves(&self) -> u64 {
        self.dropped_moves
    }

    pub fn clear(&mut self) {
        self.movement = None;
        self.reliable.clear();
    }
}

impl From<Movement> for Input {
    fn from(movement: Movement) -> Self {
        Self::Move {
            dx: movement.dx,
            dy: movement.dy,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Press {
    Button(u8),
    Key(u16),
    Modifier(u16),
}

impl Press {
    fn identify(event: Input) -> Option<(Self, KeyAction)> {
        match event {
            Input::Key {
                page: HID_KEYBOARD,
                usage,
                action,
            } if hid_to_windows(usage).is_some() => {
                let pressed = if (0xe0..=0xe7).contains(&usage) {
                    Self::Modifier(usage)
                } else {
                    Self::Key(usage)
                };
                Some((pressed, action))
            }
            Input::Button { button, down } if (1..=5).contains(&button) => Some((
                Self::Button(button),
                if down { KeyAction::Down } else { KeyAction::Up },
            )),
            _ => None,
        }
    }

    fn up(self) -> Input {
        match self {
            Self::Button(button) => Input::Button {
                button,
                down: false,
            },
            Self::Key(usage) | Self::Modifier(usage) => Input::Key {
                page: HID_KEYBOARD,
                usage,
                action: KeyAction::Up,
            },
        }
    }
}

#[derive(Default)]
pub(crate) struct Pressed(BTreeSet<Press>);

impl Pressed {
    pub fn permits(&self, event: Input) -> bool {
        match Press::identify(event) {
            Some((press, KeyAction::Down)) => !self.0.contains(&press),
            Some((press, KeyAction::Up | KeyAction::Repeat)) => self.0.contains(&press),
            None => matches!(
                event,
                Input::Move { .. } | Input::Wheel { .. } | Input::MouseWheel { .. }
            ),
        }
    }

    pub fn record(&mut self, event: Input) {
        match Press::identify(event) {
            Some((press, KeyAction::Down)) => {
                self.0.insert(press);
            }
            Some((press, KeyAction::Up)) => {
                self.0.remove(&press);
            }
            _ => {}
        }
    }

    pub fn releases(&self) -> impl Iterator<Item = Input> + '_ {
        self.0.iter().copied().map(Press::up)
    }

    pub fn clear(&mut self) {
        self.0.clear();
    }
}
