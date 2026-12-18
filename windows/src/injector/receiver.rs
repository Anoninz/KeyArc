//! Receiver-only state. Source ownership lives here, actual OS downs in the injector journal.
use super::{Backend, Injector, Journal, KeyAction, Press, SendGuard};
use crate::local::{Bindings, Chord, Stroke};
use std::{collections::BTreeMap, sync::Arc};

#[derive(Default)]
pub(super) struct Receiver {
    pub(super) bindings: Arc<Bindings>,
    sources: BTreeMap<u16, HeldChord>,
    pub(super) right_pending: bool,
    stroke: Option<Gesture>,
}

#[derive(Clone, Copy)]
struct HeldChord {
    rule: Chord,
    owned_mods: u8,
}

struct Gesture {
    window: usize,
    dpi: u32,
    stroke: Stroke,
    point: (i32, i32),
    points: Vec<(i32, i32)>,
}

fn modifiers(mask: u8) -> impl Iterator<Item = u16> {
    (0..8)
        .filter(move |i| mask & (1 << i) != 0)
        .map(|i| 224 + i)
}

fn bit(key: u16) -> u8 {
    if (224..232).contains(&key) {
        1 << (key - 224)
    } else {
        0
    }
}

impl Receiver {
    fn source_mods(&self) -> u8 {
        self.sources.keys().fold(0, |m, k| m | bit(*k))
    }

    fn mapped_mods(&self) -> u8 {
        self.sources.values().fold(0, |m, c| m | c.owned_mods)
    }

    fn modifier_mask(&self, rule: Chord) -> (u8, u8) {
        let held = self.source_mods() | self.mapped_mods();
        (held, held & rule.consumed)
    }

    fn owns(&self, target: u16) -> bool {
        self.sources
            .values()
            .any(|c| c.rule.key == target || c.owned_mods & bit(target) != 0)
    }
}

impl<B: Backend, J: Journal> Injector<B, J> {
    pub fn set_bindings(&mut self, bindings: Arc<Bindings>) {
        if !Arc::ptr_eq(&self.receiver.bindings, &bindings) {
            // Preserve every down's original output until up. Never finish an old stroke
            // under new rules, or reinterpret its orphaned up as a native click.
            self.cancel_stroke();
            self.receiver.bindings = bindings;
        }
    }

    pub(super) fn reset_receiver(&mut self) {
        self.cancel_stroke();
        self.receiver.right_pending = false;
        self.receiver.sources.clear();
    }

    pub(super) fn receive_key(&mut self, key: u16, action: KeyAction) -> bool {
        match action {
            KeyAction::Up => {
                let Some(c) = self.receiver.sources.remove(&key) else {
                    return true;
                };
                self.end_chord(c.rule.key, c.owned_mods)
            }
            KeyAction::Repeat => {
                let Some(&c) = self.receiver.sources.get(&key) else {
                    return true;
                };
                // A shared target may have been down before the required modifiers.
                // Never degrade an incomplete shortcut to a bare-key repeat.
                c.rule.output() != c.owned_mods
                    || self.reserved(c.rule)
                    || self.start_chord(
                        c.rule,
                        true,
                        self.local_outputs.contains(&Press::Key(c.rule.key)),
                    )
            }
            KeyAction::Down => {
                if self.receiver.sources.contains_key(&key) {
                    return true;
                }
                let mapping = self
                    .receiver
                    .bindings
                    .mapping(key, self.receiver.source_mods());
                let c = mapping.unwrap_or(Chord {
                    key,
                    mods: 0,
                    either: 0,
                    consumed: 0,
                });
                let target = Press::Key(c.key);
                if self.reserved(c)
                    || (!self.held.contains(&target) && self.backend.already_down(target))
                {
                    return true;
                }
                if !self.receiver.owns(c.key) && !self.start_chord(c, false, mapping.is_some()) {
                    return false;
                }
                // A second source can share a down, but cannot acquire nonexistent modifiers.
                let owned_mods = modifiers(c.output())
                    .filter(|k| self.held.contains(&Press::Key(*k)))
                    .fold(0, |m, k| m | bit(k));
                if !self.held.contains(&target) {
                    return self.end_chord(c.key, owned_mods);
                }
                self.receiver.sources.insert(
                    key,
                    HeldChord {
                        rule: c,
                        owned_mods,
                    },
                );
                true
            }
        }
    }

    // RegisterHotKey can consume SendInput before the target sees it. WM_HOTKEY
    // has no reliable per-event origin, so reserve the terminal before injection.
    fn reserved(&self, c: Chord) -> bool {
        let (held, mask) = self.receiver.modifier_mask(c);
        self.backend
            .reserved(c.key, (held & !mask) | c.output(), mask)
    }

    fn start_chord(&mut self, c: Chord, repeat: bool, local: bool) -> bool {
        let (held, mask) = self.receiver.modifier_mask(c);
        let target = Press::Key(c.key);
        // Temporary modifier ups don't discharge the journal: a failure at any point
        // still requires the original owned modifiers to be balanced on teardown.
        for key in modifiers(mask) {
            if !self.mask_modifier(key, false) {
                return false;
            }
        }
        for key in modifiers(c.output() & !held) {
            if !self.press(Press::Key(key), true) {
                return false;
            }
        }
        let sent = if repeat {
            target
                .packet(true)
                .is_some_and(|p| self.send_guarded(p, local, SendGuard::Held(target)))
        } else {
            self.press(target, local)
        };
        sent && modifiers(mask).all(|key| self.mask_modifier(key, true))
    }

    fn mask_modifier(&mut self, key: u16, down: bool) -> bool {
        let press = Press::Key(key);
        !self.held.contains(&press)
            || press
                .packet(down)
                .is_some_and(|p| self.send_guarded(p, true, SendGuard::Held(press)))
    }

    fn end_chord(&mut self, target: u16, owned_mods: u8) -> bool {
        for key in std::iter::once(target).chain(modifiers(owned_mods)) {
            if !self.receiver.owns(key) && !self.release(Press::Key(key)) {
                return false;
            }
        }
        true
    }

    pub(super) fn cancel_stroke(&mut self) {
        if self.receiver.stroke.take().is_some() {
            self.backend.overlay(&[], "", 96);
        }
    }

    pub(super) fn stroke_move(&mut self, dx: i32, dy: i32) {
        let Some(g) = self.receiver.stroke.as_mut() else {
            return;
        };
        let b = &self.receiver.bindings;
        if self.backend.gesture_context(b).map(|c| c.0) != Some(g.window) {
            self.cancel_stroke();
            return;
        }
        // Relative deltas survive cursor clamping and delayed GetCursorPos updates.
        g.point = (g.point.0.saturating_add(dx), g.point.1.saturating_add(dy));
        g.stroke.step(g.point, g.dpi);
        if b.overlay {
            if g.points.len() == 1024 {
                g.points.remove(0);
            }
            g.points.push(self.backend.cursor().unwrap_or(g.point));
            let path = g.stroke.path();
            let label = b
                .gestures
                .iter()
                .find(|v| v.0 == path)
                .map_or(path, |v| v.2.as_str());
            self.backend.overlay(&g.points, label, g.dpi);
        }
    }

    pub(super) fn right(&mut self, down: bool) -> bool {
        let button = Press::Button(2);
        let b = &self.receiver.bindings;
        if down {
            if b.intercept_right(
                self.receiver.source_mods() | self.receiver.mapped_mods() != 0,
                false,
            ) && !self.backend.already_down(button)
                && let Some((window, dpi)) = self.backend.gesture_context(b)
                && let Some(point) = self.backend.cursor()
            {
                self.receiver.right_pending = true;
                self.receiver.stroke = Some(Gesture {
                    window,
                    dpi,
                    point,
                    stroke: Stroke::start(point),
                    points: vec![point],
                });
                return true;
            }
            return self.press(button, false);
        }
        if !std::mem::take(&mut self.receiver.right_pending) {
            return self.release(button);
        }
        let Some(g) = self.receiver.stroke.take() else {
            return true;
        };
        self.backend.overlay(&[], "", g.dpi);
        if self.backend.gesture_context(b).map(|c| c.0) != Some(g.window) {
            return true;
        }
        let path = g.stroke.path();
        if path.is_empty() {
            return self.press(button, true) && self.release(button);
        }
        let Some(&(_, chord, _)) = b.gestures.iter().find(|v| v.0 == path) else {
            return true;
        };
        if self.reserved(chord)
            || self.receiver.owns(chord.key)
            || self.backend.already_down(Press::Key(chord.key))
        {
            return true;
        }
        self.start_chord(chord, false, true) && self.end_chord(chord.key, chord.output())
    }
}
