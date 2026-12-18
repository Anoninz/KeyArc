//! Platform-independent input mapping and release accounting for the receiver.

use keyarc_core::{
    input::{ScanCode, hid_to_windows},
    session::{PlatformAction, Ticket},
    wire::{HID_KEYBOARD, Input, KeyAction},
};
use std::{collections::BTreeSet, io};

mod handoff;
pub use handoff::{Handoffs, SendGuard};
mod receiver;
use receiver::Receiver;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Packet {
    Key { scan: ScanCode, up: bool },
    Media { vk: u16, up: bool },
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
            0x1ad..=0x1b1 | 0x1b3 => Some(Self::Key(code)),
            _ if hid_to_windows(code).is_some() => Some(Self::Key(code)),
            _ => None,
        }
    }

    fn packet(self, down: bool) -> Option<Packet> {
        Some(match self {
            Self::Key(key @ (0x1ad..=0x1b1 | 0x1b3)) => Packet::Media {
                vk: key - 256,
                up: !down,
            },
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

/// Ordered tickets from the core, independent of any OS event tag. Release
/// may outlive activation, but can never clean up a different lease.
#[derive(Default)]
pub struct ReceiverLease {
    last: Ticket,
    closed: bool,
}

impl ReceiverLease {
    pub fn accept(&mut self, ticket: Ticket, action: &PlatformAction, active: bool) -> bool {
        if ticket.generation == 0 || ticket.action_id <= self.last.action_id {
            return false;
        }
        if matches!(action, PlatformAction::PrepareReceiver { .. }) {
            if ticket.generation <= self.last.generation {
                return false;
            }
            self.closed = false;
        } else {
            if self.last.generation != ticket.generation || self.last.epoch != ticket.epoch {
                return false;
            }
            match action {
                PlatformAction::Release(_) => self.closed = true,
                PlatformAction::ReceiveEdges(_) if !self.closed => (),
                PlatformAction::Inject(_) if active && !self.closed => (),
                _ => return false,
            }
        }
        self.last = ticket;
        true
    }
}

pub trait Backend {
    fn desktop_available(&self) -> bool;
    fn geometry(&self) -> Option<Geometry>;
    fn already_down(&self, press: Press) -> bool;
    fn handoffs(&self) -> &Handoffs;
    fn cursor(&self) -> Option<(i32, i32)> {
        None
    }
    fn gesture_context(&self, _bindings: &crate::local::Bindings) -> Option<(usize, u32)> {
        None
    }
    fn overlay(&mut self, _points: &[(i32, i32)], _label: &str, _dpi: u32) {}
    fn reserved(&self, _key: u16, _modifiers: u8, _masked: u8) -> bool {
        false
    }
    fn send_tagged(&mut self, packet: Packet, local: bool, guard: SendGuard) -> bool;
    fn authorize(&mut self, _generation: u64) {}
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
    local_outputs: BTreeSet<Press>,
    return_edges: Vec<ReturnEdge>,
    receiver: Receiver,
}

impl<B: Backend, J: Journal> Injector<B, J> {
    pub fn new(backend: B, journal: J) -> io::Result<Self> {
        let debt = journal.load()?;
        for &key in &debt {
            backend.handoffs().watch(key);
        }
        Ok(Self {
            backend,
            journal,
            held: BTreeSet::new(),
            local_outputs: BTreeSet::new(),
            debt,
            return_edges: Vec::new(),
            receiver: Receiver::default(),
        })
    }

    pub fn backend(&self) -> &B {
        &self.backend
    }

    pub fn authorize(&mut self, generation: u64) {
        self.backend.authorize(generation);
    }

    pub fn ready_geometry(&self) -> Option<Geometry> {
        self.backend
            .desktop_available()
            .then(|| self.backend.geometry())
            .flatten()
    }

    /// Balance injected presses on takeover, startup and desktop recovery.
    pub fn clear_all(&mut self) -> bool {
        self.return_edges.clear();
        self.reset_receiver();
        if self.debt.is_empty() {
            return true;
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
                self.return_edges.clear();
                self.reset_receiver();
                let ready = screen_gen == screen_generation
                    && self.debt.is_empty()
                    && self.ready_geometry().is_some_and(|geometry| {
                        edge == 4
                            || geometry
                                .entry(edge, position)
                                .is_some_and(|packet| self.send(packet))
                    });
                if ready {
                    self.return_edges
                        .push(ReturnEdge::new(if edge == 4 { 0 } else { edge }));
                }
                ready
            }
            PlatformAction::Inject(input) => self.inject(input),
            PlatformAction::Release(input) => match input {
                Input::Key {
                    action: KeyAction::Up,
                    ..
                }
                // Release is lease teardown, never a normal up (especially a right click).
                | Input::Button { down: false, .. } => self.clear_all(),
                _ => false,
            },
            PlatformAction::ReceiveEdges(bands) => {
                self.return_edges = bands
                    .into_iter()
                    .map(|band| ReturnEdge {
                        span: band.span,
                        ..ReturnEdge::new(band.edge)
                    })
                    .collect();
                true
            }
            PlatformAction::AcquireCapture
            | PlatformAction::AcquireAdjacent { .. }
            | PlatformAction::RestoreCapture { .. }
            | PlatformAction::RestoreDisplay(_) => false,
        }
    }

    pub fn return_cue(&self, settings: &keyarc_core::config::EdgeSettings) -> Option<(u8, f32)> {
        self.return_edges
            .iter()
            .find_map(|edge| edge.progress(settings).map(|p| (edge.edge, p)))
    }

    pub fn apply_with_edge(
        &mut self,
        action: PlatformAction,
        generation: u32,
        elapsed_ms: u64,
        settings: &keyarc_core::config::EdgeSettings,
    ) -> (bool, Option<(u8, u16)>) {
        let PlatformAction::Inject(Input::Move { dx, dy }) = action else {
            return (self.apply(action, generation), None);
        };
        let before = (!self.return_edges.is_empty())
            .then(|| self.backend.cursor())
            .flatten();
        let ok = self.apply(action, generation);
        let edge = if ok && settings.enabled {
            let geometry = self.ready_geometry();
            let after = self.backend.cursor();
            let dragging = self.receiver.right_pending
                || self
                    .held
                    .iter()
                    .any(|press| matches!(press, Press::Button(_)));
            before
                .zip(after)
                .zip(geometry)
                .and_then(|((before, after), geometry)| {
                    self.return_edges.iter_mut().find_map(|state| {
                        state
                            .sample(
                                EdgeSample {
                                    monitor: geometry.monitor,
                                    before,
                                    after,
                                    delta: (dx, dy),
                                    dragging,
                                    now: elapsed_ms,
                                },
                                settings,
                            )
                            .map(|position| (state.edge, position))
                    })
                })
        } else {
            None
        };
        (ok, edge)
    }

    fn inject(&mut self, input: Input) -> bool {
        if !matches!(
            input,
            Input::Move { .. }
                | Input::Button {
                    button: 2,
                    down: false
                }
        ) {
            self.cancel_stroke();
        }
        match input {
            Input::Key {
                page: HID_KEYBOARD,
                usage,
                action,
            } if hid_to_windows(usage).is_some() => self.receive_key(usage, action),
            Input::Button { button: 2, down } => self.right(down),
            Input::Button {
                button: button @ 1..=5,
                down,
            } => {
                if down {
                    self.press(Press::Button(button), false)
                } else {
                    self.release(Press::Button(button))
                }
            }
            Input::Move { dx, dy } => {
                if !self.send(Packet::Move { dx, dy }) {
                    return false;
                }
                self.stroke_move(dx, dy);
                true
            }
            Input::Wheel { x, y } | Input::MouseWheel { x, y } => {
                let reverse =
                    matches!(input, Input::MouseWheel { .. }) && self.receiver.bindings.reverse;
                let y = if reverse { y.saturating_neg() } else { y };
                (y == 0 || self.send_as(Packet::Vertical(y), reverse))
                    && (x == 0 || self.send(Packet::Horizontal(x)))
            }
            // A valid wire key may have no mapping on this platform.
            Input::Key { .. } | Input::Button { .. } => true,
        }
    }

    fn press(&mut self, key: Press, local: bool) -> bool {
        if self.held.contains(&key) {
            return true;
        }
        if self.debt.contains(&key) || !self.backend.desktop_available() {
            return false;
        }
        let Some(packet) = key.packet(true) else {
            return false;
        };
        self.backend.handoffs().watch(key);
        if self.backend.already_down(key) {
            self.backend.handoffs().retire(key);
            return true;
        }
        self.debt.insert(key);
        // Record the intent before SendInput. A killed process can leave
        // either an uncommitted intent or an injected down, both releasable.
        if self.journal.replace(&self.debt).is_err() {
            self.debt.remove(&key);
            self.backend.handoffs().retire(key);
            return false;
        }
        if local {
            self.local_outputs.insert(key);
        }
        if !self.send_guarded(packet, local, SendGuard::Held(key)) {
            return false;
        }
        self.held.insert(key);
        true
    }

    fn release(&mut self, key: Press) -> bool {
        if !self.debt.contains(&key) {
            return true;
        }
        let local = self.local_outputs.contains(&key);
        let Some(needs_up) = self.backend.handoffs().needs_up(key) else {
            return false;
        };
        if needs_up
            && !key
                .packet(false)
                .is_some_and(|packet| self.send_guarded(packet, local, SendGuard::Release(key)))
        {
            return false;
        }
        self.held.remove(&key);
        self.debt.remove(&key);
        if self.journal.replace(&self.debt).is_ok() {
            self.local_outputs.remove(&key);
            self.backend.handoffs().retire(key);
            true
        } else {
            // The output is already balanced. Retry journal persistence only.
            self.backend.handoffs().balanced(key);
            self.debt.insert(key);
            false
        }
    }

    fn send(&mut self, packet: Packet) -> bool {
        self.send_as(packet, false)
    }

    fn send_as(&mut self, packet: Packet, local: bool) -> bool {
        self.send_guarded(packet, local, SendGuard::Untracked)
    }

    fn send_guarded(&mut self, packet: Packet, local: bool, guard: SendGuard) -> bool {
        self.backend.desktop_available() && self.backend.send_tagged(packet, local, guard)
    }
}

pub struct ReturnEdge {
    edge: u8,
    span: [u16; 2],
    locked: bool,
    pressure: Option<(u64, u64, u64)>,
}

pub struct EdgeSample {
    pub monitor: Rect,
    pub before: (i32, i32),
    pub after: (i32, i32),
    pub delta: (i32, i32),
    pub dragging: bool,
    pub now: u64,
}

impl ReturnEdge {
    pub fn new(edge: u8) -> Self {
        Self {
            edge,
            span: [0, u16::MAX],
            locked: false,
            pressure: None,
        }
    }

    pub fn progress(&self, settings: &keyarc_core::config::EdgeSettings) -> Option<f32> {
        let (first, last, total) = self.pressure?;
        let time = if settings.dwell_ms == 0 {
            1.0
        } else {
            (last - first) as f32 / settings.dwell_ms as f32
        };
        let distance = if settings.push_dp == 0 {
            1.0
        } else {
            total as f32 / settings.push_dp as f32
        };
        Some((time.min(1.0) + distance.min(1.0)) * 0.5)
    }

    pub fn sample(
        &mut self,
        input: EdgeSample,
        settings: &keyarc_core::config::EdgeSettings,
    ) -> Option<u16> {
        let m = input.monitor;
        let relative = |point: (i32, i32)| {
            (
                i64::from(point.0) - i64::from(m.x),
                i64::from(point.1) - i64::from(m.y),
            )
        };
        let (x, y) = relative(input.after);
        let (old_x, old_y) = relative(input.before);
        let (dx, dy) = (i64::from(input.delta.0), i64::from(input.delta.1));
        let (w, h) = (i64::from(m.width) - 1, i64::from(m.height) - 1);
        let (distance, old_distance, along, length, push) = match self.edge {
            0 => (x, old_x, y, h, -dx),
            1 => (w - x, w - old_x, y, h, dx),
            2 => (y, old_y, x, w, -dy),
            3 => (h - y, h - old_y, x, w, dy),
            _ => return None,
        };
        let corner = i64::from(settings.corner_dp);
        let position = if length <= 0 {
            return None;
        } else {
            ((along.clamp(0, length) * 65_535 + length / 2) / length) as u16
        };
        // A neighboring display can carry the pointer past this edge while
        // the same outward gesture is still in progress.
        if distance > 2
            || along < corner
            || along > length - corner
            || !(self.span[0]..=self.span[1]).contains(&position)
        {
            self.locked = false;
            self.pressure = None;
            return None;
        }
        if self.locked || push <= 0 || input.dragging || length <= 0 || distance > old_distance {
            self.pressure = None;
            return None;
        }
        let (first, total) = self
            .pressure
            .filter(|(_, last, _)| input.now.saturating_sub(*last) <= 300)
            .map_or((input.now, 0), |(first, _, total)| (first, total));
        let total = total.saturating_add(push as u64);
        self.pressure = Some((first, input.now, total));
        if settings.resistance
            && (input.now.saturating_sub(first) < u64::from(settings.dwell_ms)
                || total < u64::from(settings.push_dp))
        {
            return None;
        }
        self.pressure = None;
        self.locked = true;
        Some(position)
    }
}
